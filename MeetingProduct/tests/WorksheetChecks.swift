#if WORKSHEET_TESTS
import Foundation
import FoundationModels

/// Assertions are deliberately separate from the fictional source. Only raw
/// numbered turns are ever sent to the real, optional on-device generator.
@main enum WorksheetChecks {
    typealias Turn = LocalBrief.Turn
    private static func rules(_ rows: [Turn]) -> MeetingSummary {
        LocalBrief.assemble(LocalBrief.cleanTurns(rows), nil, reason: "Test excerpts")
    }
    private static func dialogue(_ script: [(String?, String)]) -> [Turn] {
        script.enumerated().map { index, pair in
            Turn(id: index + 1, speaker: pair.0, text: pair.1, uncertainSpeaker: pair.0 == nil)
        }
    }
    private static func verify(_ summary: MeetingSummary, disputed: Bool = false) -> Bool {
        let items = summary.items
        let quote = items.first { $0.category == "task" && $0.evidence == [2,5,6] }
        let cost = items.first { $0.category == "task" && $0.evidence == [3,7] }
        let decision = items.first { $0.category == "decision" && $0.evidence == [4,8] }
        return items.count == 6 && items.allSatisfy { $0.namedOwner == nil } &&
            quote?.owner == (disputed ? nil : "B") && quote?.due == (disputed ? nil : "Monday") &&
            quote?.text.contains("vendor quote") == true && quote?.text.contains("Friday") == false &&
            ((quote?.dateNeedsReview == true) == disputed) && (!disputed || quote?.review == true) &&
            cost?.owner == "C" && cost?.due == "Thursday 10 am" && cost?.text.localizedCaseInsensitiveContains("cost sheet") == true &&
            decision?.text.contains("Sirf Jaipur pilot") == true && decision?.text.contains("₹50,000") == true &&
            items.contains { $0.category == "review" && $0.review && $0.evidence == [7] && $0.text.contains("pending") } &&
            items.contains { $0.category == "dropped" && $0.evidence == [4,8] && $0.text.contains("Airport kiosk") } &&
            items.contains { $0.category == "open" && $0.evidence == [9] && $0.text.contains("Signage") &&
                $0.owner == nil && $0.due == nil && $0.dateNeedsReview != true } &&
            !summary.overview.localizedCaseInsensitiveContains("approved")
    }

    // Test the non-fallback state with a supported, test-only topic sentence.
    // This exercises reconciliation and the same host gate without claiming a model ran.
    private static func candidates(_ lines: [(String?,String)], _ topic: String, _ ids:[Int] = [1]) -> MeetingSummary {
        let rows = LocalBrief.cleanTurns(dialogue(lines))
        let draft = LocalBrief.Draft(overview:"The team discussed " + topic + ".", evidence:ids,
                                     decisions:[], open:[], tasks:[], dropped:[])
        return LocalBrief.assemble(rows, draft, reason:"Test")
    }

    private static func independentControls(_ check: (Bool,String) -> Void) {
        let old = "The courier pickup is approved for ₹16,500."
        let replacement = "Correction. The courier pickup is approved for ₹16,050."
        let adjusted = candidates([("A",old),("A",replacement)],"courier pickup")
        check(adjusted.items.count == 1 && adjusted.items.contains {
            $0.category == "decision" && !$0.review && $0.evidence == [1,2] &&
            $0.text.contains("₹16,050") && !$0.text.contains("₹16,500")
        }, "corrected grant supersedes original")
        let several = candidates([("A",old),("A","The courier delivery is approved for ₹1,050."),
                                  ("A",replacement),("B","I will review the permit Thursday.")],"courier pickup")
        check(several.items.filter { $0.category == "decision" }.count == 2 &&
              several.items.contains { $0.evidence == [1,3] && $0.text.contains("16,050") } &&
              several.items.contains { $0.evidence == [2] && $0.text.contains("1,050") } &&
              several.items.contains { $0.owner == "B" && $0.due == "Thursday" && $0.evidence == [4] },
              "correction isolated from other grant and subsequent task")
        let otherAuthority = candidates([("A",old),("B",replacement)],"courier pickup")
        check(otherAuthority.items.count == 1 && otherAuthority.items[0].review &&
              otherAuthority.items[0].evidence == [1,2], "conflicting grant authority")
        let send = "I will send the cedar audit Tuesday."
        let retract = "I cannot send the cedar audit Tuesday. I retract my offer."
        let withdrawn = candidates([("A",send),("A",retract)], "cedar audit")
        check(withdrawn.items.count == 1 && withdrawn.items.contains {
            $0.category == "dropped" && $0.owner == nil && $0.due == nil && $0.evidence == [1,2]
        }, "first-person withdrawal")
        for (voice,text) in [("B",retract), ("A","I cannot review the cedar audit Tuesday."),
                             ("A","I cannot send the pine audit Tuesday."),("A","Should I retract my offer?")] {
            let safe = candidates([("A",send),(voice,text)],"cedar audit")
            check(safe.items.contains { $0.category == "task" && $0.owner == "A" && $0.evidence == [1] &&
                !$0.review && $0.due == "Tuesday" }, "separate commitment stays active")
        }
        let second = "I will send the pine audit Tuesday."
        let withdrawnOne = candidates([("A",send),("A",second),("A",retract)],"cedar audit")
        check(withdrawnOne.items.contains { $0.category == "dropped" && $0.evidence == [1,3] } &&
              withdrawnOne.items.contains { $0.owner == "A" && $0.evidence == [2] && !$0.review }, "one refusal affects one promise")
        let unknown = "Tuesday nahi, Wednesday."
        let both = candidates([("A",send),("B",second),(nil,unknown)],"cedar audit")
        check(both.items.count == 2 && both.items.allSatisfy { item in
            item.review && item.dateNeedsReview == true && item.owner == nil && item.due == nil &&
                item.evidence.count == 2 && item.evidence.last == 3 && !item.text.contains("Tuesday")
        }, "unresolved shared deadline")
        let onlyOne = candidates([("A",send),("B",second),("C","Cedar audit Tuesday?"),(nil,unknown)],"cedar audit")
        check(onlyOne.items.count == 2 &&
            onlyOne.items.contains { $0.evidence == [1,3,4] && $0.dateNeedsReview == true && $0.owner == nil && $0.due == nil } &&
            onlyOne.items.contains { $0.evidence == [2] && $0.owner == "B" && $0.due == "Tuesday" && !$0.review },
            "bridge limits disputed shared deadline")
        let assignment = "Alex is assigned to inspect the courier pickup by Monday."
        for intro in ["I am Alex.", "I'm Alex.", "Main Alex hoon.", "I am Alex too."] {
            let sameNames = candidates([("A","My name is Alex."),("B",intro),("C",assignment)],"courier pickup",[3])
            check(sameNames.items.count == 1 && sameNames.items[0].review && sameNames.items[0].owner == nil &&
                sameNames.items[0].namedOwner == nil && sameNames.items[0].evidence.contains(3), "unresolved duplicate name")
        }
        let oneName = candidates([("A","My name is Alex."),("A","I'm Alex."),("C",assignment)],"courier pickup",[3])
        check(oneName.items.count == 1 && oneName.items[0].namedOwner == "Alex" && !oneName.items[0].review, "one name repeated by one voice")
        let question = "Can someone verify the packing slips?"
        for answer in ["I will verify the packing slips.", "I'll do it.", "Someone took this, I couldn't hear who."] {
            let disputed = candidates([("A",question),(nil,answer)],"packing slips")
            check(disputed.items.count == 1 && disputed.items[0].review && disputed.items[0].category != "open" &&
                disputed.items[0].evidence == [1,2] && disputed.items[0].owner == nil, "request with unclear acceptance")
        }
        let followup = "We should verify the packing slips. No one is assigned. There is no date."
        let open = candidates([("A",followup)],"packing slips")
        check(open.items.count == 1 && open.items[0].category == "open" && open.items[0].owner == nil &&
              open.items[0].due == nil && !open.items[0].review && open.items[0].evidence == [1], "one ownerless follow-up")
        let accept = "I will verify the packing slips on Monday."
        let taken = candidates([("A",followup),("B",accept)],"packing slips")
        check(taken.items.count == 1 && taken.items[0].category == "task" && taken.items[0].evidence == [1,2] &&
              taken.items[0].owner == "B" && !taken.items[0].review, "retire open on acceptance")
        let split = candidates([("A","We should verify the packing slips."),("A","No one is assigned."),
                                ("A","There is no date."),("B",accept)],"packing slips")
        check(split.items.count == 1 && split.items[0].owner == "B" && split.items[0].evidence == [1,2,3,4], "separate status fragments")
        let independent = candidates([("A",followup),("A","We should verify the packing labels."),("B",accept)],"packing slips")
        check(independent.items.count == 2 && independent.items.contains { $0.category == "open" && $0.evidence == [2] } &&
              independent.items.contains { $0.owner == "B" && $0.evidence == [1,3] }, "distinct work sharing a verb")
        let topics = [("A","Badge printing is delayed."), ("B","The lanyard budget is unchanged.")]
        check(candidates(topics, "lanyard printing", [1,2]).overview.hasPrefix("Test"), "no spliced topic")
        check(candidates(topics, "badge printing and lanyard budget", [1,2]).overview.hasSuffix("[1] [2]"), "separate phrases stay valid")
        for assertion in ["The team discussed lanyard printing.", "Lanyard printing was discussed."] {
            let mixed = MeetingSummary(overview:assertion + " [1] [2]",items:[])
            check(LocalBrief.validated(mixed,against:dialogue(topics)) == nil, "host rejects spliced topic")
        }
        let distinct = candidates(topics,"badge printing and lanyard budget",[1,2])
        check(LocalBrief.validated(distinct,against:dialogue(topics)) != nil, "host accepts separate topics")
        let small = candidates([("Q","Please examine the booth map.")],"booth map")
        check(small.overview.hasSuffix("[1]"), "literal three-letter noun")
        let plan = "We should check the seating plan. Nobody has volunteered."
        let ready = candidates([("A",plan),("B","I will check the seating plan Friday night.")],"seating plan")
        check(ready.items.count == 1 && ready.items[0].category == "task" && !ready.items[0].review &&
            ready.items[0].owner == "B" && ready.items[0].due == "Friday night" &&
            ready.items[0].evidence == [1,2], "volunteer closes the original open item")
        let separateWork = candidates([("A",plan),("B","I will check the lighting plan Friday night.")],"seating plan")
        check(separateWork.items.count == 2 && separateWork.items.contains { $0.category == "open" &&
            $0.evidence == [1] && $0.text.contains("seating") && $0.owner == nil }, "different object remains open")
        // A backward reference can describe work already cited in a source.
        // It cannot create new work or erase a second, concrete object.
        let photo = "We should review the photo proof. No one has claimed it yet."
        let volunteer = "I will review the photo proof tomorrow morning."
        let accepted = candidates([("A",photo),("B",volunteer)],"photo proof")
        check(accepted.items.count == 1 && accepted.items[0].category == "task" && !accepted.items[0].review &&
              accepted.items[0].owner == "B" && accepted.items[0].due == "tomorrow morning" &&
              accepted.items[0].evidence == [1,2], "backward status cannot survive acceptance")
        let twoObjects = candidates([("A",photo + " We should review the print proof."),("B",volunteer)],"photo proof")
        check(twoObjects.items.count == 2 && twoObjects.items.contains { $0.category == "open" &&
              $0.text.contains("print proof") && $0.evidence == [1] && !$0.review } &&
              twoObjects.items.contains { $0.owner == "B" && $0.evidence == [1,2] }, "two objects share one source")
        let distinctOpen = candidates([("A","Who will check the stage plan? No one has claimed the route map.")],"stage plan")
        check(distinctOpen.items.count == 2 && distinctOpen.items.allSatisfy { $0.category == "open" &&
              $0.owner == nil && !$0.review } && distinctOpen.items.contains { $0.text.contains("route map") },
              "unknown owner with a separate object")
        check(!rules(dialogue([("A","Nobody has picked it up yet.")])).items.contains { $0.category == "open" },
              "unresolved pronoun cannot stand alone")
        let separateStatus = candidates([("A","We should inspect the steel rails."),("B","Nobody has accepted that yet."),
                                         ("C","I will inspect the steel rails on Monday.")],"steel rails")
        check(separateStatus.items.count == 1 && separateStatus.items[0].owner == "C" &&
              separateStatus.items[0].evidence == [1,2,3], "backward reference in a later source")
        let shortTerms = [("V","Main AV kit check karungi. Approval abhi pending hai.")]
        let checked = candidates(shortTerms,"AV kit")
        check(checked.overview.hasSuffix("[1]") && LocalBrief.validated(checked, against:dialogue(shortTerms)) != nil &&
            checked.items.count == 2 && checked.items.contains { $0.category == "task" && !$0.review && $0.owner == "V" &&
                $0.due == nil && $0.evidence == [1] } && checked.items.contains { $0.category == "review" &&
                $0.review && $0.text.contains("pending") }, "undated short technical object and pending approval")
        let separateKits = candidates([("A","We should check the UV kit."), ("V","I will check the PA kit.")],"UV kit")
        check(separateKits.items.count == 2 && separateKits.items.contains { $0.category == "open" && $0.evidence == [1] } &&
              separateKits.items.contains { $0.owner == "V" && $0.evidence == [2] }, "acronyms distinguish objects")
        check(candidates(shortTerms,"PA kit").overview.hasPrefix("Test") &&
              candidates([("A","The PA rig is ready."),("B","The UV kit is here.")],"PA kit",[1,2]).overview.hasPrefix("Test"),
              "reject invented or spliced short phrase")
        check(!rules(dialogue([("A","Haan, main kal tak bhejunga.")])).items.contains { $0.category == "task" },
              "implicit acceptance still requires a request")

    }

    static func main() async throws {
        var count = 0, failed = [String]()
        func check(_ condition: Bool, _ label: String) {
            count += 1
            if !condition { failed.append(label) }
        }
        let rows = WorksheetInput.rows()
        let base = rules(rows)
        check(verify(base) && base.items.allSatisfy(\.review), "D fallback")
        check(LocalBrief.validated(base, against: rows) != nil, "D self validation")
        check(verify(rules(WorksheetInput.rows(unresolved: [6])), disputed: true), "unknown voice")
        var uncertain = rows
        uncertain[5].uncertainWords = true
        check(verify(rules(uncertain), disputed: true), "unclear correction")
        check(LocalBrief.validated(base, against: uncertain) == nil, "stale words")
        let other = rows.map { row in
            Turn(id: row.id, speaker: row.id == 6 ? "late-voice-4" : row.speaker, text: row.text, uncertainSpeaker: false)
        }
        check(verify(rules(other), disputed: true), "different speaker")
        // Independent one-change controls. Keep the other eight lines fixed.
        let keep = rules(WorksheetInput.rows([6:"Haan, Friday tak bhejunga."]))
        check(keep.items.filter { $0.category == "task" }.count == 2 && keep.items.contains {
            $0.due == "Friday" && $0.owner == "B" && $0.evidence.contains(2)
        }, "retain date without negation")
        let echoed = rules(WorksheetInput.rows([5:"Quote Monday ko?"]))
        check(echoed.items.contains { $0.evidence == [2,6] && $0.owner == "B" && $0.due == "Monday" }, "different echo never assigns")
        let course = rules(WorksheetInput.rows([3:"Main Thursday ko course sheet review karungi.",
            7:"Course sheet Thursday subah das baje review karungi. Approval abhi pending hai."]))
        check(course.items.contains { $0.evidence == [3,7] && $0.owner == "C" && $0.due == "Thursday 10 am"
            && $0.text.localizedCaseInsensitiveContains("course sheet") }, "one object change")
        let bought = rules(WorksheetInput.rows([7:"Cost sheet Thursday subah das baje review karungi. I approve the spending."]))
        check(bought.items.contains { $0.evidence == [7] && $0.category == "decision" } &&
              bought.items.contains { $0.evidence == [3,7] && $0.category == "task" }, "one status change")
        let sharedDay = rules(WorksheetInput.rows([3:"Main Friday ko badge order check karungi."]))
        check(sharedDay.items.contains { $0.evidence == [2,5,6] && $0.owner == "B" && $0.due == "Monday" } &&
              sharedDay.items.contains { $0.evidence == [3] && $0.owner == "C" && $0.due == "Friday" }, "unrelated shared deadline")
        let uncertainActor = rules(dialogue([("Z","Someone took this, I couldn't hear who.")]))
        check(uncertainActor.items.count == 1 && uncertainActor.items[0].category == "review" &&
              uncertainActor.items[0].owner == nil, "claimed but unknown")
        let implicit = rules(dialogue([("A","Can you send the supplier quote?"), ("V","Haan, main Monday tak bhejunga.")]))
        check(implicit.items.count == 1 && implicit.items[0].evidence == [1,2] && implicit.items[0].owner == "V" &&
              implicit.items[0].due == "Monday" && implicit.items[0].text.contains("supplier quote"), "implicit acceptance")
        let different = WorksheetInput.rows([
            3: "Main Thursday ko course sheet review karungi.",
            4: "Surat pilot ka budget saath hazaar rupaye hai. Station board bhi try karein?",
            6: "Friday nahi. Wednesday tak bhejunga.",
            7: "Course sheet Thursday subah nau baje review karungi. The purchase has been approved.",
            8: "Final decision. Sirf Surat pilot karenge, budget sixty thousand rupees. Station board drop karte hain."
        ])
        let changed = rules(different)
        check(changed.items.contains { $0.evidence == [2,5,6] && $0.due == "Wednesday" }, "different date")
        check(changed.items.contains { $0.evidence == [3,7] && $0.due == "Thursday 9 am" && $0.text.localizedCaseInsensitiveContains("course sheet") }, "literal course")
        check(changed.items.contains { $0.evidence == [4,8] && $0.category == "decision" && $0.text.contains("Surat") && $0.text.contains("₹60,000") }, "changed site and amount")
        check(changed.items.contains { $0.category == "decision" && $0.evidence == [7] && $0.text.contains("approved") }, "genuine approval")
        check(!changed.items.contains { $0.text.localizedCaseInsensitiveContains("cost sheet") || $0.text.contains("Jaipur") || $0.text.contains("₹50,000") }, "no fixture leakage")
        let night = rules(WorksheetInput.rows([2:"I will send the vendor quote on Friday night.", 6:"Yes, Friday night."]))
        check(night.items.contains { $0.owner == "B" && $0.due == "Friday night" && $0.evidence == [2] }, "positive night")
        let split = dialogue([("X","I will mail the contract Friday."), ("X","Friday nahi."), ("Q","Which day?"), ("X","Tuesday tak bhejunga.")])
        check(rules(split).items.contains { $0.owner == "X" && $0.due == "Tuesday" && $0.evidence == [1,2,4] }, "interrupted correction")
        let unowned = dialogue([("A","We should check the shipment."),("voice-4","I will check the shipment on Friday.")])
        let live = rules(unowned)
        check(live.items.count == 1 && live.items[0].owner == "voice-4" && live.items[0].evidence == [1,2], "unowned then volunteer")
        let assignment = rules(dialogue([("X","Taylor is assigned to inspect the shipment by Thursday.")]))
        check(assignment.items.contains { $0.namedOwner == "Taylor" && $0.owner == nil && $0.due == "Thursday" }, "explicit named assignment")
        let ask = dialogue([("X","Can you send the permit?"),("Z","I'll do it by Thursday.")])
        let yes = rules(ask)
        check(yes.items.count == 1 && yes.items[0].owner == "Z" && yes.items[0].evidence == [1,2] && yes.items[0].due == "Thursday", "request accepted")
        let indirect = rules(dialogue([("X","Taylor, could you send the permit by Thursday?"),("Z","Taylor said I will send the permit.")]))
        check(!indirect.items.contains { $0.category == "task" || $0.namedOwner != nil || $0.owner != nil }, "no guessed owner")
        let enacted = "The transport budget has been approved."
        let repeal = "I withdraw approval for the transport budget."
        let rescinded = dialogue([("A", enacted), ("A", repeal)])
        let after = rules(rescinded)
        check(after.items.contains { $0.category == "dropped" && $0.evidence == [1,2] } && !after.items.contains { $0.category == "decision" }, "approval withdrawn")
        for text in ["I withdraw approval for the equipment budget.", "I did not withdraw approval for the transport budget.", "Should we withdraw approval for the transport budget?"] {
            check(rules(dialogue([("A",enacted), ("A",text)])).items.contains { $0.category == "decision" && $0.evidence == [1] }, "unrelated or hypothetical withdrawal")
        }
        let pending = "Approval for the transport budget is pending."
        let later = rules(dialogue([("A",enacted), ("A",pending)]))
        check(!later.items.contains { $0.category == "decision" } && later.items.contains { $0.category == "review" && $0.evidence == [1,2] }, "back to pending")
        let laterYes = rules(dialogue([("A",pending), ("A",enacted)]))
        check(laterYes.items.count == 1 && laterYes.items[0].category == "decision" && laterYes.items[0].evidence.contains(2), "pending to genuine approval")
        let entry = base.items.firstIndex { $0.category == "task" && $0.evidence.contains(2) }!
        for field in ["owner", "date", "evidence", "named", "category", "amount", "certainty"] {
            var fake = base
            switch field {
            case "owner": fake.items[entry].owner = "C"
            case "date": fake.items[entry].due = "Friday"
            case "evidence": fake.items[entry].evidence = [2,6]
            case "named": fake.items[entry].namedOwner = "Taylor"
            case "category": fake.items[entry].category = "decision"
            case "amount": fake.items[entry].text += " up to ₹80,000"
            default: fake.items[entry].review = false
            }
            check(LocalBrief.validated(fake, against: rows) == nil, "reject false " + field)
        }
        for sentence in ["Airport kiosk confirmed. [8]", "Jaipur pilot approved. [8]", "The Jaipur pilot costs ₹70,000. [8]", "The Jaipur pilot costs eighty thousand rupees. [8]", "Eliza owns the Jaipur pilot. [8]", "The team confirmed London pilot. [8]", "The Jaipur pilot was confirmed. [5]"] {
            var fake = base
            fake.overview = sentence
            check(LocalBrief.validated(fake, against: rows) == nil, "reject unsupported overview")
        }
        var stale = after
        stale.overview = "The transport budget received approval. [1]"
        check(LocalBrief.validated(stale, against: rescinded) == nil, "stale approval claim")
        let adapter = try GemmaNotes.prepare(rows)
        check(adapter.all.count == 9 && adapter.excerpts.count == 9, "adapter source coverage")
        independentControls(check)
        print("Typed worksheet checks", count - failed.count, "/", count, "failures", failed)
        print("LiteRTLM linked", GemmaNotes.runtimeAvailable, "Apple model available", SystemLanguageModel.default.isAvailable)
        if CommandLine.arguments.contains("--model") {
            let start = Date()
            let actual = try await LocalBrief.extract(rows)
            let generated = actual.overview.hasSuffix("]")
            print("Apple local D seconds", Date().timeIntervalSince(start), "generated", generated, "cards", actual.items.count)
            check(generated && verify(actual) && LocalBrief.validated(actual, against: rows) != nil, "Apple D")
            check(actual.items.filter { !$0.review }.count == 5, "validated D statuses")
        }
        if !failed.isEmpty { print("Failed", failed); exit(1) }
        print("PASS worksheet", count)
    }
}
#endif
