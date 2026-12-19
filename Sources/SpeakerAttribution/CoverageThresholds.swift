/// Duration calibration for the optional Sherpa embedding probe only.
/// SimpleAttributor assigns words independently of embedding eligibility.
public struct CoverageThresholds: Sendable, Equatable {
    public let voiceCheckMinimumMS: Int?

    public init(voiceCheckMinimumMS: Int? = nil) {
        self.voiceCheckMinimumMS = voiceCheckMinimumMS
    }

    public var effectiveVoiceMinimumMS: Int { voiceCheckMinimumMS ?? 400 }

    public func withMeasuredVoiceMinimum(ms: Int) -> Self? {
        guard ms > 0 else { return nil }
        return Self(voiceCheckMinimumMS: ms)
    }
}
