import Foundation

// Native macOS host. Only synthetic fixtures and isolated, short-lived files.
// From the checkout root in zsh or bash, compile with
// xcrun swiftc -j 1 -swift-version 5 -parse-as-library \
//   MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingView}.swift \
//   BuddyNotesIOS/{BetaSettings,BetaActions,BetaTaskState}.swift \
//   MeetingProduct/tests/TaskPolishTests.swift -o "$TMPDIR/TaskPolishTests"
// "$TMPDIR/TaskPolishTests"
@main @MainActor enum TaskPolishTests {
    static var failures = 0
    static let english = Locale(identifier:"en_IN")
    static func instant(_ iso:String) -> Date { ISO8601DateFormatter().date(from:iso)! }
    static var now:Date { instant("2026-12-20T04:30:00Z") } // Sunday, 10:00 in India
    static func check(_ value:Bool, _ message:String, line:Int = #line) {
        guard value else {
            print("FAIL · TaskPolishTests.swift line \(line) · \(message)")
            failures += 1
            return
        }
    }

    static func meeting(_ title:String = "Fixtures", zone:String = "Asia/Kolkata",
                        date:String = "2026-12-19T04:30:00Z", partial:Bool = false) -> MeetingListItem {
        MeetingListItem(id:UUID(),date:instant(date),duration:90,title:title,isPartial:partial,timeZone:zone)
    }

    static func hit(_ item:MeetingListItem, _ index:Int, _ due:String?, text:String = "I'll send the invitations.",
                    kind:MeetingSearchKind = .actions, category:String = "task") -> MeetingSearchHit {
        let note = SummaryEntry(category:category,text:text,owner:category == "open" ? nil : "A",due:due,
                                evidence:[index],review:kind != .actions)
        return MeetingSearchHit(id:"\(item.id)/\(index)",meeting:item,kind:kind,title:text,
            detail:"Mira · " + (due ?? "No date"),turnIDs:["turn-\(index)"],entry:note,ownerName:"Mira",
            dueDate:MeetingDue.date(for:note,anchor:item.date,timeZone:item.timeZone),
            source:.init(meeting:item.id,input:"synthetic",revision:0))
    }

    static func deadlines() {
        let item = meeting()
        let morning = hit(item,1,"Friday morning",text:"I’ll test the projector by Friday morning.")
        let display = BetaTaskDeadline(hit:morning,now:now,locale:english)
        check(display.title == "Test the projector" && display.label.contains("25") &&
              display.label.contains("morning") && display.window == .upcoming,"Retain a spoken part of day")
        let ambiguous = hit(item,2,"Friday",text:"I’ll send it by Friday at five.")
        check(BetaTaskDeadline(hit:ambiguous,now:now).title.contains("at five"),"A day alone cannot erase an uncertain hour")
        for (due,detail) in [("Friday at ten","at ten"),("tomorrow evening","evening"),
                             ("day after tomorrow morning","morning"),("this Friday night","night"),
                             ("शुक्रवार सुबह","सुबह"),("इस शुक्रवार शाम","शाम"),("tonight","night")] {
            let row = hit(item,3,due)
            let deadline = BetaTaskDeadline(hit:row,now:now,locale:english)
            let proposal = BetaTaskFlow.Suggestion(note:row.entry!,meeting:item)
            check(deadline.label.contains(detail) && proposal.schedule == .day &&
                  proposal.label(due:due).contains(detail),"Display \(due) without inventing a time")
        }
        let exact = hit(item,4,"Friday 3 pm",text:"I'll send the invitations on Friday at 3 pm.")
        let precise = BetaTaskDeadline(hit:exact,now:now,locale:english)
        check(precise.title == "Send the invitations" && precise.label.contains("3:00"),"Resolve equivalent clock wording")
        check(BetaTaskFlow.taskTitle(exact.entry!,meeting:item) == precise.title &&
              BetaTaskFlow.taskTitle(ambiguous.entry!,meeting:item)?.contains("at five") == true,
              "Changing an editor time should not leave a stale clock in the title or erase ambiguous wording")
        for ending in ["tomorrow at 4 pm", "tomorrow, at 4 pm", "today at 16:30",
                       "Friday at 3 pm", "day after tomorrow at noon", "by noon on Monday"] {
            let text = "I will collect the lens samples \(ending)."
            let source = LocalBrief.Turn(id:1,speaker:"A",text:text,uncertainSpeaker:false)
            guard let note = LocalBrief.quickSummary([source])?.items.first,
                  case .timed = BetaTaskFlow.Suggestion(note:note,meeting:item).schedule else {
                check(false,"Missing exact fixture time for \(ending)")
                continue
            }
            check(note.text == text && BetaTaskDeadline(note:note,meeting:item).title == "Collect the lens samples" &&
                  BetaTaskFlow.taskTitle(note,meeting:item) == "Collect the lens samples",
                  "Keep the original evidence but no stale clock in either title for \(ending)")
        }
        let mismatch = hit(item,4,"tomorrow 4 pm",text:"I will check the lens samples tomorrow at 5 pm.")
        check(BetaTaskDeadline(hit:mismatch).title.contains("5 pm"),"Only remove a matching clock")
        for due in ["next Friday","next week","अगले सोमवार","कल","2027-02-29"] {
            let review = hit(item,8,due,kind:.notes).entry!
            check(BetaTaskFlow.needsDateReview(review,meeting:item) && review.review &&
                  BetaTaskFlow.taskTitle(review,meeting:item) == nil &&
                  BetaTaskFlow.Suggestion(note:review,meeting:item).schedule == .unscheduled,
                  "Review without guessing an appointment for \(due)")
        }
        check(!BetaTaskFlow.needsDateReview(hit(item,9,"Friday",kind:.notes).entry,meeting:item) &&
              !BetaTaskFlow.needsDateReview(hit(item,10,nil,kind:.notes).entry,meeting:item),
              "A wording check alone cannot imply a disputed deadline")
        let day = hit(item,5,"tomorrow")
        let timed = hit(item,6,"tomorrow at 9 am")
        check(BetaTaskDeadline(hit:day,now:now).label == "Today" && !BetaTaskDeadline(hit:day,now:now).late,
              "Do not mark a date-only task overdue at midnight")
        check(BetaTaskDeadline(hit:timed,now:now).late && BetaTaskDeadline(hit:timed,now:now).label.contains("Today"),
              "Earlier time on the current day is overdue")
        check(BetaTaskDeadline(hit:day,now:instant("2026-12-20T18:30:00Z")).late,"Next source-zone day")
        let invalid = hit(meeting(zone:"Bad/Zone"),7,"Friday")
        check(BetaTaskDeadline(hit:invalid,now:now).window == .undated &&
              BetaTaskFlow.Suggestion(note:invalid.entry!,meeting:invalid.meeting).schedule == .unscheduled,
              "Invalid zone cannot create an appointment")
        print("PASS · spoken qualifiers, equivalent times, overdue boundaries and unresolved dates")
    }

    static func schedules() {
        let ny = TimeZone(identifier:"America/New_York")!
        let pacific = TimeZone(identifier:"America/Los_Angeles")!
        let india = TimeZone(identifier:"Asia/Kolkata")!
        let eastern = meeting(zone:ny.identifier)
        for (date,hours) in [("2026-03-08",23),("2026-11-01",25)] {
            let day = BetaTaskFlow.Suggestion(note:hit(eastern,1,date).entry!,meeting:eastern)
            let range = day.eventRange(in:pacific)!
            check(day.schedule == .day && day.end!.timeIntervalSince(day.start!) == Double(hours*3600) &&
                  range.end.timeIntervalSince(range.start) == Double(hours*3600),"All-day event across a clock change")
            let fields = day.schedule.components(for:day.start!,zone:ny)!
            check(fields.timeZone == nil && fields.hour == nil && fields.minute == nil &&
                  fields.calendar?.identifier == .gregorian,"Date-only reminders stay floating")
        }
        let shifted = meeting(zone:"America/Sao_Paulo")
        let nov4 = BetaTaskFlow.Suggestion(note:hit(shifted,1,"2018-11-04").entry!,meeting:shifted)
        check(nov4.end == instant("2018-11-05T02:00:00Z"),"A first valid hour of 01:00 must not leak into the next day")
        let skipped = BetaTaskFlow.Suggestion(note:hit(eastern,2,"2011-12-30").entry!,meeting:eastern)
        check(skipped.eventRange(in:TimeZone(identifier:"Pacific/Apia")!) == nil,"Do not shift a skipped civil day")
        let clock = BetaTaskFlow.Suggestion(note:hit(eastern,3,"2026-12-20 10 am").entry!,meeting:eastern)
        let when = instant("2026-12-20T15:00:00Z")
        check(clock.schedule == .timed && clock.eventRange(in:india)?.start == when &&
              clock.end == when.addingTimeInterval(1800),"Timed events preserve the stated instant across travel")
        let fields = clock.schedule.components(for:when.addingTimeInterval(21),zone:ny)
        check(fields?.date == when && fields?.hour == 10 && fields?.timeZone == ny,"Round reminder to selected minute")
        for value in ["2026-11-01T05:30:00Z","2026-11-01T06:30:00Z"] {
            check(clock.schedule.components(for:instant(value),zone:ny) == nil,"Do not silently choose a repeated hour")
        }
        check(BetaTaskFlow.Schedule.unscheduled.components(for:when,zone:ny) == nil,"No date means no date components")
        print("PASS · floating dates, travel, skipped days, midnight changes and repeated hours")
    }

    static func inbox(_ directory:URL) throws {
        let store = BetaTaskState(directory:directory)
        let one = meeting("Launch"), two = meeting("Staffing"), three = meeting("Late")
        let due = hit(one,1,"tomorrow"), soon = hit(one,2,"tomorrow at 11 am")
        let earlier = hit(one,3,"tomorrow at 9 am"), undated = hit(one,4,nil)
        let old = hit(two,1,"today"), next = hit(three,1,"day after tomorrow")
        let question = hit(two,2,nil,text:"Who will welcome visitors?",kind:.notes,category:"open")
        let a = MeetingActionGroup(meeting:one,actions:[due,soon,earlier,undated,due])
        let b = MeetingActionGroup(meeting:two,actions:[old])
        let c = MeetingActionGroup(meeting:three,actions:[next])
        let pending = MeetingActionGroup(meeting:two,actions:[question])
        let note = old.entry!
        check(store.setStatus("in_progress",note:note,meeting:two,expectedVersion:1),"Mark in progress")
        check(!store.toggle(note:note,meeting:two,expectedVersion:1) &&
              !store.setStatus("open",note:note,meeting:two,expectedVersion:1),"Stale taps cannot overwrite another change")
        check(store.toggle(note:note,meeting:two,expectedVersion:2) &&
              store.connectorState(old) == ("done",3),"Complete")
        let ledger = BetaTaskState(directory:directory)
        let index = ledger.inbox([b,c,a],suggestions:[pending],now:now)
        check(index.active == 5 && index.done == 1 && index.review == 1 && index.unavailable == 0,
              "Progress counts match eligible rows, excluding duplicate hits")
        check(index.refreshAt == instant("2026-12-20T05:30:01Z"),"Wake at nearest timed deadline")
        let grouped = index.sections(filter:.all,byDate:false)
        check(grouped.map(\.meeting) == [one,three,two] && grouped[0].rows == [earlier,due,soon,undated] &&
              grouped[2].rows == [question,old],"Overdue before today, review before completed")
        let buckets = index.sections(filter:.all,byDate:true)
        check(buckets.compactMap(\.window) == [.overdue,.today,.tomorrow,.undated,.review,.completed],
              "Meaningful, nonempty deadline sections")
        check(grouped[0].meetingHeader(at:0) == nil && buckets[1].meetingHeader(at:0) == one &&
              buckets[1].meetingHeader(at:1) == nil && buckets[3].meetingHeader(at:0) == one,
              "One header per consecutive meeting in each deadline section")
        let alternating = BetaTaskState.Inbox.Section(id:"mixed",window:.today,meeting:nil,rows:[due,old,soon])
        check(alternating.rows.indices.compactMap(alternating.meetingHeader) == [one,two,one],
              "Return to the earlier meeting's header after an intervening source")
        func search(_ q:String) -> [MeetingSearchHit] {
            index.sections(filter:.all,byDate:true,query:q,locale:english).flatMap(\.rows)
        }
        check(search("tomorrow") == [next] && search("Mira today") == [earlier,due,soon],
              "Search by current source-zone days, not stale spoken words")
        check(search("Sunday") == [earlier,due,soon] && search("Dec 21") == [next] &&
              search("2026-12-20") == [earlier,due,soon] && search("Dec 2").isEmpty,
              "An exact date cannot match its neighboring days")
        check(search("staffing visitors") == [question] && search("   ").count == 7,
              "Multiple search terms and whitespace")
        check(search("Mira Dec 2").isEmpty && search("Mira Dec 20 2026") == [earlier,due,soon] &&
              search("21 Dec Mira") == [next] && search("20 Dec 2025 Mira").isEmpty &&
              search("Mira 2026-12-21") == [next] && search("2026-12-21 Mira invitations") == [next] &&
              search("last Saturday Mira") == [old] && search("Mira Monday") == [next],
              "Exact dates, years and weekdays work in mixed keyword searches")
        check(search("Open question") == [question] &&
              index.sections(filter:.done,byDate:true,query:"Mira Dec 20").isEmpty &&
              index.sections(filter:.active,byDate:false,query:"Mira Dec 19").isEmpty,
              "Search visible review labels without bypassing status filters")
        let vague = hit(one,7,"next Friday",text:"I'll send the script next Friday.",kind:.notes)
        let mixed = ledger.inbox([a],suggestions:[MeetingActionGroup(meeting:one,actions:[vague])],now:now)
        check(mixed.sections(filter:.review,byDate:true,query:"next Friday").first?.rows == [vague] &&
              mixed.sections(filter:.active,byDate:false,query:"next Friday").isEmpty,
              "Retain vague wording on review rows without resolving it to a day")
        check(index.sections(filter:.review,byDate:true).first?.rows == [question] &&
              index.sections(filter:.active,byDate:false).flatMap(\.rows).count == 5 &&
              index.sections(filter:.done,byDate:true).first?.rows == [old],"All action filters")
        let shifted = "2026-12-20T18:45:00Z"
        let remote = meeting("East",zone:"America/New_York",date:shifted)
        let home = meeting("India",date:shifted)
        let travel = ledger.inbox([remote,home].map { MeetingActionGroup(meeting:$0,actions:[hit($0,1,"today")]) },
                                   now:instant(shifted))
        check(travel.sections(filter:.all,byDate:false,query:"Dec 20").compactMap(\.meeting) == [remote] &&
              travel.sections(filter:.all,byDate:false,query:"Dec 21").compactMap(\.meeting) == [home] &&
              travel.sections(filter:.all,byDate:true,query:"today").first?.rows.count == 2,
              "Search each task in the saved meeting's time zone")
        let afterTomorrow = hit(home,2,"day after tomorrow")
        let later = ledger.inbox([MeetingActionGroup(meeting:home,actions:[afterTomorrow])],now:instant(shifted))
        check(later.sections(filter:.all,byDate:true,query:"Mira day after tomorrow").first?.rows == [afterTomorrow],
              "A multiword relative day must not be treated as tomorrow")
        check(ledger.toggle(note:note,meeting:two,expectedVersion:3) &&
              ledger.connectorState(old) == ("in_progress",4),"Reopen to previous state after reload")
        let file = directory.appending(path:"state-v1.json")
        let original = try Data(contentsOf:file)
        var rows = try JSONSerialization.jsonObject(with:original) as! [String:[String:Any]]
        rows[rows.keys.first!]!["meeting"] = Data(repeating:0,count:32).base64EncodedString()
        let corrupt = try JSONSerialization.data(withJSONObject:rows)
        try corrupt.write(to:file)
        let conflict = BetaTaskState(directory:directory)
        let unavailable = conflict.inbox([b],now:now)
        let damagedKey = BetaActionReceipts.Key(meetingID:two.id,evidence:note.evidence,title:note.text,
                                                due:note.due,owner:note.owner,namedOwner:note.namedOwner)
        check(unavailable.unavailable == 1 && unavailable.active == 0 &&
              !conflict.toggle(note:note,meeting:two) && !conflict.canSchedule(damagedKey),
              "Do not assign status or schedule from a mismatched meeting")
        check(try Data(contentsOf:file) == corrupt,"Leave unverified state intact")
        print("PASS · stale writes, reopen, search, grouping, duplicate hits, counts and mismatched state")
    }

    static func edits(_ directory:URL) throws {
        let item = meeting()
        var note = hit(item,1,"tomorrow").entry!
        note.evidence = [2,7]
        let ledger = BetaTaskState(directory:directory)
        func taskKey(_ entry:SummaryEntry) -> BetaActionReceipts.Key {
            BetaActionReceipts.Key(meetingID:item.id,evidence:entry.evidence,title:entry.text,
                                   due:entry.due,owner:entry.owner,namedOwner:entry.namedOwner)
        }
        let original = taskKey(note)
        check(ledger.canSchedule(original) && ledger.setStatus("in_progress",note:note,meeting:item,expectedVersion:1) &&
              ledger.canSchedule(original),"Open and in-progress tasks can start a draft")
        check(ledger.toggle(note:note,meeting:item,expectedVersion:2) && !ledger.canSchedule(original) &&
              !ledger.toggle(note:note,meeting:item,expectedVersion:2),"A stale editor cannot add a completed task")
        var edited = note
        edited.due = "Friday"
        check(ledger.state(note:edited,meeting:item) == ("open",1) && ledger.canSchedule(taskKey(edited)),
              "Editing the deadline starts a new task without changing the old one")
        edited = note
        edited.owner = "B"
        check(ledger.state(note:edited,meeting:item) == ("open",1),"Reassignment does not inherit completion")
        edited = note
        edited.text += " Also send a map."
        check(ledger.state(note:edited,meeting:item) == ("open",1),"New wording has independent state")
        edited = note
        edited.evidence.reverse()
        check(taskKey(edited) == original && ledger.state(note:edited,meeting:item) == ("done",3),
              "Undo and source reordering recover the original completion")
        let reopened = BetaTaskState(directory:directory)
        check(!reopened.canSchedule(original) && reopened.toggle(note:note,meeting:item,expectedVersion:3) &&
              reopened.canSchedule(original) && reopened.state(note:note,meeting:item) == ("in_progress",4),
              "Reopening after a reload restores both scheduling and the earlier state")
        let fresh = meeting()
        let unsaved = BetaActionReceipts.Key(meetingID:fresh.id,evidence:[1],title:note.text,
                                             due:note.due,owner:note.owner,namedOwner:note.namedOwner)
        let before = reopened.version
        check(reopened.canSchedule(unsaved) && reopened.remove(fresh.id) && !reopened.canSchedule(unsaved) &&
              reopened.version != before,"Publish deletion of an open task with no saved status")
        check(reopened.remove(item.id) && !reopened.canSchedule(original),"No stale action after meeting deletion")
        print("PASS · changed deadlines, owners, edit history, stale drafts, completion and deletion")
    }

    static func acceptedRequests(_ directory:URL) throws {
        let status = directory.appending(path:"status")
        let ledger = BetaTaskState(directory:status)
        for (ask,reply,label) in [
            ("Can you send the invitations?", "I will do it tomorrow.", "Send the invitations"),
            ("Could someone check the projector?", "I’ll handle it tomorrow at 4 pm.", "Check the projector"),
            ("Can you please send the invitations?", "Yes, I'll do it.", "Send the invitations")
        ] {
            let lines = [ReviewLine(id:"ask",start:0,end:3,text:ask,person:"A"),
                         ReviewLine(id:"answer",start:4,end:6,text:reply,person:"B")]
            var record = ReviewRecord(id:UUID(),date:now,timeZone:"Asia/Kolkata",duration:7,expected:2,
                original:lines,isPartial:false,gaps:[],configuration:"Fixture",inputRevision:"one",measurements:[])
            check(record.prepareLocalNotes(),"Build two-turn acceptance")
            let index = MeetingSearchIndex(record)
            guard let group = index.group, let hit = group.actions.first, let note = hit.entry else {
                check(false,"Missing confirmed task for \(reply)")
                continue
            }
            let item = group.meeting
            let key = BetaActionReceipts.Key(note:note,meeting:item)
            check(group.actions.count == 1 && index.suggestions.isEmpty && note.owner == "B" &&
                  note.text == ask + " " + reply && hit.turnIDs == ["ask","answer"] &&
                  ledger.inbox([group]).active == 1 && ledger.canSchedule(key),
                  "Confirmed answer reaches the inbox with both sources and the responding speaker")
            check(BetaTaskDeadline(hit:hit).title == label && BetaTaskFlow.taskTitle(note,meeting:item) == label,
                  "Use the same concise subject in the app and drafts without the source dialogue")
            check(ledger.toggle(note:note,meeting:item,expectedVersion:1) && !ledger.canSchedule(key) &&
                  BetaTaskState(directory:status).inbox([group]).done == 1,"Completed after reopening")
            var disputed = note
            disputed.review = true
            check(!BetaTaskFlow.isEligible(disputed,meeting:item),"Disputed wording cannot be accepted")
            disputed = note
            disputed.dateNeedsReview = true
            check(!BetaTaskFlow.isEligible(disputed,meeting:item),"A contested deadline is never eligible")
            disputed = note
            disputed.evidence = [1,3]
            check(!BetaTaskFlow.isEligible(disputed,meeting:item),"An unrelated later reply is not evidence")
        }
        for words in ["Can you send the invitations?", "Can you send the invitations? Sure.",
                      "Can you send the invitations? I can do it tomorrow.",
                      "Can you send the invitations? I will do it tomorrow?",
                      "Will it work? I will do it tomorrow.",
                      "She asked, can you send the invitations? I will do it tomorrow.",
                      "Can you send the invitations? I will do it tomorrow if approved.",
                      "Can you send the invitations on Friday? I will do it tomorrow.",
                      "Can you send the invitations? I will do it tomorrow. Who will check?"] {
            let note = SummaryEntry(category:"task",text:words,owner:"B",due:"tomorrow",evidence:[1,2],review:false)
            let item = meeting()
            check(BetaTaskFlow.ReviewKind(note) == .question && !BetaTaskFlow.isEligible(note,meeting:item) &&
                  BetaTaskFlow.taskTitle(note,meeting:item) == nil,"Question remains protected · \(words)")
        }
        let long = SummaryEntry(category:"task",text:"Can you send " + String(repeating:"more ",count:26) +
            "invitations? I will do it tomorrow.",owner:"B",due:"tomorrow",evidence:[1,2],review:false)
        check(BetaTaskFlow.taskTitle(long,meeting:meeting()) == "Meeting follow-up",
              "A long request cannot send an excerpt to the editor")
        print("PASS · explicit request acceptance, retained evidence, concise drafts and question safeguards")
    }

    static func combinedLabels(_ directory:URL) throws {
        let history = MeetingHistory(directory:directory.appending(path:"meetings"))
        let rows = [
            ReviewLine(id:"first",start:0,end:2,text:"I will send the invoice by Tuesday.",person:"C"),
            ReviewLine(id:"next",start:3,end:5,text:"The window faces the street.",person:"A"),
            ReviewLine(id:"last",start:6,end:8,text:"The view is clear.",person:"B")
        ]
        var record = ReviewRecord(id:UUID(),date:now,timeZone:"Asia/Kolkata",duration:9,expected:0,
            original:rows,isPartial:false,gaps:[],configuration:"Synthetic",inputRevision:"one",measurements:[])
        check(record.prepareLocalNotes(),"Prepare original")
        let inbox = BetaTaskState(directory:directory.appending(path:"status"))
        let flags = directory.appending(path:"receipts")
        let start = record.item, entry = record.validated!.items[0]
        let oldKey = BetaActionReceipts.Key(note:entry,meeting:start)
        check(inbox.toggle(note:entry,meeting:start,expectedVersion:1),"Complete original task")
        try BetaActionReceipts(directory:flags).record(.calendar,for:oldKey)
        for (from, target) in [("C","A"),("A","B")] {
            record.changes.append(.combineVoice(from:from, into:target))
            record.revision += 1
            check(record.prepareLocalNotes(),"Prepare after merge")
            try history.save(&record)
            let saved = try history.load(record.id)
            let note = saved.validated!.items[0], item = saved.item
            check(note.owner == target && inbox.isCompleted(note:note,meeting:item),"Voice alias retains completion")
            let key = BetaActionReceipts.Key(note:note,meeting:item)
            check(key == oldKey,"Same task across multiple merges")
            check(try BetaActionReceipts(directory:flags).saved(for:key) == [.calendar],"Saved event remains saved")
        }
        record.changes.append(.turnVoice("first","A"))
        record.revision += 1
        check(record.prepareLocalNotes(),"Prepare reassignment")
        let next = record.validated!.items[0]
        check(next.owner == "A" && !inbox.isCompleted(note:next,meeting:record.item),"Reassignment is independent")
        print("PASS · voice merges preserve status and calendar receipts across relaunch and explicit reassignment is independent")
    }

    static func receipts(_ directory:URL) throws {
        let item = meeting()
        let note = hit(item,1,"tomorrow").entry!
        let key = BetaActionReceipts.Key(meetingID:item.id,evidence:note.evidence,title:note.text,due:note.due,
                                         owner:note.owner,namedOwner:note.namedOwner)
        let store = BetaActionReceipts(directory:directory)
        // SwiftUI can retire a row when a deadline moves to another section.
        // No save is implied if its editor disappears without a delegate call.
        func abandonDraft() throws -> UUID {
            var draft = BetaTaskFlow()
            check(draft.begin(.calendar,title:"Discarded",due:nil),"Open a temporary task row")
            let request = draft.active!
            check(try store.reserve(key,request:request),"Reserve its editor")
            return request.id
        }
        let obsolete = try abandonDraft()
        check(!store.isCurrent(key,id:obsolete),"An abandoned row cannot block its task for the entire session")
        var flow = BetaTaskFlow()
        check(flow.begin(.calendar,title:"  Add   chairs ",due:nil) && flow.active?.title == "Add chairs",
              "Clean editor title")
        let first = flow.active!
        check(!flow.begin(.reminder,title:"Duplicate",due:nil) && flow.active?.id == first.id,
              "A rapid second tap cannot replace the active editor")
        check(try store.reserve(key,request:first),"Reserve one editor")
        check(try !store.reserve(key,request:first),"Second editor blocked")
        check(!store.release(key,id:UUID()) && !flow.finish(UUID(),.saved),"Unknown callbacks cannot mark saved")
        check(store.release(key,id:first.id) && flow.finish(first.id,.cancelled) && flow.saved.isEmpty,
              "Cancellation allows another attempt")
        check(flow.begin(.calendar,title:"Add chairs",due:note.due),"Retry after cancellation")
        let second = flow.active!
        check(try store.reserve(key,request:second),"Reserve again")
        check(!flow.finish(first.id,.saved) && !store.release(key,id:first.id) &&
              store.isCurrent(key,id:second.id) && flow.active?.id == second.id,
              "A late save callback from a cancelled editor cannot replace the new attempt")
        check(store.release(key,id:second.id) && flow.finish(second.id,.saved),"One confirmed calendar save")
        try store.record(.calendar,for:key)
        let reopened = BetaActionReceipts(directory:directory)
        check(try reopened.saved(for:key) == [.calendar],"Persist independent destination flags")
        check(!flow.begin(.calendar,title:"Add chairs",due:nil) && flow.active == nil,
              "Repeated taps cannot reopen a confirmed destination")
        let files = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
        if let receipt = files.first(where: { $0.pathExtension == "receipt" }) {
            let saved = try Data(contentsOf:receipt)
            let serialized = String(decoding:saved,as:UTF8.self)
            check(!serialized.contains(note.text) && !serialized.contains(item.id.uuidString) &&
                  !serialized.contains("tomorrow"),"Receipt contains no readable task or meeting metadata")
            let damaged = Data(#"{"invalid":["calendar"]}"#.utf8)
            try damaged.write(to:receipt)
            let protected = BetaActionReceipts(directory:directory)
            check((try? protected.saved(for:key)) == nil && (try? protected.reserve(key,request:second)) == nil,
                  "Malformed receipt cannot enable duplicate saves")
            try saved.write(to:receipt)
        } else { check(false,"A successful save must persist its receipt") }
        check(try !reopened.reserve(key,request:second),"No duplicate calendar after reload")
        check(flow.begin(.reminder,title:"Add chairs",due:nil),"Calendar does not block Reminders")
        let reminder = flow.active!
        check(try reopened.reserve(key,request:reminder),"Reserve reminder")
        check(reopened.remove(item.id) && !reopened.isCurrent(key,id:reminder.id) &&
              !reopened.release(key,id:reminder.id),"Meeting deletion invalidates an in-flight editor")
        check(!BetaTaskFlow.canAskForReminders(nil) && !BetaTaskFlow.canAskForReminders("   ") &&
              BetaTaskFlow.canAskForReminders("Add a reminder"),"Require a purpose string before offering permission")
        var invalid = note
        for suffix in ["?","？","؟"] {
            invalid.text = "Who handles the chairs" + suffix
            check(BetaTaskFlow.ReviewKind(invalid) == .question &&
                  BetaTaskFlow.taskTitle(invalid,meeting:item) == nil,"Open questions cannot become calendar drafts")
        }
        invalid = note
        invalid.category = "open"
        check(BetaTaskFlow.ReviewKind(invalid) == .unassigned &&
              !BetaTaskFlow.isEligible(invalid,meeting:item),"Open item remains unconfirmed")
        invalid = note
        invalid.text = "I'll send https://example.org/private today."
        check(BetaTaskFlow.taskTitle(invalid,meeting:item) == "Meeting follow-up","Avoid sending source links")
        print("PASS · editor lifecycle, independent receipts, deleted rows, questions and privacy guards")
    }

    static func main() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path:"synthetic-tasks-\(UUID())",directoryHint:.isDirectory)
        do {
            defer { try? FileManager.default.removeItem(at:scratch) }
            deadlines()
            schedules()
            try inbox(scratch.appending(path:"state",directoryHint:.isDirectory))
            try edits(scratch.appending(path:"edits",directoryHint:.isDirectory))
            try acceptedRequests(scratch.appending(path:"accepted",directoryHint:.isDirectory))
            try combinedLabels(scratch.appending(path:"merged",directoryHint:.isDirectory))
            try receipts(scratch.appending(path:"receipts",directoryHint:.isDirectory))
        }
        if failures != 0 { exit(1) }
    }
}
