import MeetingContract
import SpeakerAttribution
import Testing

struct VoiceRefinementTests {
    private func activity(_ label: String, _ a: Int, _ b: Int) -> DiarizationSegment {
        .init(localSpeaker: label, startMS: a, endMS: b)
    }
    private func audio(_ ms: Int, pauses: [Int] = [], halfWidth: Int = 90) -> [Float] {
        var signal = Array(repeating: Float(0.04), count: 16 * ms)
        for center in pauses {
            for i in (center - halfWidth) * 16..<(center + halfWidth) * 16 { signal[i] = 0 }
        }
        return signal
    }
    private func vector(_ x: Float, _ y: Float) -> [Float] {
        [x, y] + Array(repeating: 0, count: 510)
    }

    @Test func mergingRequiresEveryPairAndAutomaticMode() async {
        let rows = (0..<6).map { i in activity(i % 2 == 0 ? "a" : "b", i * 3_000, i * 3_000 + 2_500) }
        let signal = audio(18_000)
        let plan = VoiceRefinement(segments: rows, samples: signal, mode: .automatic)
        #expect(plan.windows.count == 6)
        var vectors = Dictionary(uniqueKeysWithValues: plan.windows.map { ($0, vector(2, 0.1)) })
        let result = await plan.applying(vectors)
        #expect(Set(result.map(\.localSpeaker)) == ["a"])
        #expect(result.map(\.startMS) == rows.map(\.startMS))
        #expect(result.map(\.endMS) == rows.map(\.endMS))
        let fixed = VoiceRefinement(segments: rows, samples: signal, mode: .knownDiagnostic(2))
        #expect(await fixed.applying(vectors) == rows)
        if let last = plan.windows.last {
            for bad in [vector(0, 1), vector(0, 0), vector(.nan, 0), [1, 2]] {
                vectors[last] = bad
                #expect(await plan.applying(vectors) == rows)
            }
            vectors[last] = nil
            #expect(await plan.applying(vectors) == rows)
        }
    }

    @Test func noMergeThroughCompetingLabelsOrConcurrentSpeech() async {
        let base = (0..<6).map { i in activity(i % 2 == 0 ? "a" : "b", i * 3_000, i * 3_000 + 2_500) }
        let variants = [base + [activity("c", 18_000, 21_000)],
                        base + [activity("c", 18_000, 18_500)],
                        base + [activity("a", 18_000, 21_000), activity("b", 20_000, 22_000)]]
        for rows in variants {
            let plan = VoiceRefinement(segments: rows, samples: audio(22_000), mode: .automatic)
            let vectors = Dictionary(uniqueKeysWithValues: plan.windows.map { ($0, vector(1, 0)) })
            #expect(await plan.applying(vectors) == rows)
        }
    }

    @Test func aDifferentVoiceLateInTheMeetingVetoesAMerge() async {
        let rows = (0..<8).map { i in activity(i % 2 == 0 ? "a" : "b", i * 3_000, i * 3_000 + 2_500) }
        let plan = VoiceRefinement(segments: rows, samples: audio(24_000), mode: .automatic)
        #expect(plan.windows.count == 6)
        let vectors = Dictionary(uniqueKeysWithValues: plan.windows.map { window in
            (window, window.index == 7 ? vector(0, 1) : vector(1, 0))
        })
        #expect(await plan.applying(vectors) == rows)
    }

    @Test func distinctVoicesNeedOnlyOneProbeEach() async {
        let rows = (0..<18).map { i in activity(String(i % 6), i * 2_200, i * 2_200 + 2_100) }
        let signal = audio(42_000)
        let plan = VoiceRefinement(segments: rows, samples: signal, mode: .automatic)
        let probes = Probes()
        let result = await plan.refined { window in
            await probes.record(window)
            var embedding = [Float](repeating: 0, count: 512)
            embedding[window.index % 6] = 1
            return embedding
        }
        #expect(result == rows)
        let calls = await probes.calls
        #expect(calls.count == 6)
        #expect(Set(calls).count == calls.count)
        let crowded = rows + [activity("extra", 39_600, 41_800)]
        #expect(VoiceRefinement(segments: crowded, samples: signal, mode: .automatic).windows.isEmpty)
    }

    @Test func unusableFirstExampleStopsAnImpossibleMerge() async {
        let rows = (0..<6).map { i in activity(i % 2 == 0 ? "a" : "b", i * 3_000, i * 3_000 + 2_500) }
        let plan = VoiceRefinement(segments: rows, samples: audio(18_000), mode: .automatic)
        let probes = Probes()
        let result = await plan.refined { window in
            await probes.record(window)
            return nil
        }
        #expect(result == rows)
        #expect(await probes.calls.count == 1)
    }

    @Test func cancellationBeforeOrDuringExtractionNeverPublishesPartialChanges() async {
        let rows = (0..<6).map { i in activity(i % 2 == 0 ? "a" : "b", i * 3_000, i * 3_000 + 2_500) }
        let samples = audio(18_000)
        let plan = VoiceRefinement(segments: rows, samples: samples, mode: .automatic)
        let sameVoice = vector(1, 0)
        for stop in [0, 1, 6] {
            let probes = Probes()
            let task = Task {
                if stop == 0 {
                    withUnsafeCurrentTask { $0?.cancel() }
                    #expect(VoiceRefinement(segments: rows, samples: samples, mode: .automatic).windows.isEmpty)
                }
                return await plan.refined { window in
                    await probes.record(window)
                    if await probes.calls.count == stop { withUnsafeCurrentTask { $0?.cancel() } }
                    return sameVoice
                }
            }
            #expect(await task.value == rows)
            #expect(await probes.calls.count == stop)
        }
    }

    @Test func hiddenReplyNeedsIndependentEvidenceOnBothSides() async {
        let rows = [activity("a", 0, 2_500), activity("b", 3_000, 5_500),
                    activity("b", 6_000, 8_500), activity("a", 9_000, 18_000)]
        let plan = VoiceRefinement(segments: rows, samples: audio(18_000, pauses: [12_000, 15_000]),
                                   mode: .knownDiagnostic(2))
        var vectors = Dictionary(uniqueKeysWithValues: plan.windows.map { window in
            let inside = window.span.lowerBound >= 12_000 && window.span.upperBound <= 15_000
            return (window, inside || rows[window.index].localSpeaker == "b" ? vector(0, 1) : vector(1, 0))
        })
        #expect(await plan.applying(vectors) == Array(rows.dropLast()) + [
            activity("a", 9_000, 12_000), activity("b", 12_000, 15_000), activity("a", 15_000, 18_000)
        ])
        for window in plan.windows where window.index == 1 { vectors[window] = nil }
        #expect(await plan.applying(vectors) == rows)
        #expect(await plan.applying([:]) == rows)
        let noBreak = VoiceRefinement(segments: rows, samples: audio(18_000), mode: .automatic)
        #expect(noBreak.windows.isEmpty)
    }

    @Test func recoveringTwoVoicesNeedsCompleteAndIndependentPassages() async {
        let source = [activity("only", 0, 24_000)]
        let breaks = Array(stride(from: 3_000, to: 24_000, by: 3_000))
        let signal = audio(24_000, pauses: breaks, halfWidth: 180)
        let plan = VoiceRefinement(segments: source, samples: signal, mode: .automatic)
        #expect(plan.windows.count == 8)
        // Deliberately include adjacent turns of the same person.
        let second: Set<Int> = [1, 2, 4, 7]
        var evidence = Dictionary(uniqueKeysWithValues: plan.windows.enumerated().map { i, window in
            (window, second.contains(i) ? vector(0, 1) : vector(1, 0))
        })
        let rows = await plan.applying(evidence)
        #expect(rows.count == 8)
        #expect(Set(rows.map(\.localSpeaker)).count == 2)
        for (index, row) in rows.enumerated() {
            #expect((row.localSpeaker != "only") == second.contains(index))
            #expect(row.startMS == index * 3_000)
            #expect(row.endMS == (index + 1) * 3_000)
        }

        let fixed = VoiceRefinement(segments: source, samples: signal, mode: .knownDiagnostic(1))
        #expect(fixed.windows.isEmpty)
        let overlap = VoiceRefinement(segments: source + [activity("only", 20_000, 24_000)],
                                      samples: signal, mode: .automatic)
        #expect(overlap.windows.isEmpty)
        if let last = plan.windows.last {
            // A third distinct voice, ambiguous match or missing window vetoes
            // the entire change, including earlier, well-supported boundaries.
            evidence[last] = [0, 0, 1] + Array(repeating: 0, count: 509)
            #expect(await plan.applying(evidence) == source)
            evidence[last] = vector(0.7, 0.7)
            #expect(await plan.applying(evidence) == source)
            evidence[last] = nil
            #expect(await plan.applying(evidence) == source)
        }
    }

    @Test func monologuesStopEarlyAndAnIsolatedVoiceChangeDoesNotDivideTheMeeting() async {
        let source = (0..<8).map { i in activity("only", i * 3_000, i * 3_000 + 2_500) }
        let plan = VoiceRefinement(segments: source, samples: audio(24_000), mode: .automatic)
        let probes = Probes()
        let one = vector(1, 0), another = vector(0, 1)
        let result = await plan.refined { window in
            await probes.record(window)
            return one
        }
        #expect(result == source)
        #expect(await probes.calls.count == 4)
        for subset in [Set([2, 3, 4, 5, 6, 7]), Set([1, 5]), Set([3, 4, 5, 6])] {
            let output = await plan.refined { subset.contains($0.index) ? another : one }
            #expect(output == source)
        }
    }

    @Test func manyPausesStayWithinTheWindowBudget() async {
        let rows = (0..<18).map { i in activity(String(i % 6), i * 5_000, i * 5_000 + 4_800) }
        let breaks = rows.map { $0.startMS + 2_400 }
        let plan = VoiceRefinement(segments: rows, samples: audio(90_000, pauses: breaks), mode: .automatic)
        #expect(plan.windows.count == 34) // 6 labels × 3 references + 8 pauses × 2 sides
        #expect(plan.windows.allSatisfy { (2_000...4_000).contains($0.span.count) })
        let probes = Probes()
        let sameVoice = vector(1, 0)
        let result = await plan.refined { window in
            await probes.record(window)
            return sameVoice
        }
        #expect(result == rows) // Every possible merge has an equally strong rival.
        let calls = await probes.calls
        #expect(calls.count == 34)
        #expect(Set(calls).count == calls.count)
    }

    @Test func noProbeForMalformedOrTooShortActivity() async {
        let signal = audio(9_000, pauses: [3_000, 6_000])
        let a = activity("a", 0, 9_000)
        for rows in [[], [a], [a, activity("b", -1, 4_000)], [a, activity("b", 8_000, 9_001)]] {
            let plan = VoiceRefinement(segments: rows, samples: signal, mode: .automatic)
            #expect(plan.windows.isEmpty)
            #expect(await plan.applying([:]) == rows)
        }
    }
}

private actor Probes {
    private(set) var calls: [VoiceRefinement.Window] = []
    func record(_ window: VoiceRefinement.Window) { calls.append(window) }
}

private extension VoiceRefinement {
    func applying(_ vectors: [Window:[Float]]) async -> [DiarizationSegment] {
        await refined { vectors[$0] }
    }
}
