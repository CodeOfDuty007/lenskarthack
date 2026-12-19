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
        let aliases = [ids[1]: "Ari", "?": "Reserved"]
        check(UI.speaker(ids[1], among: ids, aliases: aliases) == "Ari", "A saved alias stays attached to its voice")
        check(UI.speaker(ids[3], among: ids, aliases: aliases) == "Speaker 4", "Joiner gets a stable numbered label")
        check(UI.speaker("A", among: ["A","B"], aliases: [:]) == "Speaker 1", "Legacy keys use the same UI numbering")
        check(UI.speaker("?", among: ids, aliases: aliases) == "Unidentified", "Unknown never inherits an alias")
        check(UI.speaker("foreign", among: ids, aliases: aliases) == "Unidentified", "Foreign identity stays unidentified")
        check(UI.clock(290.9) == "04:50" && UI.clock(3661) == "1:01:01", "Whole seconds and hour-long recordings")
        check(UI.clock(-2) == "Time unknown" && UI.clock(.nan) == "Time unknown", "Invalid timing")
        check((0..<4).allSatisfy { UI.meterHeight(0, index: $0) == 5 }, "No simulated activity during silence")
        check((0..<4).allSatisfy { UI.meterHeight(1, index: $0) <= 25 }, "Meter stays inside its bounds")
        let cards = UI.cards(width: 354, heights: [198, 80, 134, 126, 99, 212, 76])
        check(cards[0].minY == 0 && cards[1].minY > 0, "Grid has staggered starts")
        check(cards[2].minX == cards[1].minX && cards[2].minY == cards[1].maxY + 12, "Shortest column gets next item")
        check(cards.allSatisfy { $0.minX >= 0 && $0.maxX <= 354 }, "No cropped history cards")
        check(cards.indices.allSatisfy { i in
            cards.prefix(i).allSatisfy { !$0.intersects(cards[i]) }
        }, "Varying card heights never collide")
        let narrow = UI.cards(width: 275, heights: [90,120,100])
        check(narrow.allSatisfy { $0.minX == 0 && $0.width == 275 }, "Narrow displays use one full column")
        check(UI.cards(width: 354, heights: []).isEmpty, "No fabricated meetings")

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
        check(UI.taskInfo(item, owner: "Ari") == "Ari  ·  next Tuesday", "Task rows preserve the spoken due wording")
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
        check(UI.taskInfo(item, owner: "Ari").contains("Date needs review"), "Uncertain date cannot appear settled")
        check(UI.reviewRows(turns, entries: [item], speakers: ids) == [1, 4, 5, 6],
              "Review joins contested evidence and unknown voices without duplicates")
        check(UI.reviewRows(turns, entries: [], speakers: ids) == [6], "Clearing a claim preserves independent speaker warnings")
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
        check(UI.taskInfo(item, owner: nil) == "Unassigned  ·  No date", "No fabricated owner or date")
        item.review = true
        check(group(item) == .review, "Tentative claim isolated")
        item.review = false
        item.category = "decision"
        check(group(item) == .decisions, "Confirmed decision")
        check(!UI.taskLike(item) && UI.taskInfo(item, owner: nil).isEmpty, "Decisions are not tasks")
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
