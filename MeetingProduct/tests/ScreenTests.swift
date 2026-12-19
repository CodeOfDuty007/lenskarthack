#if SCREEN_TESTS
import Foundation

/// Exercise the same presentation rules as the SwiftUI screen with fictional
/// turns. These tests do not launch the app, record sound or run a language model.
@main enum ScreenTests {
    static func main() {
        typealias UI = MeetingPresentation
        let ids = ["channel-22", "channel-04", "channel-57", "joiner-41"]
        let voices: [String?] = [ids[0], ids[1], ids[2], ids[3], ids[0], ids[1], nil]
        let turns = voices.enumerated().map { i, speaker in
            ReviewLine(id: "turn-\(30 + i)", start: i == 4 ? nil : Double(i),
                       end: Double(i+1), text: "Fictional turn \(i+1)", person: speaker)
        }
        var checks = 0
        func check(_ passed: Bool, _ message: String) {
            precondition(passed, message)
            checks += 1
        }
        func group(_ item: SummaryEntry, _ rows: [ReviewLine] = turns, partial: Bool = false) -> UI.Group {
            UI.group(item, in: rows, speakerIDs: ids, partial: partial)
        }

        check(ids.map { UI.badge($0, among: ids) } == ["1", "2", "3", "4"], "Joiner stays distinct")
        check(UI.badge("?", among: ids) == "?", "Unresolved is not a new participant")
        check(UI.badge("absent", among: ids) == "?", "No leaking unrecognised identity")
        check(UI.badge("D", among: ["A","B","C","D"]) == "D", "Legacy letter")

        var item = SummaryEntry(category: "task", text: "Print the poster", owner: ids[1],
                                due: "next Tuesday", evidence: [2, 5, 6], review: false)
        let overview = MeetingSummary(overview: "A poster is planned. [2] [5] [6]", items: [item])
        let linked = UI.citedTurnIDs(item.evidence, in: turns)
        check(linked == ["turn-31", "turn-34", "turn-35"], "All and only the supporting turns")
        check(UI.citedTurnIDs(overview.citedRows ?? [], in: turns) == linked, "Overview citations")
        check(UI.rowIndices(linked, in: turns) == [1, 4, 5], "Nonadjacent support includes untimed turns")
        check(!turns[4].timingKnown, "Untimed source stays untimed")
        check(UI.citedTurnIDs([6, 2, 5, 2], in: turns) == linked, "One copy per turn in timeline order")
        check(UI.citedTurnIDs([0, 2], in: turns).isEmpty, "Reject zero reference")
        check(UI.citedTurnIDs([2, 8], in: turns).isEmpty, "Reject truncated evidence")
        check(group(item) == .actions && UI.date(item) == "next Tuesday", "Preserve a settled deadline")
        check(group(item, partial: true) == .review, "Partial result stays separate")
        var ambiguous = turns
        ambiguous[4].uncertainWords = true
        check(group(item, ambiguous) == .review, "Unclear wording in supporting turn")
        ambiguous = turns
        ambiguous[5].firstPass = ids[0]
        check(group(item, ambiguous) == .review, "Conflicting speaker labels")
        ambiguous = turns
        ambiguous[1].reviewReason = "Audio gap"
        check(group(item, ambiguous) == .review, "Specific review reason")
        ambiguous = turns
        ambiguous[2].uncertainWords = true
        check(group(item, ambiguous) == .actions, "Unrelated uncertainty does not hide a confirmed action")

        item.due = nil
        check(UI.date(item) == "No date", "Missing date")
        item.dateNeedsReview = true
        check(group(item) == .review && UI.date(item) == "Date needs review", "Contested date remains visible")
        item.dateNeedsReview = nil
        item.evidence = [4]
        item.owner = ids[3]
        check(group(item) == .actions, "Fourth speaker's action")
        item.owner = nil
        check(group(item) == .review, "Unknown action owner is not an open task")
        item.owner = "not-a-participant"
        check(group(item) == .review, "Unknown ID cannot become an assignment")
        item.owner = nil
        item.namedOwner = "Rae"
        check(group(item) == .actions, "Named person outside meeting")
        item.namedOwner = nil
        item.category = "open"
        check(group(item) == .open && UI.date(item) == "No date", "Clearly unassigned work")
        item.review = true
        check(group(item) == .review, "Tentative claim isolated")
        item.review = false
        item.category = "decision"
        check(group(item) == .decisions, "Confirmed decision")
        item.category = "dropped"
        check(group(item) == .dropped, "Rejected proposal is inactive")
        item.evidence = [7]
        check(group(item) == .review, "Unknown speaker")
        item.evidence = []
        check(group(item) == .review, "Missing references")
        print("PASS · \(checks) presentation checks")
    }
}
#endif
