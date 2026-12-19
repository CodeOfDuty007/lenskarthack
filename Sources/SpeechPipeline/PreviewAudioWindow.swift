/// Bounded, mono Float32 history for the *next* preview. Each input frame is
/// written once. A slow decoder owns its own snapshot, never the live ring.
struct PreviewAudioWindow {
    private let capacity: Int
    private var storage: [Float] = []
    private var oldest = 0
    var count: Int { storage.count }

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    mutating func reset() {
        oldest = 0
        storage = []
    }

    mutating func append(_ input: [Float]) {
        guard !input.isEmpty else { return }
        if input.count >= capacity {
            storage = Array(input.suffix(capacity))
            oldest = 0
            return
        }
        let fill = min(capacity - storage.count, input.count)
        if fill > 0 { storage.append(contentsOf: input.prefix(fill)) }
        let overwrite = input.count - fill
        guard overwrite > 0 else { return }
        let first = min(capacity - oldest, overwrite)
        storage.replaceSubrange(oldest..<(oldest + first), with: input[fill..<(fill + first)])
        let rest = overwrite - first
        if rest > 0 { storage.replaceSubrange(0..<rest, with: input.suffix(rest)) }
        oldest = (oldest + overwrite) % capacity
    }

    func snapshot() -> [Float] {
        var ordered: [Float] = []
        ordered.reserveCapacity(count)
        ordered.append(contentsOf: storage[oldest...])
        if oldest > 0 { ordered.append(contentsOf: storage[..<oldest]) }
        return ordered
    }
}
