import Testing
@testable import SpeechPipeline

@Test func previewAudioKeepsExactTimelineAcrossWrapsAndGaps() {
    for capacity in [1, 2, 17, 160, 513, 8_000] {
        var ring = PreviewAudioWindow(capacity: capacity)
        var reference: [Float] = []
        var seed: UInt32 = 42
        for index in 0..<120 {
            if index == 60 { ring.reset(); reference = [] }
            seed = 1664525 &* seed &+ 1013904223
            let size = index % 10 == 0 ? [0, capacity, capacity + 1][index / 10 % 3] : Int(seed % 521)
            let input = (0..<size).map { Float(index * 10_000 + $0) }
            let previous = ring.snapshot()
            ring.append(input)
            #expect(previous == reference)
            reference.append(contentsOf: input)
            reference = Array(reference.suffix(capacity))
            #expect(ring.count == reference.count)
            #expect(ring.snapshot() == reference)
        }
    }
}
