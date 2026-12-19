import Foundation
import SpeechPipeline

/// Populate the combined local worksheet without reading the original or
/// observer reference. Never promote a numeric pass to release sign-off.
func prepareReturn(_ args: [String]) throws {
    typealias Fields = [String: Any]
    func object(_ url: URL) throws -> Fields {
        guard let result = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Fields
        else { throw Invalid.evidence }
        return result
    }
    let templateURL = URL(fileURLWithPath: args[2])
    var packet = try object(templateURL)
    let schema = try object(templateURL.deletingLastPathComponent().appendingPathComponent("report.schema.json"))
    guard let definitions = schema["$defs"] as? Fields,
          let measurement = definitions["measurements"] as? Fields,
          let fields = measurement["required"] as? [String],
          var runs = packet["runs"] as? [String: Fields],
          var checks = packet["checks"] as? [String: Fields],
          var models = packet["models"] as? [String: Fields] else { throw Invalid.evidence }

    var first: RunTrace.Report?
    for index in 1...2 {
        let run = "run\(index)"
        let dir = URL(fileURLWithPath: args[index + 2], isDirectory: true)
        let trace = try JSONDecoder().decode(RunTrace.Report.self,
            from: Data(contentsOf: dir.appendingPathComponent("trace.json")))
        let score = try object(dir.appendingPathComponent("score/report.json"))
        guard let uuid = trace.meetingUUID, score["meetingUUID"] as? String == uuid.uuidString,
              let results = score["checks"] as? [[String: String]], results.count == 10,
              trace.revision != "unknown" else { throw Invalid.meeting }
        if let first {
            guard uuid != first.meetingUUID, trace.revision == first.revision, trace.build == first.build,
                  trace.stepMS == first.stepMS, trace.windowMS == first.windowMS,
                  trace.minCoverage == first.minCoverage, trace.minLead == first.minLead,
                  trace.voiceCheckMinimumMS == first.voiceCheckMinimumMS,
                  trace.countMode == first.countMode,
                  trace.models.mapValues(\.file) == first.models.mapValues(\.file),
                  trace.models.mapValues(\.sha256) == first.models.mapValues(\.sha256)
            else { throw Invalid.evidence }
        } else {
            first = trace
            packet["revision"] = trace.revision
            packet["build"] = trace.build
            for (role, model) in trace.models where models[role] != nil {
                if let file = model.file { models[role]?["file"] = file }
                if let hash = model.sha256 { models[role]?["sha256"] = hash }
            }
        }
        runs[run]?["measurements"] = Dictionary(uniqueKeysWithValues: fields.map { ($0, score[$0] ?? NSNull()) })
        runs[run]?["traceAttachment"] = run + "-trace.json"
        runs[run]?["scoreAttachment"] = run + "-score.json"
        for result in results {
            guard let id = result["id"], checks[id] != nil, let status = result["status"],
                  ["PASS", "FAIL", "UNVERIFIED"].contains(status) else { throw Invalid.evidence }
            checks[id]?[run] = status
            if status == "FAIL" { checks[id]?["status"] = status }
        }
    }
    packet["runs"] = runs
    packet["checks"] = checks
    packet["models"] = models
    try JSONSerialization.data(withJSONObject: packet, options: [.prettyPrinted, .sortedKeys])
        .write(to: URL(fileURLWithPath: args[5]), options: .withoutOverwriting)
}
