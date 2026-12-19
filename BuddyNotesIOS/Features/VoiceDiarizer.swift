import Foundation
import MeetingContract
import SpeakerAttribution
import SpeechPipeline

/// A speaker's meeting ID is assigned after boundary smoothing and bears no
/// relation to the native cluster number. Intersect the actual intervals. Never
/// infer that mapping from the label text, order of voices or an expected count.
enum VoiceWindows {
    static let minimumMS = 2_000
    static let thresholds = CoverageThresholds(voiceCheckMinimumMS: minimumMS)
    struct Window: Sendable {
        let turn: String
        let cluster: String
        let span: Range<Int>
    }

    static func candidates(turns: [Turn], segments: [DiarizationSegment],
                           sampleCount: Int) -> [String:[Window]] {
        var regions: [String:[Window]] = [:]
        var clusters: [String:Set<String>] = [:]
        var owners: [String:Set<String>] = [:]
        let sorted = segments.sorted { $0.startMS < $1.startMS }
        var cursor = 0
        for turn in turns.sorted(by: { ($0.startMS ?? 0) < ($1.startMS ?? 0) }) {
            guard !Task.isCancelled else { return [:] }
            guard turn.status == .resolved, !turn.overlap, turn.speakerReviewReasons.isEmpty,
                  let speaker = turn.speakerID?.rawValue,
                  let start = turn.startMS, let end = turn.endMS,
                  start >= 0, end <= sampleCount / 16, end - start >= minimumMS,
                  turn.wordIDs.count >= 3 else { continue }
            while cursor < sorted.count && sorted[cursor].endMS <= start { cursor += 1 }
            for segment in sorted.dropFirst(cursor) {
                if segment.startMS >= end { break }
                // Leave a margin at both ends of each uninterrupted speech run.
                let low = max(start, segment.startMS) + 120
                let high = min(end, segment.endMS) - 120
                guard high - low >= minimumMS else { continue }
                let cluster = segment.localSpeaker
                owners[cluster, default: []].insert(speaker)
                clusters[speaker, default: []].insert(cluster)
                regions[speaker, default: []].append(Window(turn: turn.id, cluster: cluster, span: low..<high))
            }
        }

        var result: [String:[Window]] = [:]
        for (speaker, spans) in regions {
            guard clusters[speaker]?.count == 1, let first = spans.first,
                  owners[first.cluster]?.count == 1 else { continue }
            // Prefer longer independent examples where possible. A single
            // contiguous passage still needs enough non-overlapping clips.
            let target = spans.count == 1 ? minimumMS : 4_000
            var options: [Window] = []
            for region in spans {
                let count = min(3, max(1, region.span.count / target))
                let width = min(5_000, region.span.count / count)
                for index in 0..<count {
                    let anchor = region.span.lowerBound + region.span.count * index / count
                    options.append(Window(turn: region.turn, cluster: region.cluster, span: anchor..<(anchor + width)))
                }
            }
            var selected: [Window] = []
            let sorted = options.sorted { $0.span.count > $1.span.count }
            // Prefer independent turns to several windows from the same utterance.
            for distinct in [true, false] {
                for item in sorted {
                    if selected.count >= 6 { break }
                    if selected.contains(where: { $0.span.overlaps(item.span) || (distinct && $0.turn == item.turn) }) {
                        continue
                    }
                    selected.append(item)
                }
            }
            if selected.count >= 2 { result[speaker] = selected }
        }
        return result
    }

    /// Reject silence, severe clipping and flat, noise-dominated passages before
    /// invoking the network. The native extractor also requires full solo coverage.
    static func usable(_ samples: ArraySlice<Float>) -> Bool {
        let frame = 640 // 40 ms at 16 kHz
        guard samples.count >= minimumMS * 16 else { return false }
        var levels: [Float] = []
        var clipped = 0
        for i in stride(from: samples.startIndex, through: samples.endIndex - frame, by: frame) {
            var power: Float = 0
            for sample in samples[i..<(i + frame)] {
                guard sample.isFinite, abs(sample) <= 1 else { return false }
                if abs(sample) >= 0.997 { clipped += 1 }
                power += sample * sample
            }
            levels.append((power / Float(frame)).squareRoot())
        }
        levels.sort()
        let strong = levels[levels.count * 85 / 100]
        return clipped < samples.count / 200 && strong >= 0.004 &&
            strong > 1.9 * levels[levels.count / 5] && levels[levels.count / 2] > 0.001
    }
}

/// Offline clustering has very different failure modes on a few short
/// replies and on a long, noisy discussion. Never change the embedding
/// space used to compare remembered voices and always honor a diagnostic count.
enum MeetingVoicePolicy {
    static func useMeetingModel(sampleCount: Int, mode: SpeakerCountMode) -> Bool {
        mode == .automatic && sampleCount >= 50 * 16_000
    }

    static func needsSecondLook(_ count: Int) -> Bool { count >= 5 }

    // There is no assumed number of people. Reject a catastrophic collapse
    // as well as an inconclusive second pass. Keep the first pass on errors.
    static func useRegrouped(previous: Int, next: Int) -> Bool {
        needsSecondLook(previous) && next >= 2 && next < previous &&
            next >= previous / 3 + (previous.isMultiple(of: 3) ? 0 : 1)
    }

    static func longMeeting(sampleCount: Int, mode: SpeakerCountMode) -> Bool {
        mode == .automatic && sampleCount >= 300 * 16_000
    }

    enum Check: Equatable, Sendable {
        case ordinary(first: Int)
        case smallGroup(first: Int)
        case fragmented(first: Int, minimum: Int)

        var threshold: Float {
            switch self {
            case .ordinary: return 0.72
            case .smallGroup: return 0.60
            case .fragmented: return 0.76
            }
        }

        func accepts(_ count: Int) -> Bool {
            guard count > 0 else { return false }
            switch self {
            case .ordinary(let initial):
                return useRegrouped(previous: initial, next: count)
            case .smallGroup(let initial):
                // Reverse the order of execution, not the original comparison.
                // The alternate here is the less aggressive 0.60 pass.
                return !useRegrouped(previous: count, next: initial)
            case .fragmented(let initial, let minimum):
                return count >= minimum && useRegrouped(previous: initial, next: count)
            }
        }
    }

    /// Keep the original two-pass test on small groups. With four or more
    /// labels in a long meeting, only spend another pass if many labels are
    /// unexpectedly short. Never take an expected speaker count from the text.
    static func next(_ segments: [DiarizationSegment], long: Bool) -> Check? {
        guard long else {
            let count = Set(segments.map(\.localSpeaker)).count
            return needsSecondLook(count) ? .ordinary(first: count) : nil
        }
        var durations: [String: Double] = [:]
        for s in segments {
            guard !Task.isCancelled, !s.localSpeaker.isEmpty, s.startMS >= 0, s.endMS > s.startMS
            else { return nil }
            durations[s.localSpeaker, default: 0] += Double(s.endMS - s.startMS)
        }
        let count = durations.count
        guard !Task.isCancelled, count > 0 else { return nil }
        if count <= 3 { return .smallGroup(first: count) }
        guard count >= 7 else { return nil }

        // exp(entropy) is the number of equally active speakers with the
        // same distribution of speech time. Sort to make rounding repeatable.
        let ordered = durations.values.sorted()
        let total = ordered.reduce(0, +)
        guard total.isFinite, total > 0 else { return nil }
        let entropy = ordered.reduce(0.0) { $0 + ($1 / total) * log(total / $1) }
        let effective = exp(entropy)
        guard !Task.isCancelled, effective.isFinite, Double(count) >= 2 * effective else { return nil }
        return .fragmented(first: count, minimum: Int(ceil(effective)))
    }
}

#if canImport(SherpaOnnx) && os(iOS)
/// A refinement pass may have candidate intervals but no usable audio.
/// Delay loading a second model until the first eligible window, try once,
/// and release it when this pass ends. Never retain the meeting samples.
private actor RefinementExtractor {
    private let assets: any ModelAssetCatalog
    private lazy var model = try? SherpaVoiceEmbedder(assets: assets, thresholds: VoiceWindows.thresholds)

    init(assets: any ModelAssetCatalog) { self.assets = assets }

    func vector(_ window: VoiceRefinement.Window, samples: [Float],
                segments: [DiarizationSegment]) async -> [Float]? {
        let range = window.span.lowerBound * 16 ..< window.span.upperBound * 16
        guard !Task.isCancelled, VoiceWindows.usable(samples[range]),
              !Task.isCancelled, let embedder = model else { return nil }
        let label = segments[window.index].localSpeaker
        return try? await embedder.embedding(samples: samples, spanMS: window.span,
                                             localSpeaker: label, segments: segments)
    }
}

/// A best-effort adjunct. Failure to load the second extractor never blocks
/// recording, and no task outlives the original samples.
actor VoiceDiarizer: VoiceAnalyzingDiarizer {
    private let progress: InferenceProgress?
    private let assets: any ModelAssetCatalog

    private let meetingAssets: (@Sendable () throws -> LocalModelAssets)?

    init(assets: any ModelAssetCatalog, progress: InferenceProgress? = nil,
         meetingAssets: (@Sendable () throws -> LocalModelAssets)? = nil) throws {
        self.progress = progress
        self.assets = assets
        self.meetingAssets = meetingAssets
    }

    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        // Release segmentation and its native extractor before the optional
        // boundary and voice-memory extractors allocate their workspaces.
        let segments = try await separate(samples, mode: mode)
        progress?.report(.refining)
        return try await refine(segments, samples: samples, mode: mode)
    }

    private func separate(_ samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        try Task.checkCancellation()
        if MeetingVoicePolicy.useMeetingModel(sampleCount: samples.count, mode: mode),
           let model = try? meetingAssets?() {
            try Task.checkCancellation()
            let long = MeetingVoicePolicy.longMeeting(sampleCount: samples.count, mode: mode)
            let engine = try SherpaSpeakerDiarizer(assets: model,
                settings: .init(clusteringThreshold: long ? 0.72 : 0.60, windowShiftRatio: 0.25),
                progress: progress)
            return try await engine.automatic(samples: samples) { first in
                guard let check = MeetingVoicePolicy.next(first, long: long) else { return nil }
                return (check.threshold, { count in check.accepts(count) })
            }
        }
        try Task.checkCancellation()
        let stride: Float = mode == .automatic ? 0.20 : 0.10
        return try await SherpaSpeakerDiarizer(assets: assets,
            settings: .init(windowShiftRatio: stride), progress: progress)
            .diarize(samples: samples, mode: mode)
    }

    // Evidence is confined to this recording and discarded before voice
    // enrollment. A missing extractor or unsuitable audio leaves native labels.
    private func refine(_ segments: [DiarizationSegment], samples: [Float],
                        mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        try Task.checkCancellation()
        let plan = VoiceRefinement(segments: segments, samples: samples, mode: mode)
        try Task.checkCancellation()
        guard !plan.windows.isEmpty else { return segments }
        let extractor = RefinementExtractor(assets: assets)
        let result = await plan.refined { window in
            await extractor.vector(window, samples: samples, segments: segments)
        }
        try Task.checkCancellation()
        return result
    }

    func analyzeVoices(meetingID: MeetingID, samples: [Float],
                       turns: [Turn], segments: [DiarizationSegment]) async {
        guard let id = UUID(uuidString: meetingID.rawValue), !Task.isCancelled else { return }
        let options = VoiceWindows.candidates(turns: turns, segments: segments, sampleCount: samples.count)
        guard !options.isEmpty, options.count <= 12, !Task.isCancelled,
              let embedder = try? SherpaVoiceEmbedder(assets: assets, thresholds: VoiceWindows.thresholds)
        else { return }
        var candidates: [String:VoiceSample] = [:]
        for (speaker, windows) in options {
            var vectors: [[Float]] = []
            var turnIDs = Set<String>()
            for window in windows {
                guard !Task.isCancelled else { return }
                let range = window.span.lowerBound * 16 ..< window.span.upperBound * 16
                guard VoiceWindows.usable(samples[range]),
                      let vector = try? await embedder.embedding(samples: samples, spanMS: window.span,
                                                                localSpeaker: window.cluster, segments: segments)
                else { continue }
                vectors.append(vector)
                turnIDs.insert(window.turn)
                if vectors.count == 3 { break }
            }
            candidates[speaker] = VoiceSample(vectors: vectors, turnIDs: turnIDs)
        }
        guard !Task.isCancelled else { return }
        await VoiceMemory.shared.receive(candidates, for: id)
    }
}
#endif
