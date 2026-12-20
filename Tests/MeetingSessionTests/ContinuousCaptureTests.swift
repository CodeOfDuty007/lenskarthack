import MeetingContract
import MeetingSession
import Testing

// Low sample rates exercise the same time boundaries without allocating hours of audio.
@Test(arguments: [true, false])
func continuousCaptureChecksRoomOnceAndPreservesGaps(available: Bool) throws {
    var audio = AudioBufferLedger(sampleRate: 10)
    var requests: [Int] = []
    let check: (Int) -> Bool = { requests.append($0); return available }
    var source = [Float](repeating: 0.25, count: 599)
    let original = source
    #expect(audio.accept(.init(startSample: 0, samples: source), continuousPCM: true, canReserve: check) == true)
    #expect(requests.isEmpty)
    source[0] = 1
    #expect(audio.accept(.init(startSample: 600, samples: [2, 3]), continuousPCM: true, canReserve: check) == true)
    #expect(audio.accept(.init(startSample: 601, samples: [9]), continuousPCM: true, canReserve: check) == false)
    #expect(audio.accept(.init(startSample: 605, samples: [4, 5]), continuousPCM: true, canReserve: check) == true)
    #expect(requests == [72_000 * MemoryLayout<Float>.stride])
    #expect(audio.gaps == [
        Gap(startMS: 59_900, endMS: 60_000, reason: .bufferLoss),
        Gap(startMS: 60_200, endMS: 60_500, reason: .bufferLoss)
    ])
    let result = audio.closeContinuous()
    let drained = try #require(result)
    #expect(drained == [CaptureBuffer(startSample: 0, samples: original + [0, 2, 3, 0, 0, 0, 4, 5])])
    #expect(audio.durationMS == 60_700)
    #expect(audio.accept(.init(startSample: 607, samples: [6]), continuousPCM: true, canReserve: check) == false)
    #expect(audio.closeContinuous() == [])
}

@Test func shortCaptureAndSingleImportAvoidEarlyReservation() throws {
    var requests = 0
    let check: (Int) -> Bool = { _ in requests += 1; return true }
    var short = AudioBufferLedger(sampleRate: 1)
    for i in 0..<59 {
        #expect(short.accept(.init(startSample: i, samples: [Float(i)]), continuousPCM: true, canReserve: check) == true)
    }
    #expect(short.closeContinuous()?.first?.samples == (0..<59).map { Float($0) })

    var file = AudioBufferLedger(sampleRate: 1)
    let samples = [Float](repeating: 0.125, count: 7_200)
    #expect(file.accept(.init(startSample: 0, samples: samples), continuousPCM: true, canReserve: check) == true)
    let result = file.closeContinuous()
    let output = try #require(result?.first?.samples)
    let shared = samples.withUnsafeBufferPointer { input in
        output.withUnsafeBufferPointer { input.baseAddress == $0.baseAddress }
    }
    #expect(shared)
    #expect(requests == 0)
}

@Test func ordinaryLedgerRetainsTapBoundariesPastOneMinute() {
    var audio = AudioBufferLedger(sampleRate: 1)
    let taps = (0..<70).map { CaptureBuffer(startSample: $0, samples: [Float($0)]) }
    for tap in taps { #expect(audio.accept(tap) == true) }
    #expect(audio.closeAndDrain() == taps)
}

@Test func continuousCaptureRetainsTailBeyondReservation() throws {
    var audio = AudioBufferLedger(sampleRate: 1)
    let first = [Float](repeating: 0.5, count: 59)
    let middle = [Float](repeating: 0.25, count: 7_140)
    let taps = [
        CaptureBuffer(startSample: 0, samples: first),
        CaptureBuffer(startSample: 59, samples: [-1]),
        CaptureBuffer(startSample: 60, samples: middle),
        CaptureBuffer(startSample: 7_200, samples: [1, 2]),
        CaptureBuffer(startSample: 7_204, samples: [3])
    ]
    for tap in taps {
        #expect(audio.accept(tap, continuousPCM: true, canReserve: { _ in true }) == true)
    }
    let result = audio.closeContinuous()
    let drained = try #require(result)
    #expect(drained.count == 1)
    #expect(drained.first?.samples == first + [-1] + middle + [1, 2, 0, 0, 3])
    #expect(audio.durationMS == 7_205_000)
}

@Test func continuousCaptureHandlesLongInterruptionAndCorruptClock() throws {
    var audio = AudioBufferLedger(sampleRate: 1)
    let prefix = [Float](repeating: 0.5, count: 58)
    #expect(audio.accept(.init(startSample: 1, samples: prefix), continuousPCM: true) == true)
    #expect(audio.accept(.init(startSample: 59, samples: [1]), continuousPCM: true, canReserve: { _ in true }) == true)
    var corrupted = audio
    #expect(audio.accept(.init(startSample: 130, samples: [-1]), continuousPCM: true) == true)
    let expected = [Float(0)] + prefix + [Float(1)] + [Float](repeating: 0, count: 70) + [Float(-1)]
    let result = audio.closeContinuous()
    let drained = try #require(result)
    #expect(drained.first?.samples == expected)
    // Include the one leading frame that was filled during capture.
    #expect(corrupted.accept(.init(startSample: 7_260, samples: [1]), continuousPCM: true) == true)
    #expect(corrupted.closeContinuous() == nil)
    #expect(corrupted.closeAndDrain().isEmpty)
}

@Test(arguments: [true, false])
func continuousDrainRestoresMultipleGapsAndIsolatesSharedCopies(room: Bool) throws {
    var audio = AudioBufferLedger(sampleRate: 1)
    let prefix = [Float](repeating: 0.25, count: 59)
    let taps = [
        CaptureBuffer(startSample: 0, samples: prefix),
        CaptureBuffer(startSample: 59, samples: [-0.5]),
        CaptureBuffer(startSample: 121, samples: [0.5, -0.25])
    ]
    for tap in taps {
        #expect(audio.accept(tap, continuousPCM: true, canReserve: { _ in room }) == true)
    }
    var shortCopy = audio
    let run = (0..<144).map { Float($0 - 72) / 128 }
    #expect(audio.accept(.init(startSample: 124, samples: run), continuousPCM: true) == true)
    #expect(audio.accept(.init(startSample: 268, samples: [-1, 1]), continuousPCM: true) == true)
    #expect(audio.accept(.init(startSample: 269, samples: [1]), continuousPCM: true) == false)

    var expected = prefix + [-0.5]
    expected += [Float](repeating: 0, count: 61)
    expected += [0.5, -0.25]
    let short = shortCopy.closeContinuous()
    #expect(short?.first?.samples == expected)
    expected += [0] + run + [-1, 1]
    let result = audio.closeContinuous()
    #expect(result == [CaptureBuffer(startSample: 0, samples: expected)])
    #expect(audio.gaps == [
        Gap(startMS: 60_000, endMS: 121_000, reason: .bufferLoss),
        Gap(startMS: 123_000, endMS: 124_000, reason: .bufferLoss)
    ])
    #expect(audio.durationMS == 270_000)
    #expect(audio.closeAndDrain().isEmpty)
}

@Test func continuousDrainRestoresDeferredPrefixBeforeOverflowTail() throws {
    var audio = AudioBufferLedger(sampleRate: 1)
    let prefix = [Float](repeating: 0.75, count: 59)
    #expect(audio.accept(.init(startSample: 0, samples: prefix), continuousPCM: true) == true)
    #expect(audio.accept(.init(startSample: 59, samples: [1]), continuousPCM: true,
                         canReserve: { _ in true }) == true)
    #expect(audio.accept(.init(startSample: 121, samples: [-1]), continuousPCM: true) == true)
    var invalid = audio
    #expect(audio.accept(.init(startSample: 7_200, samples: [0.5, -0.5]), continuousPCM: true) == true)
    let drained = audio.closeContinuous()
    let samples = try #require(drained?.first?.samples)
    var expected = prefix + [1]
    expected += [Float](repeating: 0, count: 61)
    expected += [-1]
    expected += [Float](repeating: 0, count: 7_078)
    #expect(samples == expected + [0.5, -0.5])
    #expect(invalid.accept(.init(startSample: 8_000, samples: [1]), continuousPCM: true) == true)
    #expect(invalid.closeContinuous() == nil)
    #expect(invalid.closeAndDrain().isEmpty)
}
