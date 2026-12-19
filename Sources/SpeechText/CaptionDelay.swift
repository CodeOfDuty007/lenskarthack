/// Anonymous measurements for one preselected phrase. Times are milliseconds
/// on the same monotonic clock, measured at visible presentation.
public struct CaptionDelay: Equatable, Sendable {
    public let phraseEndMS: Int
    public private(set) var firstCorrectMS: Int?
    public private(set) var regressionsMS: [Int] = []
    private var lastObservationMS: Int?
    private var wasCorrect = false

    public init(phraseEndMS: Int, firstCorrectMS: Int? = nil) {
        self.phraseEndMS = phraseEndMS
        if let firstCorrectMS {
            observe(atMS: firstCorrectMS, correct: true)
        }
    }

    /// Feed presentation changes in display order. A continuous incorrect
    /// run following a correct appearance is one regression.
    public mutating func observe(atMS: Int, correct: Bool) {
        guard atMS >= 0, atMS >= (lastObservationMS ?? 0) else { return }
        // Early correctness counts only while it persists through phrase end.
        if !correct && atMS <= phraseEndMS { firstCorrectMS = nil }
        if correct && firstCorrectMS == nil { firstCorrectMS = atMS }
        if !correct && wasCorrect { regressionsMS.append(atMS) }
        lastObservationMS = atMS
        wasCorrect = correct
    }

    public var missed: Bool { firstCorrectMS == nil }

    /// Already correct when the phrase ends counts as zero. A missing or
    /// invalid measurement has no numeric delay and cannot pass.
    public var delayMS: Int? {
        guard phraseEndMS >= 0, let firstCorrectMS else { return nil }
        return max(0, firstCorrectMS - phraseEndMS)
    }

    public var withinThreeSeconds: Bool { delayMS.map { $0 <= 3_000 } ?? false }

    /// Ten observations per meeting. The caller selects two per minute.
    public static func meetsNineOfTen(_ phrases: [Self]) -> Bool {
        phrases.count == 10 && phrases.filter(\.withinThreeSeconds).count >= 9
    }

    /// A correct display after Stop is a miss for live caption scoring.
    public func liveDelayMS(captureEndMS: Int) -> Int? {
        guard phraseEndMS <= captureEndMS, let firstCorrectMS, firstCorrectMS <= captureEndMS else { return nil }
        return delayMS
    }

    /// Check 03 additionally requires a passing phrase in the last minute.
    /// Phrase ends may equal the capture end (exclusive audio boundary).
    public static func passesMeeting(_ phrases: [Self], captureEndMS: Int) -> Bool {
        guard captureEndMS > 0, phrases.count == 10,
              phrases.allSatisfy({ (0...captureEndMS).contains($0.phraseEndMS) }) else { return false }
        let passing = phrases.filter { phrase in
            phrase.liveDelayMS(captureEndMS: captureEndMS).map { $0 <= 3_000 } ?? false
        }
        return passing.count >= 9 && passing.contains { $0.phraseEndMS >= captureEndMS - 60_000 }
    }
}
