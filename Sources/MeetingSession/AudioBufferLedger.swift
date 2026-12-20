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
    private var deferredGaps: [Range<Int>] = []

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
        let fits = continuousPCM && sampleRate <= 16_000 && next <= sampleRate * 7_200
        let eligible = fits && skipped <= sampleRate * 60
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
        } else if fits && !continuous.isEmpty {
            // Keep valid frames in the existing allocation after a long
            // interruption. Delay silence on the exact sample clock until
            // Stop, so a large gap cannot stall capture or fill unused pages.
            if buffer.startSample > endSample {
                deferredGaps.append(endSample..<buffer.startSample)
            }
            continuous.append(contentsOf: buffer.samples)
        } else {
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

    // The compact prefix holds every real sample in order. Expand each
    // run backwards before clearing its preceding gap. This preserves
    // overlapping source and destination ranges without a second array.
    private mutating func restoreGaps(in samples: inout [Float]) {
        guard !deferredGaps.isEmpty else { return }
        var source = samples.count
        let missing = deferredGaps.reduce(0) { $0 + $1.count }
        samples.append(contentsOf: repeatElement(0, count: missing))
        samples.withUnsafeMutableBufferPointer { storage in
            var end = storage.count
            for gap in deferredGaps.reversed() {
                for i in (gap.upperBound..<end).reversed() {
                    source -= 1
                    storage[i] = storage[source]
                }
                for i in gap { storage[i] = 0 }
                end = gap.lowerBound
            }
        }
        deferredGaps = []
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
        defer {
            pending = []
            deferredGaps = []
        }
        guard skipped / sampleRate <= 7_200, Int32(exactly:endSample) != nil else { return nil }
        var timeline: [Float] = []
        timeline.reserveCapacity(endSample)
        for i in pending.indices {
            Self.append(pending[i], to: &timeline)
            pending[i] = CaptureBuffer(startSample:0, samples:[])
            if i == 0 { restoreGaps(in: &timeline) }
        }
        return [CaptureBuffer(startSample:0, samples:timeline)]
    }

    public mutating func closeAndDrain() -> [CaptureBuffer] {
        sealPrefix()
        if !deferredGaps.isEmpty {
            // Release the sealed prefix before writing to its reserved tail.
            // Other ledger copies remain isolated by normal copy-on-write.
            var samples = pending[0].samples
            pending[0] = CaptureBuffer(startSample: 0, samples: [])
            restoreGaps(in: &samples)
            pending[0] = CaptureBuffer(startSample: 0, samples: samples)
        }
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
