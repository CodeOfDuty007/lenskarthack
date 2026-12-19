#if os(macOS)
import Foundation
import Testing

private final class TestBundle {}

private func scorer() throws -> URL {
    var dir = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
    for _ in 0..<5 {
        let candidate = dir.appendingPathComponent("meeting-score")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        dir.deleteLastPathComponent()
    }
    throw CocoaError(.fileNoSuchFile)
}

@Test(arguments: ["fixture", "missing", "deadline", "wrongMeeting", "lastMinute"])
func scoreProcess(_ variant: String) throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let samples = root.appendingPathComponent("DeviceKit/Samples")
    let output = root.appendingPathComponent(".build/score-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: output) }

    func read(_ path: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    }
    var trace = try read(samples.appendingPathComponent("trace.json"))
    var marks = try #require(trace["marks"] as? [String: Int])
    if variant == "missing" { marks["summaryAndDecisions"] = nil }
    if variant == "deadline" { marks["actionsAndOpenItems"] = 360100 }
    if variant == "wrongMeeting" { trace["meetingUUID"] = UUID().uuidString }
    trace["marks"] = marks
    let traceURL = output.appendingPathComponent("trace.json")
    try JSONSerialization.data(withJSONObject: trace).write(to: traceURL)
    var reference = try read(samples.appendingPathComponent("reference.json"))
    if variant == "lastMinute" {
        var phrases = try #require(reference["captions"] as? [[String: Int]])
        phrases[8] = ["phraseEndMS": 239000, "firstCorrectMS": 240000]
        reference["captions"] = phrases
    }
    let referenceURL = output.appendingPathComponent("reference.json")
    try JSONSerialization.data(withJSONObject: reference).write(to: referenceURL)
    let process = Process()
    process.executableURL = try scorer()
    process.arguments = [samples.appendingPathComponent("original.json").path, traceURL.path,
                         referenceURL.path, output.path]
    try process.run()
    process.waitUntilExit()
    let jsonURL = output.appendingPathComponent("report.json")
    if variant == "wrongMeeting" {
        #expect(process.terminationStatus != 0)
        #expect(!FileManager.default.fileExists(atPath: jsonURL.path))
        return
    }
    try #require(process.terminationStatus == 0)
    let report = try read(jsonURL)
    #expect(report["referenceWords"] as? Int == 129)
    #expect(report["substitutions"] as? Int == 1)
    #expect(report["deletions"] as? Int == 6)
    #expect(report["insertions"] as? Int == 1)
    #expect(report["weakestSpeaker"] as? String == "B")
    #expect(report["missing"] as? Int == 1)
    #expect(report["unresolved"] as? Int == 1)
    #expect(report["withinThreeSeconds"] as? Int == 9)
    let checks = try #require(report["checks"] as? [[String: String]])
    try #require(checks.count == 10)
    #expect(checks[2]["status"] == (variant == "lastMinute" ? "FAIL" : "PASS"))
    #expect(checks[3]["status"] == "UNVERIFIED")
    #expect(checks[4]["status"] == "FAIL")
    #expect(checks[5]["status"] == "FAIL")
    #expect(checks[8]["status"] == (variant == "missing" ? "UNVERIFIED" : variant == "deadline" ? "FAIL" : "PASS"))
    let md = try String(contentsOf: output.appendingPathComponent("report.md"), encoding: .utf8)
    #expect(md.contains("19/21"))
    #expect(!md.contains("library fair"))
    #expect(!String(decoding: try Data(contentsOf: jsonURL), as: UTF8.self).contains("library fair"))
}

@Test func prepareTwoRunReturn() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let kit = root.appendingPathComponent("DeviceKit")
    let output = root.appendingPathComponent(".build/return-" + UUID().uuidString)
    let one = output.appendingPathComponent("run1")
    let two = output.appendingPathComponent("run2")
    defer { try? FileManager.default.removeItem(at: output) }
    func execute(_ args: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = try scorer()
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    for dir in [one, two] {
        let uuid = UUID().uuidString
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var paths: [String] = []
        for file in ["original.json", "trace.json", "reference.json"] {
            let json = try String(contentsOf: kit.appendingPathComponent("Samples/" + file), encoding: .utf8)
            let url = dir.appendingPathComponent(file)
            try json.replacingOccurrences(of: "901A360E-8C65-4A7B-A5F4-8712DCA1DDF9", with: uuid)
                .write(to: url, atomically: true, encoding: .utf8)
            paths.append(url.path)
        }
        let code = try execute(paths + [dir.appendingPathComponent("score").path])
        try #require(code == 0)
    }
    let url = output.appendingPathComponent("return.json")
    let command = ["--prepare", kit.appendingPathComponent("return-template.json").path, one.path]
    let reused = try execute(command + [one.path, url.path])
    #expect(reused != 0)
    let ok = try execute(command + [two.path, url.path])
    try #require(ok == 0)
    let data = try Data(contentsOf: url)
    let packet = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let checks = try #require(packet["checks"] as? [String: [String: Any]])
    #expect(checks["03"]?["run1"] as? String == "PASS")
    #expect(checks["03"]?["status"] as? String == "UNVERIFIED")
    #expect(checks["06"]?["status"] as? String == "FAIL")
    let runs = try #require(packet["runs"] as? [String: [String: Any]])
    let metrics = try #require(runs["run2"]?["measurements"] as? [String: Any])
    #expect(metrics["weakestSpeaker"] as? String == "B")
    #expect(!String(decoding: data, as: UTF8.self).contains("library fair"))
}
#endif
