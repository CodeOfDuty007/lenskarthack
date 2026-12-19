import MeetingContract

/// Mono samples on the original capture timeline. The adapter supplies only
/// valid frames (including a short tail), never capacity or zero padding.
public struct CaptureBuffer: Sendable, Equatable {
    public let startSample: Int
    public let samples: [Float]

    public init(startSample: Int, samples: [Float]) {
        self.startSample = startSample
        self.samples = samples
    }
}

/// Single owner, driven in capture order. Live recognition never consumes this queue.
public struct AudioBufferLedger: Sendable {
    public let sampleRate: Int
    public private(set) var endSample = 0
    public private(set) var gaps: [Gap] = []
    private var pending: [CaptureBuffer] = []
    private var closed = false

    public init(sampleRate: Int = 16_000) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
    }

    public var durationMS: Int { endSample * 1_000 / sampleRate }

    @discardableResult
    public mutating func accept(_ buffer: CaptureBuffer) -> Bool {
        guard !closed, !buffer.samples.isEmpty, buffer.startSample >= endSample,
              buffer.startSample <= Int.max / 1_000 - buffer.samples.count else { return false }
        if buffer.startSample > endSample {
            gaps.append(Gap(startMS: durationMS, endMS: buffer.startSample * 1_000 / sampleRate,
                            reason: .bufferLoss))
        }
        pending.append(buffer)
        endSample = buffer.startSample + buffer.samples.count
        return true
    }

    public mutating func closeAndDrain() -> [CaptureBuffer] {
        closed = true
        defer { pending = [] }
        return pending
    }
}

/// A-only input to the local final recognizer. No samples cross MeetingContract.
public struct CapturedAudio: Sendable {
    package let originMS: Int
    package let stopMS: Int?
    package let drainedMS: Int
    package let lastPreview: LiveSnapshot?
    public let request: SessionStart
    public let sampleRate: Int
    public let buffers: [CaptureBuffer]
    public let durationMS: Int
    public let gaps: [Gap]
}
