import MeetingContract

/// A bounded, meeting-local second look at Sherpa's labels. No saved voice
/// profiles, text, names, or expected speaker order enter the comparison.
public struct VoiceRefinement: Sendable {
    public struct Window: Hashable, Sendable {
        public let index: Int
        public let span: Range<Int>
    }

    private struct Pause: Sendable {
        let left: Window
        let right: Window
        var time: Int { left.span.upperBound + 50 }
    }

    private let segments: [DiarizationSegment]
    private var references: [String: [Window]] = [:]
    private var pauses: [Pause] = []
    private var passages: [Range<Int>] = []
    private var mergeCandidates: [String] = []
    public private(set) var windows: [Window] = []

    public init(segments: [DiarizationSegment], samples: [Float], mode: SpeakerCountMode) {
        self.segments = segments
        guard !Task.isCancelled else { return }
        var labels = Set<String>()
        for segment in segments {
            labels.insert(segment.localSpeaker)
            guard labels.count <= 6, !segment.localSpeaker.isEmpty, !Task.isCancelled else { return }
        }
        if labels.count == 1, mode == .automatic {
            planPassages(samples)
            return
        }
        guard labels.count >= 2 else { return }

        // Only isolated segments. Skip both sides of simultaneous activity,
        // even if there is a long solo interval elsewhere in either segment.
        var mixed: Set<String> = []
        var previousEnd = 0
        for (i, segment) in segments.enumerated() {
            let start = segment.startMS, end = segment.endMS
            guard start >= 0, end > start, end <= samples.count / 16,
                  i == 0 || start >= segments[i-1].startMS, !Task.isCancelled else { return }
            let label = segment.localSpeaker
            defer { previousEnd = max(previousEnd, end) }
            guard start >= previousEnd,
                  i + 1 == segments.count || segments[i+1].startMS >= end else {
                mixed.insert(label)
                continue
            }
            guard end - start >= 2_100 else { continue }
            // Include late evidence without increasing the extraction budget.
            // The first few turns alone can hide a label reused by a newcomer.
            let window = Window(index: i, span: start+50..<min(end-50, start+4050))
            if references[label, default: []].count < 3 {
                references[label, default: []].append(window)
            } else {
                references[label]?[2] = window
            }
            // Keep the cost bounded, and consider a complete sequence of
            // candidate pauses or none of it. Half a sequence can swap a tail.
            if pauses.count < 8, (4_200...16_000).contains(end - start) {
                let cuts = Self.quietBreaks(samples, from: start, to: end, minFrames: 12)
                    .filter { $0 - start >= 2_100 && end - $0 >= 2_100 }
                if pauses.count + cuts.count <= 8 {
                    for t in cuts {
                        pauses.append(Pause(left: Window(index: i, span: t-2050..<t-50),
                                            right: Window(index: i, span: t+50..<t+2050)))
                    }
                }
            }
        }
        // A third label without a usable reference is an unknown competitor.
        if mode == .automatic, references.count == labels.count {
            mergeCandidates = labels.filter { !mixed.contains($0) && references[$0]?.count == 3 }.sorted()
        }
        pauses = pauses.filter { pause in
            let label = segments[pause.left.index].localSpeaker
            return references[label]?.contains { $0.index != pause.left.index } == true &&
                references.contains { $0.key != label && $0.value.count >= 2 }
        }
        guard mergeCandidates.count >= 2 || !pauses.isEmpty else { return }
        windows = references.values.flatMap { $0 }.sorted { $0.index < $1.index }
        windows += pauses.flatMap { [$0.left, $0.right] }
    }

    // Sherpa can treat an entire short dialogue as one voice. Only consider
    // a complete partition into long, isolated passages. Never infer a speaker
    // for overlapping or uncovered audio or from a sample of a long meeting.
    private mutating func planPassages(_ samples: [Float]) {
        guard segments.count <= 10, (12_600...60_000).contains(samples.count / 16) else { return }
        var previousEnd = 0
        var candidates: [Window] = []
        for (i, segment) in segments.enumerated() {
            let start = segment.startMS, end = segment.endMS
            guard !Task.isCancelled, start >= previousEnd, end <= samples.count / 16,
                  end > start, end - start >= 2_100 else { return }
            previousEnd = end
            let cuts = Self.quietBreaks(samples, from: start, to: end, minFrames: 30)
            var low = start
            for high in cuts + [end] {
                guard (2_100...5_000).contains(high - low), candidates.count < 10 else { return }
                let inset = max(50, (high - low - 4_000 + 1) / 2)
                candidates.append(Window(index: i, span: low+inset..<high-inset))
                passages.append(low..<high)
                low = high
            }
        }
        if candidates.count >= 6, !Task.isCancelled { windows = candidates }
    }

    // Find runs of 10 ms frames below 1/50 of the strong speech amplitude.
    // A pause only proposes a cut. Both sides must independently match.
    private static func quietBreaks(_ samples: [Float], from start: Int, to end: Int, minFrames: Int) -> [Int] {
        var power = [Float]()
        for ms in stride(from: start, through: end - 10, by: 10) {
            var sum: Float = 0
            for value in samples[ms*16..<(ms+10)*16] { sum += value * value }
            power.append(sum / 160)
        }
        let strong = power.sorted()[power.count * 85 / 100]
        guard strong >= 0.004 * 0.004 else { return [] }
        var cuts = [Int]()
        var quiet = 0
        for (i, value) in power.enumerated() {
            if value <= strong / 2_500 { quiet += 1; continue }
            let center = start + i * 10 - quiet * 5
            if quiet >= minFrames { cuts.append(center) }
            quiet = 0
        }
        return cuts
    }

    private static func unit(_ values: [Float]?) -> [Float]? {
        guard !Task.isCancelled, let values, values.count == 512 else { return nil }
        let norm = values.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
        guard norm.isFinite, norm > 1e-6 else { return nil }
        return values.map { $0 / norm }
    }

    private static func cosine(_ x: [Float], _ y: [Float]) -> Float {
        zip(x, y).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }

    // Require three examples per voice and evidence for both voices in both
    // halves of the recording. One change of microphone or a lone outlier is
    // insufficient. Every within-voice pair must beat every competing pair.
    private func recoverDialogue(using extract: @Sendable (Window) async -> [Float]?) async -> [DiarizationSegment] {
        var vectors = [[Float]]()
        var groups = [Bool]()
        var changes = 0
        var weakestSame: Float = 1, strongestOther: Float = -1
        let half = windows.count / 2
        for (i, window) in windows.enumerated() {
            guard !Task.isCancelled, let vector = Self.unit(await extract(window)) else { return segments }
            let second = vectors.first.map { Self.cosine(vector, $0) < 0.70 } ?? false
            for j in 0..<i {
                let score = Self.cosine(vector, vectors[j])
                if groups[j] == second { weakestSame = min(weakestSame, score) }
                else { strongestOther = max(strongestOther, score) }
            }
            guard weakestSame >= 0.70, strongestOther <= 0.65,
                  weakestSame - strongestOther >= 0.14 else { return segments }
            if let previous = groups.last, previous != second { changes += 1 }
            groups.append(second)
            vectors.append(vector)
            // Stop early on ordinary monologues.
            if groups.count == half, !groups.contains(true) { return segments }
        }
        let count = groups.filter { $0 }.count
        // A single stretch with different acoustics can be a room or mic change.
        guard changes >= 3, min(count, groups.count - count) >= 3,
              Set(groups.suffix(half)).count == 2, !Task.isCancelled else { return segments }
        let original = segments[0].localSpeaker
        return zip(groups, passages).map { second, span in
            DiarizationSegment(localSpeaker: second ? original + ".2" : original,
                               startMS: span.lowerBound, endMS: span.upperBound)
        }
    }

    /// Extract only when the comparison can still succeed. Examples are
    /// local to this call, and each window goes through the model at most once.
    public func refined(using extract: @Sendable (Window) async -> [Float]?) async -> [DiarizationSegment] {
        guard !windows.isEmpty, !Task.isCancelled else { return segments }
        if !passages.isEmpty { return await recoverDialogue(using: extract) }
        var normalized = [Window: [Float]]()
        var examined = Set<Window>()
        func collect(_ window: Window) async {
            guard !Task.isCancelled, examined.insert(window).inserted else { return }
            normalized[window] = Self.unit(await extract(window))
        }
        func collectReferences() async {
            for label in references.keys.sorted() {
                for window in references[label, default: []] { await collect(window) }
            }
        }
        func similarity(_ a: Window, _ b: Window) -> Float {
            guard let x = normalized[a], let y = normalized[b] else { return -1 }
            return Self.cosine(x, y)
        }

        // Three distinct examples on each side, all nine pairings strong.
        // Reject close alternatives, transitive chains and overlapping labels.
        var merged: [String:String] = [:]
        pairs: for (i, a) in mergeCandidates.enumerated() {
            for b in mergeCandidates.dropFirst(i+1) {
                let left = references[a, default: []], right = references[b, default: []]
                await collect(left[0])
                // Every possible merge needs evidence from every label, either
                // as a participant or as a rival. Stop at the first missing one.
                guard normalized[left[0]] != nil else { break pairs }
                await collect(right[0])
                guard normalized[right[0]] != nil else { break pairs }
                guard similarity(left[0], right[0]) >= 0.77 else { continue }
                await collectReferences()
                let scores = left.flatMap { x in right.map { similarity(x, $0) } }
                guard let weakest = scores.min(), weakest >= 0.77,
                      scores.reduce(0, +) / Float(scores.count) >= 0.82,
                      [left, right].allSatisfy({ group in
                          group.allSatisfy { x in group.allSatisfy { similarity(x, $0) >= 0.65 } }
                      }) else { continue }
                let rivals = references.filter { $0.key != a && $0.key != b }.flatMap(\.value)
                guard rivals.allSatisfy({ rival in
                    normalized[rival] != nil && (left + right).allSatisfy { similarity($0, rival) < weakest - 0.10 }
                }) else { continue }
                merged[b] = a
            }
        }

        // A recording with ambiguous cluster identities is not a safe source
        // of reference voices for filling missed changes.
        guard !Task.isCancelled else { return segments }
        if !merged.isEmpty {
            var result = segments
            for i in result.indices {
                guard !Task.isCancelled else { return segments }
                if let label = merged[result[i].localSpeaker] { result[i].localSpeaker = label }
            }
            return result
        }
        var distinct = [Pause]()
        for pause in pauses {
            await collect(pause.left)
            guard normalized[pause.left] != nil else { continue }
            await collect(pause.right)
            if normalized[pause.right] != nil,
               similarity(pause.left, pause.right) <= 0.55 { distinct.append(pause) }
        }
        guard !distinct.isEmpty, !Task.isCancelled else { return segments }
        await collectReferences()
        guard !Task.isCancelled else { return segments }

        // An incoming voice must agree with two *other* segments. A single
        // independent example can only confirm the existing speaker.
        func match(_ window: Window, original: String) -> String? {
            var ranking: [(label: String, score: Float, supported: Bool)] = []
            for (label, anchors) in references {
                let peers = anchors.filter { $0.index != window.index && normalized[$0] != nil }
                    .sorted { similarity(window, $0) > similarity(window, $1) }
                guard let best = peers.first else { continue }
                var score = similarity(window, best)
                var supported = label == original
                if peers.count >= 2 {
                    // Cosine with the unit centroid of two independent anchors.
                    let agreement = similarity(best, peers[1])
                    if agreement >= 0.65 {
                        let second = similarity(window, peers[1])
                        supported = supported || second >= 0.70
                        score = (score + second) / (2 + 2 * agreement).squareRoot()
                    }
                }
                ranking.append((label, score, supported))
            }
            ranking.sort { $0.score > $1.score }
            guard ranking.count >= 2, let winner = ranking.first, winner.supported,
                  winner.score >= 0.76, winner.score - ranking[1].score >= 0.14 else { return nil }
            return winner.label
        }

        let bySegment = Dictionary(grouping: distinct, by: \.left.index)
        var output = [DiarizationSegment]()
        for (index, segment) in segments.enumerated() {
            guard !Task.isCancelled else { return segments }
            let label = segment.localSpeaker
            guard let possible = bySegment[index] else { output.append(segment); continue }
            let cuts = possible.compactMap { p -> (time: Int, before: String, after: String)? in
                guard let a = match(p.left, original: label), let b = match(p.right, original: label),
                      a != b, a == label || b == label else { return nil }
                return (p.time, a, b)
            }
            guard let first = cuts.first,
                  zip(cuts, cuts.dropFirst()).allSatisfy({ $0.after == $1.before && $1.time - $0.time >= 2100 })
            else { output.append(segment); continue }
            var pieces: [DiarizationSegment] = []
            var start = segment.startMS, speaker = first.before
            for cut in cuts {
                pieces.append(DiarizationSegment(localSpeaker: speaker, startMS: start, endMS: cut.time))
                start = cut.time
                speaker = cut.after
            }
            pieces.append(DiarizationSegment(localSpeaker: speaker, startMS: start, endMS: segment.endMS))
            if pieces.allSatisfy({ $0.localSpeaker == label || $0.endMS - $0.startMS <= 4200 }) {
                output.append(contentsOf: pieces)
            } else { output.append(segment) }
        }
        return output
    }
}
