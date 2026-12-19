/// Decoder input, in source order. Segment bounds may be shared by multiple
/// tokens. Never distribute a segment's duration across its words.
struct TimedToken: Equatable, Sendable {
    enum Quality: Sendable { case word, segment, unknown }
    let text: String
    let startMS: Int?
    let endMS: Int?
    let quality: Quality

    init(_ text: String, startMS: Int? = nil, endMS: Int? = nil, quality: Quality = .unknown) {
        self.text = text
        self.startMS = startMS
        self.endMS = endMS
        self.quality = quality
    }

    var interval: Range<Int>? {
        guard quality != .unknown, let startMS, let endMS,
              startMS >= 0, startMS < endMS else { return nil }
        return startMS..<endMS
    }
}

/// One instance per capture. The session routes results by meeting ID and
/// assigns sequence numbers when scheduling recognition, before decoding.
struct CaptionAssembler {
    private(set) var sequence: Int?
    private(set) var stable: [TimedToken] = []
    private(set) var draft: [TimedToken] = []
    private(set) var isFinal = false
    private var stopped = false
    private var previousWindow: Range<Int>?

    /// Replace the whole display with these words on each accepted update.
    var words: [TimedToken] { stable + draft }

    /// A rolling window is a complete reading of [start, end) on the original
    /// clock. The left edge advances the stable prefix. A shorter retry can
    /// revise the middle without discarding a previously observed tail.
    @discardableResult
    mutating func accept(sequence next: Int, window: Range<Int>, tokens: [TimedToken]) -> Bool {
        guard !stopped, window.lowerBound >= 0, !window.isEmpty,
              sequence.map({ next > $0 }) ?? true,
              previousWindow.map({ window.lowerBound >= $0.lowerBound }) ?? true
        else { return false }

        let incoming = tokens.filter { $0.interval?.overlaps(window) ?? true }
        if let previousWindow {
            let left = window.lowerBound
            // Freeze only a contiguous prefix. A word straddling the seam
            // survives if the new decoder started after that word ended.
            var prefixEnd = 0
            for (index, token) in draft.enumerated() {
                guard let span = token.interval else {
                    if previousWindow.upperBound <= left { prefixEnd = index + 1 }
                    continue
                }
                guard span.upperBound <= left ||
                    (span.lowerBound < left && span.upperBound <= (incoming.first?.interval?.lowerBound ?? left))
                else { break }
                // Keep untimed fragments preceding this anchor in source order.
                prefixEnd = index + 1
            }
            stable.append(contentsOf: draft.prefix(prefixEnd))
            let remainder = draft.dropFirst(prefixEnd)
            let tail = remainder.drop { ($0.interval?.lowerBound ?? previousWindow.lowerBound) < window.upperBound }

            // Without clocks, only an exact suffix/prefix match in overlapping
            // windows supports collapsing words. Keep ambiguous earlier text.
            if previousWindow.lowerBound < left, previousWindow.overlaps(window),
               remainder.allSatisfy({ $0.interval == nil }), incoming.allSatisfy({ $0.interval == nil }) {
                let count = stride(from: min(remainder.count, incoming.count), through: 0, by: -1)
                    .first { remainder.suffix($0).elementsEqual(incoming.prefix($0)) } ?? 0
                stable.append(contentsOf: remainder.dropLast(count))
            }
            draft = incoming + Array(tail)
        } else {
            draft = incoming
        }
        previousWindow = window
        sequence = next
        return true
    }

    /// Freeze previews while the session drains accepted audio.
    mutating func stop() { stopped = true }

    /// Supply one complete final decode, including any partial last buffer.
    @discardableResult
    mutating func finalize(_ tokens: [TimedToken]) -> Bool {
        guard !isFinal else { return false }
        stop()
        stable = tokens
        draft = []
        isFinal = true
        return true
    }
}
