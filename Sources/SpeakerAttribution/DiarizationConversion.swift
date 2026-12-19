import MeetingContract

/// Conversion on the original capture clock. Counts describe discarded and
/// retained-but-clipped segments respectively, and never include raw labels.
public struct DiarizationConversion: Sendable, Equatable {
    public let segments: [DiarizationSegment]
    public let invalidCount: Int
    public let clampedCount: Int

    public init(rawSegments: [(startSeconds: Double, endSeconds: Double, speakerIndex: Int)],
                captureDurationMS: Int) {
        let duration = max(0, captureDurationMS)
        // Use the same rounding at both ends so adjacent intervals stay
        // adjacent. Saturate before narrowing even for huge finite inputs.
        func milliseconds(_ seconds: Double) -> Int {
            if seconds <= 0 { return 0 }
            let rounded = (seconds * 1_000).rounded()
            if rounded >= Double(duration) { return duration }
            return Int(rounded)
        }

        var valid: [DiarizationSegment] = []
        var clipped = 0
        for raw in rawSegments {
            guard raw.speakerIndex >= 0, raw.startSeconds.isFinite, raw.endSeconds.isFinite,
                  raw.startSeconds < raw.endSeconds else { continue }
            let start = milliseconds(raw.startSeconds)
            let end = milliseconds(raw.endSeconds)
            guard start < end else { continue }
            if raw.startSeconds < 0 || raw.endSeconds > Double(duration) / 1_000 { clipped += 1 }
            valid.append(DiarizationSegment(localSpeaker: String(raw.speakerIndex),
                                            startMS: start, endMS: end))
        }
        // Swift's stable sort preserves emission order for equal starts.
        segments = valid.sorted { $0.startMS < $1.startMS }
        invalidCount = rawSegments.count - valid.count
        clampedCount = clipped
    }
}

extension CoverageThresholds {
    /// Map an entire solo span to 16 kHz sample indices. Supply the complete
    /// activity pass and original PCM length. Never pad, bridge a gap, trim
    /// away competing voices or guess which speaker a mixed sample belongs to.
    public func cleanVoiceSamples(spanMS: Range<Int>, localSpeaker: String,
                                  segments: [DiarizationSegment], sampleCount: Int) -> Range<Int>? {
        guard effectiveVoiceMinimumMS > 0, !localSpeaker.isEmpty,
              spanMS.lowerBound >= 0, spanMS.upperBound <= sampleCount / 16,
              spanMS.count >= effectiveVoiceMinimumMS else { return nil }
        // Only target versus all other activity matters for a solo sample.
        let timeline = SpeakerTimeline(segments.map {
            SpeakerInterval($0.localSpeaker == localSpeaker ? 0 : 1, $0.startMS, $0.endMS)
        })
        guard !timeline.hasInvalidActivity,
              timeline.clean[0]?.coveredMS(in: spanMS) == spanMS.count else { return nil }
        return (spanMS.lowerBound * 16)..<(spanMS.upperBound * 16)
    }
}
