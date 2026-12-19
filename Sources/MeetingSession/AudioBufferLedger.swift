import MeetingContract
#if canImport(Darwin)
import Darwin
#endif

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
    private var skipped = 0
    private var continuous: [Float] = []

    public init(sampleRate: Int = 16_000) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
    }

    public var durationMS: Int { endSample * 1_000 / sampleRate }

    @discardableResult
    public mutating func accept(_ buffer: CaptureBuffer) -> Bool {
        accept(buffer, continuousPCM: false)
    }

    /// Only the continuous finalizer can replace taps with an equivalent PCM
    /// prefix. A single imported recording and ordinary ledgers retain their
    /// original storage. No preview ever takes a reference to this prefix.
    package mutating func accept(_ buffer: CaptureBuffer, continuousPCM: Bool,
                                 canReserve: ((Int) -> Bool)? = nil) -> Bool {
        guard !closed, !buffer.samples.isEmpty, buffer.startSample >= endSample,
              buffer.startSample <= Int.max / 1_000 - buffer.samples.count else { return false }
        if buffer.startSample > endSample {
            skipped += buffer.startSample - endSample
            gaps.append(Gap(startMS: durationMS, endMS: buffer.startSample * 1_000 / sampleRate,
                            reason: .bufferLoss))
        }
        let next = buffer.startSample + buffer.samples.count
        // Limit silence filled during capture. A longer gap waits for drain.
        let eligible = continuousPCM && sampleRate <= 16_000 &&
            next <= sampleRate * 7_200 && skipped <= sampleRate * 60
        if eligible && !pending.isEmpty && endSample < sampleRate * 60 && next >= sampleRate * 60 {
            // At one minute the existing taps contain at most ~4 MB. Reserve
            // once, without initializing unrecorded pages or growing the array
            // geometrically on the audio path.
            let capacity = sampleRate * 7_200
            if (canReserve ?? Self.hasHeadroom)(capacity * MemoryLayout<Float>.stride) {
                continuous.reserveCapacity(capacity)
                for tap in pending { Self.append(tap, to: &continuous) }
                pending = []
            }
        }
        if eligible && !continuous.isEmpty {
            Self.append(buffer, to: &continuous)
        } else {
            // Long interruptions and takes beyond the reservation retain
            // subsequent taps for the original checked drain.
            sealPrefix()
            pending.append(buffer)
        }
        endSample = next
        return true
    }

    private static func hasHeadroom(_ bytes: Int) -> Bool {
        #if os(iOS)
        // Leave at least one further PCM allocation available to the app.
        guard os_proc_available_memory() >= 2 * bytes else { return false }
        #endif
        #if canImport(Darwin)
        // Array.reserveCapacity cannot throw. Check for allocation failure
        // before requesting its storage. This is an advisory snapshot.
        guard let probe = malloc(bytes + Int(getpagesize())) else { return false }
        free(probe)
        return true
        #else
        return false
        #endif
    }

    private static func append(_ tap: CaptureBuffer, to samples: inout [Float]) {
        let gap = tap.startSample - samples.count
        if gap > 0 { samples.append(contentsOf: repeatElement(0, count: gap)) }
        samples.append(contentsOf: tap.samples)
    }

    private mutating func sealPrefix() {
        guard !continuous.isEmpty else { return }
        pending.append(CaptureBuffer(startSample: 0, samples: continuous))
        continuous = []
    }

    /// Pass a contiguous recording through unchanged. For a short recording
    /// or a fallback, release each tap as it is copied. Reject a corrupt clock
    /// before attempting to allocate more than two hours of missing samples.
    package mutating func closeContinuous() -> [CaptureBuffer]? {
        guard !closed else { return [] }
        sealPrefix()
        if pending.isEmpty || (pending.count == 1 && pending[0].startSample == 0) {
            return closeAndDrain()
        }
        closed = true
        defer { pending = [] }
        guard skipped / sampleRate <= 7_200, Int32(exactly:endSample) != nil else { return nil }
        var timeline: [Float] = []
        timeline.reserveCapacity(endSample)
        for i in pending.indices {
            Self.append(pending[i], to: &timeline)
            pending[i] = CaptureBuffer(startSample:0, samples:[])
        }
        return [CaptureBuffer(startSample:0, samples:timeline)]
    }

    public mutating func closeAndDrain() -> [CaptureBuffer] {
        sealPrefix()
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
