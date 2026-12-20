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

        var lead = MeetingSummary(overview:"The team discussed the safety briefing. [1]",items:[
            SummaryEntry(category:"decision",text:"The briefing is confirmed for Friday.",owner:nil,due:nil,evidence:[2],review:false),
            SummaryEntry(category:"open",text:"Who will bring the projector?",owner:nil,due:nil,evidence:[3],review:false)
        ])
        func outcome(_ rows:[ReviewLine] = turns, partial:Bool = false) -> Int? {
            UI.outcomeIndex(lead,in:rows,speakerIDs:ids,partial:partial)
        }
        check(outcome() == 0 && lead.items[outcome()!].evidence == [2], "Use the exact outcome's own evidence")
        check(outcome(partial:true) == nil,"Never present an outcome across a gap")
        var held = turns
        held[1].uncertainWords = true
        check(outcome(held) == nil,"Unclear wording cannot headline the notes")
        held[1] = ReviewLine(id:"turn-31",start:1,end:2,text:"Shared voice",person:ids[0],overlap:true)
        held[1].speakerConfirmed = true
        check(outcome(held) == nil,"A manual name does not remove overlap")
        lead.items[1].evidence = [2]
        lead.items[1].review = true
        check(outcome() == nil,"Disagreement on another item blocks the same line")
        lead.items[1].review = false
        lead.overview = "The briefing includes two workshops. [1]"
        check(outcome() == nil,"Keep the existing descriptive lead")
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let recordedZone = "Asia/Kolkata"
        func topic(_ line:ReviewLine) -> String {
            MeetingTopic.title(overview:nil, decision:nil, task:nil, rows:[line], blocked:[],
                               date:recordedAt,timeZone:recordedZone)
        }
        var unclearClip = ReviewLine(id:"unclear",start:0,end:2,text:"For the spring market, we chose blue tents.",
                                   person:"A",uncertainWords:true)
        check(topic(unclearClip) == "Spring market", "A caption dispute alone must preserve the topic")
        unclearClip.decoderWarning = true
        check(topic(unclearClip) == MeetingTopic.dateTitle(recordedAt,timeZone:recordedZone),
              "A fully degraded clip must not acquire an unreliable title")
        func heading(_ name:String) -> String? {
            let item = MeetingListItem(id:UUID(),date:recordedAt,duration:2,title:name,
                                       isPartial:false,timeZone:recordedZone)
            return UI.summaryHeading(item,lines:[unclearClip])
        }
        check(heading(topic(unclearClip)) == nil, "Avoid a second date beside an empty summary")
        check(heading("Plan for 2027") == "Plan for 2027", "Keep real titles with numbers")
        check(heading(unclearClip.text) == nil, "Avoid repeating a single quote as the heading")
        check(heading(String(unclearClip.text.dropLast())) == nil, "Ignore a final stop when checking duplicate headings")
        let persisted = try! JSONDecoder().decode(ReviewLine.self,from:JSONEncoder().encode(unclearClip))
        check(persisted.decoderWarning == true && topic(persisted) == topic(unclearClip), "Wording check after relaunch")
        unclearClip.uncertainWords = false
        check(topic(unclearClip) == "Spring market", "A corrected line restores the subject")
        check(UI.cardPreview("For the spring market, we agreed to use blue tents.",title:"Spring market")
              == "We agreed to use blue tents.", "Remove exact repeated heading on tiles")
        check(UI.cardPreview("For the autumn market, we agreed to use blue tents.",title:"Spring market")
              == "For the autumn market, we agreed to use blue tents.", "Keep a different subject")
        check(UI.cardPreview("If the stage is ready, we can proceed.",title:"Stage") == "If the stage is ready, we can proceed.",
              "Never strip a condition")
        var paragraphs = UI.LiveParagraphs()
        let opening = "Will the auditorium be available? Our speaker will need a screen."
        let closing = "क्या आप भेज सकते हैं? I’ll check with the café staff at 3 p.m."
        for text in [opening, opening + " " + closing, opening + " " + closing + " 👍🏽",
                     opening.replacingOccurrences(of:"auditorium",with:"library") + " " + closing,
                     Array(repeating:"हाँ",count:73).joined(separator:" "), "", "Short draft."] {
            paragraphs.update(text)
            let readback = (paragraphs.settled + [paragraphs.current]).joined(separator:" ")
            check(readback.split(whereSeparator: \.isWhitespace) == text.split(whereSeparator: \.isWhitespace),
                  "Live reading preserves all words including corrected prefixes")
            check(paragraphs.current.split(whereSeparator: \.isWhitespace).count <= 30, "Current live paragraph is bounded")
        }

        let settled = String(repeating: "We’ll meet at the café. कल सुबह दस बजे। ", count: 60)
        for text in [settled, settled.decomposedStringWithCanonicalMapping + "👩🏽‍💻",
                     settled + "okay", "Done.", ""] {
            paragraphs.update(text)
            let result = (paragraphs.settled + [paragraphs.current]).joined(separator:" ")
            let actual = result.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            let expected = text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            check(actual.utf8.elementsEqual(expected.utf8), "A settled caption changed Unicode form or became shorter")
        }

        check(UI.reviewHeading("negation").contains("missing"), "A dropped negation has a dedicated warning")
        check(UI.reviewHeading("number").contains("number"), "Number disagreement has its own prompt")
        check(UI.reviewHeading("private detail") == "Check the transcript", "Unknown kinds never echo private data")
        check(UI.reviewTime(nil, 20) == nil && UI.reviewTime(-1, 10) == nil, "No invented timestamp")
        check(UI.reviewTime(65_000, 68_500) == "01:05–01:08", "Ranges are in capture milliseconds")
        check(UI.reviewTime(9_400, 9_700) == "00:09", "One instant in a single second")
        check(UI.reading("  ", fallback:"Missing") == "Missing", "A missing final is explicit")
        check(UI.reading(" nahi ", fallback:"Missing") == " nahi ", "A private reading never gets rewritten")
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
        check(UI.inkLevel(0) == 0 && UI.inkLevel(.nan) == 0 && UI.inkLevel(-1) == 0, "No fake input signal")
        check(UI.inkLevel(0.04) < UI.inkLevel(0.14) && UI.inkLevel(1) == 1, "Meter follows bounded real input")
        let appended = UI.Caption(previous: "First move", current: "First move to Jaipur.")
        check(appended.before == "First move" && appended.incoming == " to Jaipur." && appended.after.isEmpty,
              "Streaming leaves the shared prefix alone")
        let changed = UI.Caption(previous: "Send Friday please", current: "Send Monday please")
        check(changed.before == "Send " && changed.incoming == "Mon" && changed.after == "day please",
              "Corrections animate only the changed graphemes")
        let revised = UI.Caption(previous: "कल भेजना है 👨🏽‍💻", current: "सोमवार को भेजना है 👨🏽‍💻")
        check(revised.before + revised.incoming + revised.after == "सोमवार को भेजना है 👨🏽‍💻",
              "Graphemes and whitespace survive a replacement")
        let retracted = UI.Caption(previous: "We agreed to", current: "We agreed")
        check(retracted.incoming.isEmpty && retracted.before == "We agreed", "A retraction cannot invent a new word")
        let duplicate = UI.Caption(previous: "Already visible", current: "Already visible")
        check(duplicate.incoming.isEmpty && duplicate.after.isEmpty, "Repeated snapshots never replay")
        let firstDeadline = Date(timeIntervalSince1970:1000)
        let laterDeadline = firstDeadline.addingTimeInterval(3600)
        check(UI.followUpOrder([(9,true,firstDeadline),(6,false,laterDeadline),(3,false,nil),
                                (7,false,firstDeadline),(8,false,firstDeadline),(10,true,nil)]) == [7,8,6,3,9,10],
              "Tasks keep source IDs and sort by completion, deadline and source order")
        check(UI.followUpOrder([]).isEmpty, "No placeholder actions")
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
        var phrasing = item
        phrasing.text = "Yes, I will print the poster by next Tuesday."
        check(UI.actionTitle(phrasing) == "Print the poster", "Confirmed task removes only wrapper and exact deadline")
        check(phrasing.text == "Yes, I will print the poster by next Tuesday." && phrasing.evidence == [2, 5, 6],
              "Display title never mutates source or provenance")
        phrasing.text = "I’ll review the quote before next Tuesday."
        check(UI.actionTitle(phrasing) == "Review the quote before next Tuesday.", "Keep a distinct before constraint")
        phrasing.text = "And I will, I will check and reply on that thread by next Tuesday."
        check(UI.actionTitle(phrasing) == "Check and reply on that thread", "Keep one action through a spoken restart")
        phrasing.text = "So, um, I’ll also book the room by next Tuesday."
        check(UI.actionTitle(phrasing) == "Book the room", "Do not put spoken filler in an event title")
        phrasing.text = "I will not approve the quote."
        check(UI.actionTitle(phrasing) == phrasing.text, "Preserve negation")
        phrasing.text = "Could you send it? Yes, I will."
        check(UI.actionTitle(phrasing) == phrasing.text, "Never rewrite a quoted request as an order")
        phrasing.text = "Yes, I will send ₹8,500 by next Tuesday."
        check(UI.actionTitle(phrasing) == "Send ₹8,500", "Keep exact amounts")
        phrasing.review = true
        check(UI.actionTitle(phrasing) == phrasing.text, "No shortening a review candidate")
        check(UI.importantRows(turns, entries: [item]) == [1, 4, 5], "Highlight only specific task turns")
        phrasing.category = "dropped"
        phrasing.evidence = [7]
        check(UI.importantRows(turns, entries: [phrasing]).isEmpty, "Ordinary missing voices remain visually neutral")
        phrasing.category = "decision"
        check(UI.importantRows(turns, entries: [phrasing]) == [6], "Recognise unresolved voices on important decisions")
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
        var excerpts = (1...9).map {
            SummaryEntry(category: "review", text: "I could help.", owner: nil, due: nil, evidence: [$0], review: true)
        }
        excerpts[1] = item
        excerpts[3].due = "Tuesday"
        excerpts[4].evidence = [1,5]
        excerpts[6].namedOwner = "Ari"
        excerpts[7].owner = ids[0]
        check(UI.secondaryReviews([0,1,2,3,4,5], in:excerpts).isEmpty, "Three uncertain excerpts need no disclosure")
        check(UI.secondaryReviews(Array(excerpts.indices), in:excerpts) == [5,8],
              "A long review keeps names, ownership, corrections, deadlines and disputed dates in view")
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
        // Incomplete recordings and empty summaries should open to the
        // transcript. A single disputed line can be shown in its entirety.
        let excerptOnly = MeetingSummary(overview:"From the transcript", items:[])
        let fragment = ReviewLine(id:"one",start:1,end:8,text:"I might call after the rehearsal.",person:"A",uncertainWords:true)
        let another = ReviewLine(id:"two",start:9,end:10,text:"If they approve.",person:nil)
        let question = SummaryEntry(category:"task",text:"Call the venue",owner:nil,due:nil,evidence:[1],review:true)
        let provisional = MeetingSummary(overview:excerptOnly.overview, items:[question])
        func start(_ summary: MeetingSummary?, _ lines:[ReviewLine], partial:Bool = false,
                   quotes:Bool = false, personal:Bool = false) -> UI.SummaryStart {
            UI.summaryStart(summary,lines:lines,speakerIDs:["A"],partial:partial,hasPassages:quotes,
                            hasPersonalTasks:personal)
        }
        check(start(provisional,[fragment]) == .singleLine,"Show exact words for a one-turn suggestion")
        check(start(excerptOnly,[fragment]) == .singleLine,"Allow the entire line without an assignment")
        check(start(provisional,[fragment],partial:true) == .transcript,"Never promote partial text")
        check(start(provisional,[fragment],quotes:true) == .notes,"Never duplicate a selected passage")
        check(start(lead,turns) == .notes,"Prefer a checked summary")
        check(start(excerptOnly,[fragment,another]) == .transcript,"Never join different turns")
        check(start(provisional,[fragment,another]) == .notes,"A visible suggestion needs its own row")
        check(start(excerptOnly,[fragment,another],personal:true) == .notes,"Keep personal work accessible")
        check(start(nil,[]) == .transcript,"Do not invent content while waiting for notes")
        var quoteLine = fragment
        quoteLine.text = "अगर सब मान जाएँ तो मैं कल बात करूँगा।"
        check(start(provisional,[quoteLine]) == .singleLine,"Keep a Hindi condition intact")
        quoteLine.text = String(repeating:"क",count:281)
        check(start(excerptOnly,[quoteLine]) == .transcript,"Never show a clipped commitment")
        quoteLine.text = "…"
        check(start(excerptOnly,[quoteLine]) == .transcript,"Punctuation alone is not a readable line")
        quoteLine.text = question.text
        check(start(provisional,[quoteLine]) == .reviewLine,"Never repeat a whole task as the only quote")
        var clear = question
        clear.owner = "A"
        clear.review = false
        quoteLine.text = "I will call the venue after lunch."
        quoteLine.uncertainWords = false
        check(start(.init(overview:excerptOnly.overview,items:[clear]),[quoteLine]) == .notes,
              "A confirmed task already has a destination")
        clear.text = "Considering the venue"
        clear.category = "review"
        clear.owner = nil
        clear.review = true
        check(start(.init(overview:excerptOnly.overview,items:[clear]),[quoteLine,another]) == .transcript,
              "A hidden review item does not make a summary")
        let parts = ["Are","you","ready?", "नहीं।","Wait", "until", "Friday", "."]
        let fragments = parts.enumerated().map {
            ReviewLine(id:"tiny-\($0.offset)",start:nil,end:nil,text:$0.element,person:nil,uncertainWords:true)
        }
        check(UI.shortReading(fragments) == "Are you ready?\nनहीं।\nWait until Friday.","Keep every word and sentence")
        var blocked = fragments
        blocked[3].speakerConfirmed = true
        check(UI.shortReading(blocked) == nil,"Never hide a confirmed voice")
        blocked = fragments
        blocked[4].text = String(repeating:"two ",count:8)
        check(UI.shortReading(blocked) == nil,"Do not flatten substantial turns")
        blocked = fragments
        blocked[1].text = ""
        check(UI.shortReading(blocked) == nil,"Do not cross an empty line")
        check(UI.shortReading(turns) == nil,"Regular conversation keeps its speakers")
        check(UI.shortReading(Array(fragments.prefix(5))) == nil,"Use ordinary turns for a short exchange")
        check(UI.shortReading(Array(repeating:fragments[0],count:33)) == nil,"Bound a fragmented preview")
        check(UI.shortReading(fragments+[ReviewLine(id:"talk",start:0,end:1,text:"Hello",person:nil,overlap:true)]) == nil,
              "Never order overlapping speech as a continuous reading")
        print("PASS · \(checks) presentation checks")
    }
}
#endif
