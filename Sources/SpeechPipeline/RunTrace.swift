import Foundation
import MeetingContract
import SpeechText
import SpeakerAttribution

/// One recorder per run. The lock protects only aggregate measurements.
/// All timestamps are milliseconds since recorder construction.
public final class RunTrace: @unchecked Sendable {
    public enum Presentation: String, Sendable, CaseIterable {
        case firstVisibleDraft, stopTap, finalText, labelledTranscript, summaryAndDecisions, actionsAndOpenItems
    }

    public struct Model: Codable, Sendable {
        public fileprivate(set) var file: String?
        public fileprivate(set) var sha256: String?
        public fileprivate(set) var startMS: Int?
        public fileprivate(set) var endMS: Int?
        public fileprivate(set) var loaded: Bool?
    }

    public struct Emission: Codable, Sendable {
        public let sequence: Int
        public let emittedMS: Int
    }

    public struct Counts: Codable, Equatable, Sendable {
        public let words, turns, unresolved, overlap, gaps, speakers: Int
        public init(_ transcript: OriginalTranscript) {
            words = transcript.words.count
            turns = transcript.turns.count
            unresolved = transcript.turns.filter { $0.status == .unresolved }.count
            overlap = transcript.turns.filter(\.overlap).count
            gaps = transcript.gaps.count
            speakers = transcript.speakerIDs.count
        }
    }

    public struct Report: Decodable, Sendable {
        public let build: Int
        public let revision: String
        public fileprivate(set) var meetingUUID: UUID?
        public fileprivate(set) var models: [String: Model] = [:]
        public fileprivate(set) var windowMS: Int?
        public fileprivate(set) var stepMS: Int?
        public fileprivate(set) var countMode: SpeakerCountMode?
        public fileprivate(set) var minCoverage: Double?
        public fileprivate(set) var minLead: Double?
        public fileprivate(set) var voiceCheckMinimumMS: Int?
        public fileprivate(set) var competingVoiceCutoffMS: Int?
        public fileprivate(set) var audiblePeak: Float = 0.01
        public fileprivate(set) var marks: [String: Int] = [:]
        public fileprivate(set) var snapshots: [Emission] = []
        public fileprivate(set) var stages: [StageTiming] = []
        public fileprivate(set) var counts: Counts?
        public fileprivate(set) var disputes: [String: Int]?
        public fileprivate(set) var outcome: String?
        public fileprivate(set) var failure: SpeechFailure?
    }

    private let lock = NSLock()
    private var report: Report
    private let clock: @Sendable () -> Int
    private let origin: Int

    public init(build: Int, revision: String,
                nowMS: @escaping @Sendable () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1_000) }) {
        clock = nowMS
        origin = nowMS()
        let valid = (7...64).contains(revision.count) && revision.allSatisfy(\.isHexDigit)
        report = Report(build: build, revision: valid ? revision : "unknown")
    }

    func now() -> Int { max(0, clock() - origin) }
    public func snapshot() -> Report { lock.withLock { report } }

    /// Call on actual presentation and at the tap itself. A repeated tap or
    /// redraw cannot move the first observation.
    public func mark(_ event: Presentation) { stamp(event.rawValue) }

    func stamp(_ key: String) {
        let time = now()
        lock.withLock {
            if report.marks[key] == nil { report.marks[key] = time }
        }
    }

    /// Bracket actual local loader calls. Supply a verified digest if available.
    public func beginModel(_ asset: SpeechAsset, url: URL, sha256: String? = nil) {
        let time = now()
        let digest = sha256.flatMap { $0.count == 64 && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
        lock.withLock {
            report.models[asset.rawValue] = Model(file: Self.filename(url), sha256: digest, startMS: time)
        }
    }

    public func endModel(_ asset: SpeechAsset, loaded: Bool) {
        let time = now()
        lock.withLock {
            report.models[asset.rawValue]?.endMS = time
            report.models[asset.rawValue]?.loaded = loaded
        }
    }

    private static func filename(_ url: URL) -> String? {
        let name = url.lastPathComponent
        guard url.isFileURL, name.count <= 160, name.allSatisfy({
            $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
        }) else { return nil }
        return name
    }

    func configure(assets: any ModelAssetCatalog, windowMS: Int, stepMS: Int, mode: SpeakerCountMode,
                   thresholds: CoverageThresholds?) {
        let roles: [SpeechAsset] = [.liveRecognition, .finalRecognition, .segmentation, .embedding]
        let files = roles.map { ($0.rawValue, assets.url(for: $0).flatMap(Self.filename)) }
        lock.withLock {
            report.windowMS = windowMS
            report.stepMS = stepMS
            report.countMode = mode
            report.minCoverage = thresholds?.minCoverage
            report.minLead = thresholds?.minLead
            report.voiceCheckMinimumMS = thresholds?.voiceCheckMinimumMS
            // C3's shortSpeakerSwitch fallback when no model minimum is supplied.
            report.competingVoiceCutoffMS = thresholds.map { $0.voiceCheckMinimumMS ?? 400 }
            for (key, file) in files where report.models[key] == nil {
                report.models[key] = Model(file: file)
            }
        }
    }

    func started(_ id: MeetingID, at time: Int) {
        lock.withLock {
            report.meetingUUID = UUID(uuidString: id.rawValue)
            report.marks["micStart"] = time
        }
    }

    func input(_ samples: [Float], at startSample: Int) {
        lock.withLock {
            guard report.marks["firstAudible"] == nil, let start = report.marks["micStart"],
                  let offset = samples.firstIndex(where: { abs($0) >= report.audiblePeak }) else { return }
            report.marks["firstAudible"] = start + (startSample + offset) / 16
        }
    }

    func emitted(_ sequence: Int) {
        let time = now()
        lock.withLock { report.snapshots.append(Emission(sequence: sequence, emittedMS: time)) }
    }

    func stage(_ name: String, start: Int, end: Int) {
        lock.withLock {
            guard report.outcome == nil else { return }
            report.stages.append(StageTiming(stage: name, startMS: start, endMS: end))
        }
    }

    func reviewed(_ disputes: [RecognitionDispute], unconfirmedSpeech: Bool) {
        var counts = ["negation": 0, "weekday": 0, "time": 0, "number": 0, "objectWord": 0]
        counts["unconfirmedSpeech"] = unconfirmedSpeech ? 1 : 0
        for dispute in disputes {
            for category in dispute.categories {
                counts[String(describing: category), default: 0] += 1
            }
        }
        lock.withLock { if report.outcome == nil { report.disputes = counts } }
    }

    func delivered(_ outcome: TerminalOutcome) {
        lock.withLock {
            let transcript: OriginalTranscript?
            switch outcome {
            case .complete(let t): report.outcome = t.status.rawValue; transcript = t
            case .partial(let t, _): report.outcome = "partial"; transcript = t
            case .failed(let reason, let t): report.outcome = "failed"; report.failure = reason; transcript = t
            case .cancelled: report.outcome = "cancelled"; transcript = nil
            }
            report.counts = transcript.map(Counts.init)
            report.marks["terminal"] = now()
            if transcript != nil { report.marks["delivery"] = report.marks["terminal"] }
        }
    }
}

#if DEBUG || DEVICE_KIT
extension RunTrace.Report: Encodable {}

public extension RunTrace {
    /// Only app-private, local destinations in debug or dedicated test builds.
    func export(to url: URL) throws {
        guard url.isFileURL, url.host?.isEmpty != false else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot()).write(to: url, options: .atomic)
    }
}
#endif
