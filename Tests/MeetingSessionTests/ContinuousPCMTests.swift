import MeetingContract
import MeetingSession
import Testing

@Test func continuousDrainPreservesLeadingAndInternalGapsAndTail() {
    var audio = AudioBufferLedger(sampleRate:1_000)
    #expect(audio.accept(.init(startSample:1, samples:[1,2,3])) == true)
    #expect(audio.accept(.init(startSample:3,samples:[7])) == false)
    #expect(audio.accept(.init(startSample:5,samples:[4])) == true)
    #expect(audio.accept(.init(startSample:6,samples:[5,6])) == true)
    #expect(audio.closeContinuous() == [CaptureBuffer(startSample:0, samples:[0,1,2,3,0,4,5,6])])
    #expect(audio.gaps == [Gap(startMS:0,endMS:1,reason:.bufferLoss), Gap(startMS:4,endMS:5,reason:.bufferLoss)])
    #expect(audio.durationMS == 8)
    #expect(audio.accept(.init(startSample:8,samples:[9])) == false)
    #expect(audio.closeAndDrain().isEmpty)
}

@Test func continuousDrainRejectsCorruptedTimestampBeforeAllocating() {
    var audio = AudioBufferLedger()
    #expect(audio.accept(.init(startSample:1_000_000_000, samples:[0.2])) == true)
    #expect(audio.closeContinuous() == nil)
    #expect(audio.closeAndDrain().isEmpty)
}

@Test func singleFileBufferIsSharedWithoutASecondPCMAllocation() {
    let original = (0..<4096).map { Float($0) }
    var audio = AudioBufferLedger()
    audio.accept(.init(startSample:0,samples:original))
    let drained = audio.closeContinuous()?.first?.samples ?? []
    let sameStorage = original.withUnsafeBufferPointer { initial in
        drained.withUnsafeBufferPointer { $0.baseAddress == initial.baseAddress }
    }
    #expect(sameStorage)
}
