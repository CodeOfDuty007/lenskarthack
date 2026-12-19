import Foundation

/// Shared by iPhone sync and the Mac's paired-device reader. Only the final
/// transcript, cited excerpts and confirmed tasks leave the owner's device.
enum MeetingProjection {
    enum Failure: String, Error {
        case arguments = "Usage: library-snapshot <BuddyMeetings directory> <output.json>"
        case source = "Library missing or contains invalid or unreadable meeting files. Snapshot unchanged."
        case output = "Choose a writable JSON file outside the library and task directories."
        case limit = "The full library exceeds a connector field, count or 64 MiB limit. Snapshot unchanged."
        case action = "An action or its saved version could not be verified. Snapshot unchanged."
    }
    struct Report: Encodable {
        var meetings = 0, partial = 0, transcriptLines = 0, unknownSpeakers = 0
        var uncertainWords = 0, reviewLines = 0, validatedOverviews = 0, excerptSummaries = 0
        var pendingReviews = 0, withoutVerifiedOverview = 0
        var actions = 0, withheldCandidates = 0, bytes = 0, taskLedgerPresent = false
        var actionsWithoutLedger = 0
    }
    static func checked(_ text: String, _ max: Int, nonempty: Bool = false) throws -> String {
        guard text.unicodeScalars.count <= max, !nonempty ||
                !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw Failure.limit }
        return text
    }

    /// Extract original wording from the *current* reviewed transcript, never
    /// a private draft, obsolete source text, or inferred obligation.
    private static func extracts(_ record: ReviewRecord) -> [String] {
        record.overviewPassages.map { passage in
            let labels = passage.ids.map { "line-\($0)" }.joined(separator:", ")
            let flag = record.clearEvidence(passage.ids) ? "" : " [needs review]"
            return "[\(labels)]\(flag) “\(passage.text)”"
        }
    }

    @MainActor static func meeting(_ record: ReviewRecord, ledger: BetaTaskState,
                                  report: inout Report) throws -> BetaExchange.Meeting {
        try meeting(record, report:&report, state:ledger.connectorState)
    }
    static func meeting(_ record: ReviewRecord, report: inout Report,
                        state lookup:(MeetingSearchHit) -> BetaExchange.State) throws -> BetaExchange.Meeting {
        let partial = record.isPartial || !record.gaps.isEmpty
        let view = record.view, rows = view.lines
        let title = (partial ? "[Partial] " : "") + record.item.title
        guard rows.count <= 10_000 else { throw Failure.limit }
        report.meetings += 1
        if partial { report.partial += 1 }
        let names = Dictionary(uniqueKeysWithValues:record.speakerIDs.enumerated().map {
            ($0.element,view.names[$0.element] ?? "Speaker \($0.offset+1)")
        })
        let lines = try rows.enumerated().map { i,row -> BetaExchange.Line in
            var flags = [String]()
            if partial && i == 0 { flags.append("Partial recording") }
            let speaker = row.voiceUnclear || row.overlap ? nil : names[row.person]
            if speaker == nil { flags.append("Speaker unknown"); report.unknownSpeakers += 1 }
            if row.overlap { flags.append("Overlapping voices") }
            if row.uncertainWords { flags.append("Wording uncertain"); report.uncertainWords += 1 }
            if row.reviewReason?.isEmpty == false && !row.uncertainWords && speaker != nil {
                flags.append("Needs review")
            }
            if speaker == nil || row.overlap || row.uncertainWords || row.reviewReason?.isEmpty == false {
                report.reviewLines += 1
            }
            if row.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { flags.append("No words") }
            let text = (flags.isEmpty ? "" : "["+flags.joined(separator:", ")+"] ") + row.text
            report.transcriptLines += 1
            return BetaExchange.Line(id:"line-\(i+1)",speaker:try speaker.map { try checked($0,256) },
                                     text:try checked(text,32_768,nonempty:true))
        }
        var summary = [String]()
        if partial { summary.append("Partial recording. Some speech may be missing.") }
        let pending = record.pendingReviews.count
        if pending > 0 {
            report.pendingReviews += pending
            summary.append("Pending speech review. Check the transcript lines marked as uncertain.")
        }
        if !partial, let plain = BetaExchange.safeSummary(record) {
            summary.append(plain)
            report.validatedOverviews += 1
        } else {
            report.withoutVerifiedOverview += 1
            let quotes = extracts(record)
            if !quotes.isEmpty {
                summary.append("Transcript excerpts only. Check the cited lines for context.")
                summary += quotes
                report.excerptSummaries += 1
            } else {
                summary.append("No verified overview. Check the transcript and its review flags.")
            }
        }
        var actions = [BetaExchange.Action](), ids = Set<String>()
        if !partial {
            for hit in MeetingSearchIndex(record).group?.actions ?? [] {
                guard let entry = hit.entry, BetaTaskFlow.taskTitle(entry,meeting:hit.meeting) != nil,
                      hit.source == record.sourceRevision, !hit.turnIDs.isEmpty,
                      let owner = hit.ownerName, !owner.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                      entry.evidence.allSatisfy({ !rows[$0-1].overlap }) else {
                    report.withheldCandidates += 1
                    continue
                }
                let id = BetaExchange.actionID(hit), state = lookup(hit)
                guard ids.insert(id).inserted, BetaExchange.statuses[state.status] != nil,
                      (1...BetaExchange.maxVersion).contains(state.version) else { throw Failure.action }
                actions.append(BetaExchange.Action(id:id, title:try checked(hit.title,512,nonempty:true),
                    owner:try checked(owner,256), due:try entry.due.map { try checked($0,256) },
                    status:state.status,version:state.version))
                report.actions += 1
                if !report.taskLedgerPresent { report.actionsWithoutLedger += 1 }
            }
        }
        guard actions.count <= 1_000 else { throw Failure.limit }
        return BetaExchange.Meeting(id:record.id.uuidString,date:record.date.ISO8601Format(),
            title:try checked(title,512,nonempty:true),summary:try checked(summary.joined(separator:"\n"),65_536),
            transcript:lines,actions:actions)
    }

}
