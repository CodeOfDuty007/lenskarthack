import Foundation
import MeetingContract
import SpeechPipeline

extension Score {
    var markdown: String {
        func percent(_ value: Double?) -> String {
            value.map { String(format: "%.2f%%", $0 * 100) } ?? "unmeasured"
        }
        func row(_ name: String, _ r: Rate) -> String {
            "| \(name) | \(r.correct)/\(r.total) | \(percent(r.rate)) |"
        }
        let rates = perSpeaker.keys.sorted().map { row($0, perSpeaker[$0]!) } + [row("All", overall)]
        let delays = captionDelayMS.map { $0.map(String.init) ?? "missed" }.joined(separator: ", ")
        let results = checks.map { "| \($0.id) | \($0.status.rawValue) | \($0.observer) | |" }
        let waits = stopToVisibleMS.keys.sorted().map { "- \($0) in \(stopToVisibleMS[$0]!) ms" }
        return """
        # Single-run measurements

        Capture lasted \(durationMS) ms with \(gaps) gaps. Release requires two qualifying runs and separate controls.

        Sample WER was \(percent(wordErrorRate)) over \(referenceWords) reference words using \(equivalenceMap).
        Substitutions \(substitutions), deletions \(deletions), insertions \(insertions).

        | Voice | Correct / total | Rate |
        |---|---:|---:|
        \(rates.joined(separator: "\n"))

        Weakest voice \(weakestSpeaker). Expected \(expectedSpeakers) voices and detected \(detectedSpeakers).
        Missing turns \(missing), unresolved \(unresolved), wrong label \(wrongLabel), overlap fragments \(overlapFragments).
        Consequential spans \(consequentialSpans), critical turns with speaker errors \(criticalTurnsWithSpeakerErrors).

        \(withinThreeSeconds)/\(captionDelayMS.count) phrases within 3 seconds, including the last-minute requirement in check 03.
        Recorded delays in ms were \(delays). Missed \(missedCaptions).

        ## Visible results after Stop

        \(waits.joined(separator: "\n"))
        - Total in ms \(totalVisibleMS.map(String.init) ?? "unverified")

        | ID | Computed | Observer task | Evidence |
        |---|---|---|---|
        \(results.joined(separator: "\n"))

        """
    }
}

func run(_ args: [String]) throws {
    let decoder = JSONDecoder()
    func read<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
        try decoder.decode(type, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
    let report = try Score(read(OriginalTranscript.self, args[1]), read(RunTrace.Report.self, args[2]),
                           read(Reference.self, args[3]))
    let dir = URL(fileURLWithPath: args[4], isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(report).write(to: dir.appendingPathComponent("report.json"), options: .withoutOverwriting)
    try Data(report.markdown.utf8).write(to: dir.appendingPathComponent("report.md"), options: .withoutOverwriting)
}

let args = CommandLine.arguments
let preparing = args.dropFirst().first == "--prepare"
guard args.count == (preparing ? 6 : 5) else {
    print("Usage: meeting-score ORIGINAL.json TRACE.json REFERENCE.json NEW_OUTPUT_DIRECTORY")
    print("       meeting-score --prepare DeviceKit/return-template.json RUN1_DIR RUN2_DIR RETURN.json")
    exit(2)
}
do {
    if preparing { try prepareReturn(args) }
    else { try run(args) }
}
catch let problem as Invalid {
    print("Invalid input category: \(problem)")
    exit(1)
} catch {
    print("Check input formats and use a fresh writable output location.")
    exit(1)
}
