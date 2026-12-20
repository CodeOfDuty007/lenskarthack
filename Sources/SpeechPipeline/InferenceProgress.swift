import Foundation

/// Source-position progress for each individual pass. No estimate of remaining
/// wall time or percentage for the meeting as a whole. Native callbacks are
/// synchronous and may fire hundreds of times during a long recording.
public final class InferenceProgress: @unchecked Sendable {
    public enum Stage: Int, Sendable {
        case transcribing, rechecking, separating, refining, matching
    }
    public struct Update: Sendable, Equatable {
        public let stage: Stage
        public let percent: Int
        public var order: Int { stage.rawValue * 101 + percent }
    }

    private let lock = NSLock()
    private var last = -1
    private let publish: @Sendable (Update) -> Void

    public init(_ publish: @escaping @Sendable (Update) -> Void) {
        self.publish = publish
    }

    /// Coalesce callbacks into at most 21 updates per stage. Overlapping Hindi
    /// retries can start earlier on the timeline and must never roll progress back.
    public func report(_ stage: Stage, percent: Int = 0) {
        guard (0...100).contains(percent) else { return }
        let value = Update(stage: stage, percent: percent / 5 * 5)
        let changed = lock.withLock {
            guard value.order > last else { return false }
            last = value.order
            return true
        }
        if changed { publish(value) }
    }

    public func transcribed(_ percent: Int, range: Range<Int>, sampleCount: Int) {
        guard (0...100).contains(percent), sampleCount > 0, !range.isEmpty,
              range.lowerBound >= 0, range.upperBound <= sampleCount else { return }
        let scaled = Double(range.lowerBound) * 100 + Double(range.count) * Double(percent)
        report(.transcribing, percent: Int(scaled / Double(sampleCount)))
    }

    public func separated(_ done: Int32, of total: Int32) {
        guard total > 0, done >= 0, done <= total else { return }
        report(.separating, percent: Int(done) * 100 / Int(total))
    }
}
