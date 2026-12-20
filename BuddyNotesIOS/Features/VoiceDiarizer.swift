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

/// A single timeline can split a long contribution into multiple labels.
/// Require agreement from two speaker models and change only whole solo intervals.
/// No examples, links or names survive this analysis.
struct LongMeetingVoiceCheck: Sendable {
    static func permitted(lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Bool {
        !lowPower && thermal.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    struct Window: Hashable, Sendable {
        let index: Int
        let span: Range<Int>
    }
    struct Pair: Hashable, Sendable {
        let shorter: String
        let longer: String
    }
    let segments: [DiarizationSegment]
    let windows: [Window]
    private let durations: [String:Int]
    private let simultaneous: [String:[String:Int]]
    private let mixed: Set<Int>

    init?(_ segments: [DiarizationSegment], sampleCount: Int, mode: SpeakerCountMode) {
        guard mode == .automatic, sampleCount >= 300 * 16_000, !Task.isCancelled else { return nil }
        var durations = [String:Int](), events = [Int:[(Int,Bool)]]()
        let limit = sampleCount / 16
        for (i,s) in segments.enumerated() {
            guard !s.localSpeaker.isEmpty, s.startMS >= 0, s.endMS <= limit,
                  s.endMS > s.startMS, !Task.isCancelled else { return nil }
            let length = s.endMS - s.startMS
            guard durations[s.localSpeaker,default:0] <= limit - length else { return nil }
            durations[s.localSpeaker,default:0] += length
            guard durations.count <= 64 else { return nil }
            events[s.startMS,default:[]].append((i,true))
            events[s.endMS,default:[]].append((i,false))
        }
        guard durations.count >= 7 else { return nil }

        var previous = 0, active = Set<Int>(), mixed = Set<Int>()
        var best = [Int:Range<Int>](), simultaneous = [String:[String:Int]]()
        for t in events.keys.sorted() {
            guard !Task.isCancelled else { return nil }
            if active.count == 1, let i = active.first, t - previous >= 2_800 {
                // At most one clean example per original segment.
                let span = (previous + 200)..<(t - 200)
                if span.count > (best[i]?.count ?? 0) { best[i] = span }
            } else if active.count > 1 {
                guard active.count <= durations.count else { return nil }
                mixed.formUnion(active)
                for i in active {
                    let a = segments[i].localSpeaker
                    for j in active where j != i {
                        let b = segments[j].localSpeaker
                        guard a != b else { return nil }
                        simultaneous[a,default:[:]][b,default:0] += t - previous
                    }
                }
            }
            for (i,begin) in events[t]! {
                if begin { active.insert(i) } else { active.remove(i) }
            }
            previous = t
        }
        let grouped = Dictionary(grouping:best.keys) { segments[$0].localSpeaker }
        guard grouped.filter({ $0.value.count >= 3 && durations[$0.key,default:0] >= 15_000 }).count >= 2
        else { return nil }
        var windows = [Window]()
        for id in grouped.keys.sorted() {
            guard !Task.isCancelled else { return nil }
            guard let indices = grouped[id], indices.count >= 2 else { continue }
            let options = indices.map { Window(index:$0,span:best[$0]!) }.sorted {
                $0.span.count != $1.span.count ? $0.span.count > $1.span.count :
                    $0.span.lowerBound < $1.span.lowerBound
            }
            var selected = [Window]()
            for gap in [15_000,0] {
                for option in options {
                    if selected.count == 6 { break }
                    let width = min(5_000,option.span.count)
                    let start = option.span.lowerBound + (option.span.count - width) / 2
                    let span = start..<(start + width)
                    guard !selected.contains(where: {
                        $0.span.lowerBound - gap < span.upperBound && span.lowerBound - gap < $0.span.upperBound
                    }) else { continue }
                    selected.append(Window(index:option.index,span:span))
                }
            }
            // Skip the entire review if it would exceed the budget. Truncating
            // the list could hide a competing speaker based on label order.
            guard windows.count + selected.count <= 96 else { return nil }
            windows.append(contentsOf:selected)
        }
        self.segments = segments
        self.durations = durations
        self.mixed = mixed
        self.simultaneous = simultaneous
        self.windows = windows
    }

    private static func unit(_ values: [Double]) -> [Double]? {
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard values.count == 512, norm.isFinite, norm > 1e-6 else { return nil }
        return values.map { $0 / norm }
    }

    /// Each pair must be a clear mutual winner against every available
    /// competitor, including labels with too little support to be changed.
    func matches(_ evidence: [Window:[Float]]) -> Set<Pair> {
        var examples = [String:[[Double]]]()
        for window in windows {
            guard !Task.isCancelled else { return [] }
            guard let vector = evidence[window] else { continue }
            guard let point = Self.unit(vector.map(Double.init)) else { return [] }
            examples[segments[window.index].localSpeaker,default:[]].append(point)
        }
        func dot(_ a: [Double], _ b: [Double]) -> Double {
            var result = 0.0
            for i in a.indices { result += a[i]*b[i] }
            return result
        }
        var centers = [String:[Double]]()
        for (id,clips) in examples where clips.count >= 2 {
            var sum = [Double](repeating:0,count:512)
            for point in clips {
                for i in point.indices { sum[i] += point[i] }
            }
            guard let center = Self.unit(sum) else { return [] }
            centers[id] = center
        }
        var winners = [String:String]()
        for (id,center) in centers {
            guard !Task.isCancelled else { return [] }
            guard let clips = examples[id], clips.count >= 3, durations[id,default:0] >= 15_000 else { continue }
            let ranked = centers.filter { $0.key != id }.map { ($0.key,dot(center,$0.value)) }
                .sorted { $0.1 > $1.1 }
            guard let best = ranked.first, best.1 >= 0.72,
                  best.1 - (ranked.dropFirst().first?.1 ?? -1) >= 0.07,
                  let target = centers[best.0],
                  clips.filter({ dot($0,target) >= 0.50 }).count * 3 >= clips.count * 2 else { continue }
            winners[id] = best.0
        }
        // Keep an original label only on its existing mixed intervals.
        // If every interval would move, skip the entire pair.
        let retained = Set(mixed.map { segments[$0].localSpeaker })
        var result = Set<Pair>()
        for (id,other) in winners where winners[other] == id {
            guard retained.contains(id), let a = durations[id], let b = durations[other], a < b,
                  Double(simultaneous[id]?[other] ?? 0) <= 0.08 * Double(a) else { continue }
            result.insert(Pair(shorter:id,longer:other))
        }
        return result
    }

    func applying(_ verified: Set<Pair>) -> [DiarizationSegment] {
        guard !verified.isEmpty, !Task.isCancelled else { return segments }
        var result = segments
        for i in segments.indices where !mixed.contains(i) {
            guard !Task.isCancelled else { return segments }
            if let match = verified.first(where:{ $0.shorter == segments[i].localSpeaker }) {
                result[i].localSpeaker = match.longer
            }
        }
        return result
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
        guard !plan.windows.isEmpty else {
            guard voiceCheckAllowed,
                  let check = LongMeetingVoiceCheck(segments,sampleCount:samples.count,mode:mode),
                  let model = try? meetingAssets?() else {
                try Task.checkCancellation()
                return segments
            }
            let initial = try await matches(check,samples:samples,model:model)
            guard !initial.isEmpty else { return segments }
            let verified = try await matches(check,samples:samples,model:assets)
            let result = check.applying(initial.intersection(verified))
            try Task.checkCancellation()
            return result
        }
        let extractor = RefinementExtractor(assets: assets)
        let result = await plan.refined { window in
            await extractor.vector(window, samples: samples, segments: segments)
        }
        try Task.checkCancellation()
        return result
    }

    private var voiceCheckAllowed: Bool {
        let process = ProcessInfo.processInfo
        return LongMeetingVoiceCheck.permitted(lowPower:process.isLowPowerModeEnabled,
                                                thermal:process.thermalState)
    }

    // Release each extractor before considering the second model. Failed or
    // incomplete extraction provides no support for changing speaker labels.
    private func matches(_ check: LongMeetingVoiceCheck, samples: [Float],
                         model: any ModelAssetCatalog) async throws -> Set<LongMeetingVoiceCheck.Pair> {
        try Task.checkCancellation()
        guard voiceCheckAllowed,
              let embedder = try? SherpaVoiceEmbedder(assets:model,thresholds:VoiceWindows.thresholds)
        else { return [] }
        var evidence = [LongMeetingVoiceCheck.Window:[Float]]()
        for window in check.windows {
            try Task.checkCancellation()
            guard voiceCheckAllowed else { return [] }
            let span = window.span
            guard VoiceWindows.usable(samples[span.lowerBound * 16 ..< span.upperBound * 16]) else { continue }
            let id = check.segments[window.index].localSpeaker
            guard let vector = try? await embedder.embedding(samples:samples,spanMS:span,
                                                              localSpeaker:id,segments:check.segments)
            else {
                try Task.checkCancellation()
                return []
            }
            evidence[window] = vector
        }
        let result = check.matches(evidence)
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
