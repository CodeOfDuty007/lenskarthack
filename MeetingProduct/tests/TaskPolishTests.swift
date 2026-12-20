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
            ("Can you please send the invitations?", "Yes, I'll do it.", "Send the invitations"),
            ("Can you check the speakers?", "Leave it to me.", "Check the speakers"),
            ("Will you print the passes?", "Sure, I'll get it sorted.", "Print the passes")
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
            let flags = directory.appending(path:"request-flags")
            try BetaActionReceipts(directory:flags).record(.reminder,for:key)
            for change in [ReviewRecord.Change.combineVoice(from:"B",into:"A"), .turnVoice("answer","A")] {
                let merged = change == .combineVoice(from:"B",into:"A")
                let store = MeetingHistory(directory:directory.appending(path:merged ? "merge" : "assign"),localNotes:true)
                var edited = record
                edited.changes.append(change)
                edited.revision += 1
                check(edited.prepareLocalNotes(),"Prepare accepted request after speaker change")
                try store.save(&edited)
                guard let updated = MeetingSearchIndex(try store.load(record.id)).group?.actions.first,
                      let entry = updated.entry else { check(false,"Lost accepted request"); continue }
                let newKey = BetaActionReceipts.Key(note:entry,meeting:updated.meeting)
                let saved = try BetaActionReceipts(directory:flags).saved(for:newKey)
                check(entry.owner == "A" && updated.turnIDs == ["ask","answer"] && (newKey == key) == merged &&
                      BetaTaskState(directory:status).isCompleted(updated) == merged && saved.contains(.reminder) == merged,
                      "Preserve the respondent’s status on merge and keep a real reassignment independent")
            }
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

    static func mergedClockState(_ directory:URL) throws {
        let storage = MeetingHistory(directory:directory.appending(path:"meetings"),localNotes:true)
        let status = directory.appending(path:"ledger"), flags = directory.appending(path:"flags")
        let first = SummaryEntry(category:"task",text:"I will send the deck by Friday at 4 pm.",
            owner:"A",due:"Friday 4 pm",evidence:[1],review:false)
        let other = SummaryEntry(category:"task",text:"I will send the deck by Friday at 16:00.",
            owner:"A",due:"Friday 16:00",evidence:[2],review:false)
        for mode in ["agree","single","different","mixed-history"] {
            let rows = [ReviewLine(id:"a",start:0,end:3,text:first.text,person:"A"),
                        ReviewLine(id:"b",start:3,end:6,text:other.text,person:"A")]
            var file = ReviewRecord(id:UUID(),date:now,timeZone:"Asia/Kolkata",duration:6,expected:2,
                original:rows,isPartial:false,gaps:[],configuration:"Synthetic",inputRevision:"one",measurements:[])
            check(file.prepareLocalNotes(),"Prepare duplicate clock fixture")
            file.localNotesVersion = 6
            file.summary?.items = [first,other]
            file.summarySources = [["a"],["b"]]
            file.originalNotes = file.summary
            try storage.save(&file)
            let old = file.item, ledger = BetaTaskState(directory:status)
            let saved = BetaActionReceipts(directory:flags)
            if mode != "single" {
                check(ledger.setStatus("in_progress",note:first,meeting:old,expectedVersion:1) &&
                      ledger.toggle(note:first,meeting:old,expectedVersion:2),"Prior completion")
            }
            if mode != "mixed-history" {
                check(ledger.setStatus("in_progress",note:other,meeting:old,expectedVersion:1),"Prior status")
            }
            if mode != "different" {
                check(ledger.toggle(note:other,meeting:old,expectedVersion:mode == "mixed-history" ? 1 : 2),"Second completion")
            }
            try saved.record(.calendar,for:.init(note:first,meeting:old))
            try saved.record(.reminder,for:.init(note:other,meeting:old))
            var migrated = try storage.load(file.id)
            let index = MeetingSearchIndex(migrated)
            guard let group = index.group, let task = group.actions.first?.entry else {
                check(false,"Missing merged commitment"); continue
            }
            let item = index.meeting, current = BetaTaskState(directory:status)
            let key = BetaActionReceipts.Key(note:task,meeting:item)
            let conflict = mode == "different"
            let version = conflict ? 1 : 3
            check(group.actions.count == 1 && task.evidence == [1,2] &&
                  current.state(note:task,meeting:item) == (conflict ? "open":"done",version) &&
                  current.inbox([group]).done == (conflict ? 0:1) && current.canSchedule(key) == conflict,
                  "Explicit old writes must agree before inheriting completion")
            check(try BetaActionReceipts(directory:flags).saved(for:key) == [.calendar,.reminder],
                  "Do not offer a duplicate saved destination")
            check(!current.toggle(note:task,meeting:item,expectedVersion:2) &&
                  current.toggle(note:task,meeting:item,expectedVersion:version),"Write against exact inherited version")
            try storage.save(&migrated)
            let reloaded = try storage.load(file.id)
            let expected = conflict ? "done" : (mode == "mixed-history" ? "open":"in_progress")
            check(BetaTaskState(directory:status).state(note:task,meeting:reloaded.item) == (expected,version+1),
                  "A later explicit edit wins over old status after reload")
            migrated.changes.append(.turnText("b","No, I meant 6 pm."))
            migrated.revision += 1
            check(migrated.prepareLocalNotes(),"Corrected deadline")
            guard let new = MeetingSearchIndex(migrated).group?.actions.first?.entry else {
                check(false,"Missing corrected task"); continue
            }
            let previous = try BetaActionReceipts(directory:flags).saved(for:.init(note:new,meeting:migrated.item))
            check(new.due == "Friday 6 pm" && current.state(note:new,meeting:migrated.item) == ("open",1) &&
                  previous.isEmpty,"A genuinely changed deadline stays independent")
        }
        print("PASS · version 6 simultaneous clock spellings, conflicting edits, stale writes and saved destinations")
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
        ClockOnlyAssertions.checkReplies()
        failures += ClockOnlyAssertions.failures
        ActionAssertions.commitments()
        ActionAssertions.clocks()
        ActionAssertions.cancellations()
        failures += ActionAssertions.failures
        print("Checked \(ActionAssertions.checked) task assertions")
        let scratch = FileManager.default.temporaryDirectory.appending(path:"synthetic-tasks-\(UUID())",directoryHint:.isDirectory)
        do {
            defer { try? FileManager.default.removeItem(at:scratch) }
            deadlines()
            schedules()
            try inbox(scratch.appending(path:"state",directoryHint:.isDirectory))
            try edits(scratch.appending(path:"edits",directoryHint:.isDirectory))
            try acceptedRequests(scratch.appending(path:"accepted",directoryHint:.isDirectory))
            try combinedLabels(scratch.appending(path:"merged",directoryHint:.isDirectory))
            try mergedClockState(scratch.appending(path:"clock-state",directoryHint:.isDirectory))
            try receipts(scratch.appending(path:"receipts",directoryHint:.isDirectory))
        }
        if failures != 0 { exit(1) }
    }
}

@MainActor private enum ActionAssertions {
    typealias Turn = (String,String)
    static let now = ISO8601DateFormatter().date(from:"2026-12-17T04:30:00Z")!
    static let ledger = BetaTaskState(directory:FileManager.default.temporaryDirectory.appending(path:"BuddySyntheticTasks-\(UUID())"))
    static var checked = 0, failures = 0

    static func expect(_ condition:Bool,_ message:String,line:Int = #line) {
        checked += 1
        if !condition { print("FAIL \(line) · \(message)"); failures += 1 }
    }

    static func result(_ turns:[Turn]) -> (actions:[MeetingSearchHit], review:[MeetingSearchHit], notes:[SummaryEntry]) {
        var rows = [ReviewLine]()
        for (i,turn) in turns.enumerated() {
            rows.append(ReviewLine(id:"row-\(i+1)",start:Double(i*5),end:Double(i*5+4),text:turn.1,person:turn.0))
        }
        var file = ReviewRecord(id:UUID(),date:now,timeZone:"Asia/Kolkata",duration:Double(rows.count)*5,
            expected:2,original:rows,isPartial:false,gaps:[],configuration:"synthetic",
            inputRevision:"fictional",measurements:[],knownSpeakerIDs:["A","B"])
        expect(file.prepareLocalNotes(),"Local extraction")
        let checked = file.validated.flatMap { LocalBrief.validated($0,against:ReviewLine.turns(rows)) }
        expect(checked != nil,"New extraction must validate on replay")
        let index = MeetingSearchIndex(file)
        let groups = index.group.map { [$0] } ?? []
        let proposals = index.suggestions.isEmpty ? [] : [MeetingActionGroup(meeting:index.meeting,actions:index.suggestions)]
        let inbox = ledger.inbox(groups,suggestions:proposals,now:now)
        let actions = inbox.sections(filter:.active,byDate:true).flatMap(\.rows)
        let review = inbox.sections(filter:.review,byDate:true).flatMap(\.rows)
        expect(actions.count == (index.group?.actions.count ?? 0),"No hidden or duplicate task")
        expect(review == index.suggestions,"Review list and source index agree")
        return (actions,review,checked?.items ?? [])
    }

    static func commitments() {
        for line in [
            "Mira says, “I will send the invitations tomorrow.”",
            "Mira said, “I'm going to send the invitations tomorrow.”",
            "Mira said, “I promise to send the invitations tomorrow.”",
            "The email reads: “I will send the invitations tomorrow.”",
            "Mira texted: 'I will send the invitations tomorrow.'",
            "Mira says, “I will send the invitations tomorrow and I will print the flyers.”",
            "“I will send the invitations tomorrow,” she said.",
            "I will never send the invitations tomorrow.",
            "I’ll never send the invitations tomorrow.",
            "I will no longer send the invitations tomorrow."
        ] {
            let test = result([("A",line)])
            expect(test.actions.isEmpty && test.notes.allSatisfy { $0.owner == nil && $0.due == nil },line)
        }
        let first:Turn = ("A","I will share the notes tomorrow.")
        for refusal in ["I will never share the notes tomorrow.","I can no longer share the notes.",
                        "I will no longer share the notes.","I am not going to share the notes tomorrow."] {
            let withdrawn = result([first,("A",refusal)])
            expect(withdrawn.actions.isEmpty && withdrawn.notes.contains { $0.category == "dropped" && $0.evidence == [1,2] },refusal)
            let other = result([first,("B",refusal)])
            expect(other.actions.count == 1 && other.actions[0].entry?.owner == "A","No cross-owner withdrawal")
        }
        let unrelated = result([first,("A","I will never share the seating chart.")])
        expect(unrelated.actions.count == 1 && unrelated.actions.first?.turnIDs == ["row-1"],"No cross-object withdrawal")
        for line in ["I am going to send the invitations by Friday.","I promise to send the invitations by Friday.",
                     "I will check what Mira says about the invitations tomorrow.",
                     "I will send the invitations that Mira emailed yesterday by Friday."] {
            let kept = result([("A",line)])
            expect(kept.actions.count == 1 && kept.actions[0].entry?.owner == "A",line)
        }
        print("Checked attribution and withdrawals")
    }

    static func clocks() {
        for line in [
            "I will send the invitations by Friday at 4 pm or 6 pm.",
            "I will send the invitations tomorrow at 4 pm or at 6 pm.",
            "I will send the invitations Friday at 4 pm, actually 6 pm.",
            "I will send the invitations by 4 pm or 6 pm on Friday.",
            "I will send the invitations on Friday at 4 pm UTC.",
            "I will send the invitations on Friday at 4 pm EST.",
            "I will send the invitations tomorrow at 9 am New York time.",
            "I will email the budget today at noon or midnight.",
            "Mira will send the invitations by Friday at 6 pm or 7 pm."
        ] {
            let test = result([("A",line)])
            guard let hit = test.review.first, let note = hit.entry else { expect(false,line); continue }
            expect(test.actions.isEmpty && test.review.count == 1 && note.review && note.dateNeedsReview == true &&
                   note.due == nil && hit.dueDate == nil && BetaTaskFlow.taskTitle(note,meeting:hit.meeting) == nil,line)
            expect(BetaTaskFlow.Suggestion(note:note,meeting:hit.meeting).schedule == .unscheduled,line)
        }
        let other = result([("A","I will send the invitations by Friday at 4 pm or 6 pm and I will check the seating chart on Monday at 6 pm.")])
        expect(other.actions.count == 1 && other.actions[0].entry?.due == "Monday 6 pm" && other.review.count == 1,
               "A different promise in the same turn keeps its own clock")
        let direct = result([("A","I will send the invitations on Friday at 4 pm and print 6 copies.")])
        expect(direct.actions.count == 1 && direct.actions[0].entry?.due == "Friday 4 pm","Quantity is not an alternative hour")
        print("Checked alternate and explicitly zoned times")
    }

    static func cancellations() {
        let first:Turn = ("A","I will send the dinner menu tomorrow.")
        for instruction in ["Cancel the menu.","Cancel dinner.","Cancel the dinner menu.",
                            "The dinner menu is cancelled.","Cancel sending the dinner menu.",
                            "Cancel that dinner menu, please.","Cancel the previous menu."] {
            let test = result([first,("B",instruction)])
            expect(test.actions.isEmpty && test.notes.contains { $0.category == "dropped" && $0.evidence == [1,2] },instruction)
        }
        for instruction in ["Cancel the dinner reservations.","The dinner reservation is cancelled.",
                            "Cancel the lunch menu.","Don't cancel the menu.","Can we cancel the menu?"] {
            let test = result([first,("B",instruction)])
            expect(test.actions.count == 1 && test.actions.first?.turnIDs == ["row-1"] &&
                   test.actions.first?.entry?.due == "tomorrow",instruction)
        }
        let two:Turn = ("B","I will book the dinner reservations on Monday.")
        let specific = result([first,two,("B","Cancel the dinner reservations.")])
        expect(specific.actions.count == 1 && specific.actions.first?.turnIDs == ["row-1"],"Only the named item is dropped")
        let ambiguous = result([first,two,("B","Cancel dinner.")])
        expect(ambiguous.actions.count == 2,"Do not remove two promises on one ambiguous cue")
        let similar = result([("A","I will deliver the product demo by Friday."),("B","Cancel the product brochure.")])
        expect(similar.actions.count == 1 && similar.actions[0].turnIDs == ["row-1"],"Keep the demo")
        print("Checked cancellation scope and shortened objects")
    }
}

@MainActor private enum ClockOnlyAssertions {
    typealias Turn = (String,String)
    static let now = ISO8601DateFormatter().date(from:"2026-12-17T04:30:00Z")!
    static let ledger = BetaTaskState(directory:FileManager.default.temporaryDirectory.appending(path:"library27-fake-\(UUID())"))
    static var checked = 0, failures = 0

    static func expect(_ condition:Bool,_ message:String,line:Int = #line) {
        checked += 1
        if !condition { print("FAIL \(line) · \(message)"); failures += 1 }
    }

    static func result(_ turns:[Turn]) -> (actions:[MeetingSearchHit], review:[MeetingSearchHit], notes:[SummaryEntry]) {
        var rows = [ReviewLine]()
        for (i,turn) in turns.enumerated() {
            rows.append(ReviewLine(id:"row-\(i+1)",start:Double(i*5),end:Double(i*5+4),text:turn.1,person:turn.0 == "!" || turn.0 == "~" ? "A" : turn.0,
                                   overlap:turn.0 == "~",uncertainWords:turn.0 == "!"))
        }
        var file = ReviewRecord(id:UUID(),date:now,timeZone:"Asia/Kolkata",duration:Double(rows.count)*5,
            expected:2,original:rows,isPartial:false,gaps:[],configuration:"synthetic",
            inputRevision:"fictional",measurements:[],knownSpeakerIDs:["A","B"])
        expect(file.prepareLocalNotes(),"Local extraction")
        let checked = file.validated.flatMap { LocalBrief.validated($0,against:ReviewLine.turns(rows)) }
        expect(checked != nil,"New extraction must validate on replay")
        let index = MeetingSearchIndex(file)
        let groups = index.group.map { [$0] } ?? []
        let proposals = index.suggestions.isEmpty ? [] : [MeetingActionGroup(meeting:index.meeting,actions:index.suggestions)]
        let inbox = ledger.inbox(groups,suggestions:proposals,now:now)
        let actions = inbox.sections(filter:.active,byDate:true).flatMap(\.rows)
        let review = inbox.sections(filter:.review,byDate:true).flatMap(\.rows)
        expect(actions.count == (index.group?.actions.count ?? 0),"No hidden or duplicate task")
        expect(review.count == index.suggestions.count && Set(review.map(\.id)) == Set(index.suggestions.map(\.id)),"Review list and source index agree")
        return (actions,review,checked?.items ?? [])
    }

    static let first = "I will send the deck by Friday at 4 pm."
    static let correction = "Actually make that 6 pm."
    static let second = "I will check the order on Monday at 5 pm."
    static let followup = "I will send the deck to the editor on Monday."

    static func corrected(_ turns:[Turn], time:String, hour:Int, minute:Int = 0) {
        let test = result(turns)
        let label = turns.last!.1
        let evidence = (1...turns.count).map { $0 }
        guard test.actions.count == 1, test.review.isEmpty, let hit = test.actions.first, let note = hit.entry else {
            expect(false,"Need one active item for \(label)")
            return
        }
        expect(note.owner == "A" && note.due == "Friday " + time && note.evidence == evidence, label)
        expect(hit.turnIDs == evidence.map { "row-\($0)" } && !note.text.contains("4 pm"),label)
        expect(BetaTaskFlow.taskTitle(note,meeting:hit.meeting) == "Send the deck",label)
        let schedule = BetaTaskFlow.Suggestion(note:note,meeting:hit.meeting)
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone(identifier:"Asia/Kolkata")!
        let expected = calendar.date(from:DateComponents(year:2026,month:12,day:18,hour:hour,minute:minute))!
        expect(hit.dueDate == expected && schedule.schedule == .timed && schedule.start == expected,label)
        expect(schedule.eventRange(in:TimeZone(identifier:"America/New_York")!)?.start == expected,label)
        let reminder = schedule.schedule.components(for:expected,zone:schedule.zone)
        expect(reminder?.date == expected && reminder?.hour == hour && reminder?.minute == minute,label)
    }

    static func uncertain(_ turns:[Turn], count:Int = 1) {
        let test = result(turns)
        let label = turns.last!.1
        expect(test.actions.isEmpty && test.review.count == count,label)
        for hit in test.review {
            guard let note = hit.entry else { expect(false,label); continue }
            expect(note.review && note.due == nil && note.dateNeedsReview == true && hit.dueDate == nil,label)
            expect(note.evidence.last == turns.count && !note.text.contains("4 pm") && !note.text.contains("5 pm"),label)
            expect(BetaTaskFlow.taskTitle(note,meeting:hit.meeting) == nil &&
                   BetaTaskFlow.Suggestion(note:note,meeting:hit.meeting).schedule == .unscheduled,label)
        }
    }

    static let firstRow: Turn = ("A",first)
    static let six: Turn = ("A","I will send the deck by Friday at 6 pm.")

    static func shortCorrections() {
        for phrase in ["I meant 6 pm.","No, I meant 6 pm.","No I meant 6 pm.",
                       "Actually, I meant 6 pm.","Nahi, I meant 6 pm.","नहीं, I meant 6 pm."] {
            corrected([firstRow,("A",phrase)],time:"6 pm",hour:18)
        }
        for phrase in ["I meant 6 pm.","No, I meant 6 pm."] {
            corrected([("A",first+" "+phrase)],time:"6 pm",hour:18)
            corrected([("A",String(first.dropLast())+", "+phrase)],time:"6 pm",hour:18)
        }
        corrected([firstRow,("A","I meant 18:30.")],time:"18:30",hour:18,minute:30)
        corrected([firstRow,("A","I meant six pm.")],time:"at six pm",hour:18)
        corrected([firstRow,("A","I meant 6 pm."),("A","No, I meant 7 pm.")],time:"7 pm",hour:19)
        for source in ["Main deck Friday ko 4 pm tak bhejunga.","Main deck Friday shaam 4 baje tak bhejunga.",
                       "मैं शुक्रवार शाम चार बजे तक स्लाइड भेज दूँगा।"] {
            let test = result([("A",source),("A","I meant 6 pm.")])
            let task = test.actions.first
            let exact = ISO8601DateFormatter().date(from:"2026-12-18T12:30:00Z")
            expect(test.actions.count == 1 && task?.dueDate == exact && task?.entry?.owner == "A",source)
            expect(task?.turnIDs == ["row-1","row-2"] && task?.entry?.due?.hasSuffix("6 pm") == true,source)
        }
        for phrase in ["I meant 6.","I meant 6:30.","No, I meant maybe 6 pm.","I meant 6 pm UTC.",
                       "I meant 6 pm or 7 pm.","I meant 6 pm if possible.","I meant 6 pm New York time."] {
            uncertain([firstRow,("A",phrase)])
        }
        for actor in ["B","?","!","~"] {
            let turns = [firstRow,(actor,"No, I meant 6 pm.")]
            uncertain(turns)
            expect(result(turns).review.first?.entry?.owner == nil,"Do not assign ownership to \(actor)")
        }
        for phrase in ["I meant 6 pm for the call.","I meant the meeting at 6 pm.","I meant 6 pm meeting time.",
                       "Mira said I meant 6 pm.","I meant 6 pm?","Did you mean 6 pm?","I meant 6 copies.",
                       "I meant 4 pm.","The call is at 5 pm. I meant 6 pm."] {
            let test = result([firstRow,("A",phrase)])
            expect(test.actions.count == 1 && test.actions.first?.entry?.due == "Friday 4 pm" &&
                   test.actions.first?.turnIDs == ["row-1"],phrase)
        }
        for phrase in ["I will send the deck after the client call on Friday at 4 pm.",
                       "I will send the deck for the investor call on Friday at 4 pm."] {
            let test = result([("A",phrase),("A","I meant 6 pm.")])
            expect(test.actions.first?.entry?.due == "Friday 4 pm" && test.actions.first?.turnIDs == ["row-1"],
                   "Do not infer a delivery deadline from a call time")
        }
        let cancelled = result([firstRow,("A","I meant 6 pm."),("B","Cancel the deck.")])
        expect(cancelled.actions.isEmpty && cancelled.notes.contains { $0.category == "dropped" && $0.evidence == [1,2,3] },
               "A correction must not prevent cancellation")
        print("PASS · clock corrections and appointment boundaries")
    }

    static func conflicts() {
        uncertain([firstRow,six])
        uncertain([("A",first+" "+six.1)])
        uncertain([firstRow,("A","Actually make that 6 pm."),firstRow])
        uncertain([firstRow,("A","No, I meant 6 pm."),firstRow])
        uncertain([("A","Main deck Friday shaam 4 baje tak bhejunga."),
                   ("A","Main deck Friday shaam 6 baje tak bhejunga.")])
        uncertain([("A","मैं शुक्रवार शाम चार बजे तक स्लाइड भेज दूँगा।"),
                   ("A","मैं शुक्रवार शाम छह बजे तक स्लाइड भेज दूँगा।")])
        let disputed = result([firstRow,six])
        expect(disputed.review.first?.entry?.owner == "A" && disputed.review.first?.turnIDs == ["row-1","row-2"],
               "The time is disputed. The original owner and both sources remain known.")
        for clock in ["16:00","4:00 pm","four pm"] {
            let test = result([firstRow,("A","I will send the deck by Friday at \(clock).")])
            expect(test.actions.count == 1 && test.review.isEmpty && test.actions.first?.entry?.due == "Friday 4 pm" &&
                   test.actions.first?.turnIDs == ["row-1","row-2"],"One equivalent clock \(clock)")
        }
        for phrase in ["I will send the deck again by Friday at 6 pm.","I will send another deck by Friday at 6 pm.",
                       "I will send the deck by Monday at 6 pm.","I will check the deck by Friday at 6 pm.",
                       "I will send the deck to B by Friday at 6 pm.","I will send the second deck by Friday at 6 pm.",
                       "I will send your deck by Friday at 6 pm.","I will send the deck to Mira by Friday at 6 pm."] {
            let test = result([firstRow,("A",phrase)])
            expect(test.actions.count == 2 && test.review.isEmpty,phrase)
        }
        for action in ["call Mira on","attend the meeting on","run the session on","schedule the meeting for"] {
            let test = result([("A","I will \(action) Friday at 4 pm."),("A","I will \(action) Friday at 6 pm.")])
            expect(test.actions.count == 2 && test.review.isEmpty,action)
        }
        let different = result([firstRow,("B",six.1)])
        expect(different.actions.count == 2 && Set(different.actions.compactMap { $0.entry?.owner }) == ["A","B"],
               "Two speakers may independently make the same promise")
        let fresh = result([firstRow,("B","Cancel the deck."),six])
        expect(fresh.actions.count == 1 && fresh.actions.first?.turnIDs == ["row-3"],"A later fresh promise survives")
        for refusal in [("A","I will never send the deck."),("B","Cancel the deck.")] {
            let test = result([firstRow,six,refusal])
            expect(test.actions.isEmpty && test.review.isEmpty && test.notes.contains {
                $0.category == "dropped" && $0.evidence == [1,2,3]
            },"One cancellation retires the disputed delivery")
        }
        print("PASS · conflicting deliveries, equivalent times, repeat work and cancellations")
    }

    static func clarification() {
        let seven:Turn = ("A","I will send the deck by Friday at 7 pm.")
        for phrase in ["I meant 7 pm.","No, I meant 7 pm.","Actually make that 7 pm."] {
            corrected([firstRow,six,("A",phrase)],time:"7 pm",hour:19)
        }
        corrected([("A",first+" "+six.1+" No, I meant 7 pm.")],time:"7 pm",hour:19)
        corrected([firstRow,six,seven,("A","I meant 8 pm.")],time:"8 pm",hour:20)
        for voice in ["B","~","!"] { uncertain([firstRow,six,(voice,"I meant 7 pm.")]) }
        uncertain([firstRow,six,("A","I meant 7 pm UTC.")])
        uncertain([firstRow,six,("A","I meant 7 pm or 8 pm.")])
        uncertain([firstRow,six,seven])
        uncertain([firstRow,six,six])
        let interrupted = result([firstRow,six,("A","The studio opens at 4 pm."),("A","I meant 6 pm.")])
        expect(interrupted.actions.isEmpty && interrupted.review.first?.turnIDs == ["row-1","row-2"],
               "Do not inherit a day across another statement")
        let again = result([firstRow,("A","I meant 6 pm."),("A","I will send the deck again by Friday at 6 pm.")])
        expect(again.actions.count == 2 && again.actions.contains { $0.turnIDs == ["row-3"] },
               "An explicit repeat remains distinct at the same clock")
        let withdrawn = result([firstRow,six,seven,("B","Cancel the deck.")])
        expect(withdrawn.actions.isEmpty && withdrawn.review.isEmpty &&
               withdrawn.notes.contains { $0.category == "dropped" && $0.evidence == [1,2,3,4] },
               "One cancellation retires a sequence of conflicting statements")
        print("PASS · immediate clarification and retained uncertainty")
    }

    static func spokenHours() {
        let zone = "Asia/Kolkata"
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone(identifier:zone)!
        for (index,word) in ["one","two","three","four","five","six","seven","eight","nine","ten","eleven","twelve"].enumerated() {
            for marker in ["am","pm"] {
                let spoken = "I will send the deck by Friday at \(word) \(marker)."
                let digits = "I will send the deck by Friday at \(index+1) \(marker)."
                let hour = (index+1)%12 + (marker == "pm" ? 12 : 0)
                let instant = calendar.date(from:DateComponents(year:2026,month:12,day:18,hour:hour,minute:0))!
                for sequence in [[spoken],[spoken,digits],[digits,spoken]] {
                    let rows = result(sequence.map { ("A",$0) })
                    guard rows.actions.count == 1, rows.review.isEmpty, let hit = rows.actions.first,let note = hit.entry else {
                        expect(false,sequence.description)
                        continue
                    }
                    expect(hit.dueDate == instant && hit.turnIDs.count == sequence.count,sequence.description)
                    let schedule = BetaTaskFlow.Suggestion(note:note,meeting:hit.meeting)
                    expect(schedule.schedule == .timed && schedule.start == instant,spoken)
                    expect(schedule.schedule.components(for:instant,zone:schedule.zone)?.hour == hour,spoken)
                    if sequence.first == spoken {
                        expect(note.due == "Friday at \(word) \(marker).","Preserve stated wording \(spoken)")
                    }
                }
            }
        }
        func precision(_ due:String,_ review:Bool = false) -> MeetingDue.Precision {
            let note = SummaryEntry(category:"task",text:"I will send the deck.",owner:"A",due:due,evidence:[1],review:review)
            return MeetingDue.precision(for:note,anchor:now,timeZone:zone)
        }
        for invalid in ["Friday at four pm..","Friday at 13 pm.","Friday at 4 pm. UTC",
                        "Friday at four am. or pm.","Friday at 4 5","Friday at 4:70 pm."] {
            expect(precision(invalid) == .unknown,invalid)
        }
        expect(precision("Friday at four pm.",true) == .unknown,"A review item has no confirmed clock")
        expect(precision("Friday at four") == precision("Friday"),"A bare hour stays date-only")
        expect(precision("Friday at four p.m.") == precision("Friday at four pm."),"Traditional abbreviations")
    }

    static func checkReplies() {
        shortCorrections()
        conflicts()
        clarification()
        spokenHours()
        for separator in [" ",", "," — ","; "] {
            corrected([("A",String(first.dropLast())+separator+"actually make that 6 pm.")],time:"6 pm",hour:18)
        }
        corrected([("A","I will send the deck by Friday at four pm actually make that six pm.")],time:"at six pm",hour:18)
        corrected([("A","I will send the deck by Friday at 16:00 actually make that 18:00.")],time:"18:00",hour:18)
        for tail in ["6 pm UTC.","6 pm or 7 pm.","6 pm if possible.","maybe 6 pm."] {
            uncertain([("A","I will send the deck by Friday at 4 pm actually make that "+tail)])
        }
        for prefix in ["Mira said I will","I will never","I will not","If approved I will"] {
            let line = prefix + " send the deck by Friday at 4 pm actually make that 6 pm."
            let withheld = result([("A",line)])
            expect(withheld.actions.isEmpty && withheld.notes.first?.text == line,"Preserve disputed text for review")
        }
        corrected([("A",first+" "+correction)],time:"6 pm",hour:18)
        for (s,time,h,m) in [(correction,"6 pm",18,0),("Actually, make that 6:35 pm.","6:35 pm",18,35),
                              ("Make that 6 p.m.","6 pm",18,0),("Make that 18:00.","18:00",18,0),
                              ("Make that six pm.","at six pm",18,0),
                              ("Correction: 06:15.","06:15",6,15),("Actually, 6 am.","6 am",6,0),
                              ("Change it to noon.","noon",12,0),("Move it to midnight.","midnight",0,0)] {
            corrected([("A",first),("A",s)],time:time,hour:h,minute:m)
        }
        corrected([("A",first),("A",correction),("A","Make that 7 pm.")],time:"7 pm",hour:19)
        corrected([("A",first+" "+correction),("A","Make that 7 pm.")],time:"7 pm",hour:19)
        corrected([("A","I will send the deck at 4 pm on Friday."),("A",correction)],time:"6 pm",hour:18)
        corrected([("A","I will send the deck by Friday at four pm."),("A",correction)],time:"6 pm",hour:18)
        for who in ["B","?","~","!"] {
            let turns = [("A",first),(who,correction)]
            uncertain(turns)
            expect(result(turns).review.first?.entry?.owner == nil,"No owner inferred from conflict \(who)")
        }
        for s in ["Actually make that 6 pm UTC.","Actually make that 6 pm UTC+05:30.",
                  "Actually make that 6 pm New York time.","Actually make that 6 or 7 pm.",
                  "Actually make that 6 pm or 7 pm.","Actually make that 6:15.",
                  "Actually make that 6.","Actually, maybe 6 pm.","Maybe make that 6 pm.",
                  "Actually make that 6 pm, I think.","Actually make that 6 pm if possible."] {
            uncertain([("A",first),("A",s)])
        }
        uncertain([("A",first+" "+second+" "+correction)],count:2)
        uncertain([("A",first+" "+second),("A",correction)],count:2)
        uncertain([("A",first),("A",second),("A",correction)],count:2)
        uncertain([("A","I will send the deck by Friday at 4 pm for the 7 pm review."),("A",correction)])
        for s in ["4 pm confirmed.","Actually, 4 pm confirmed.","Actually 4 pm works.","6 pm.",
                  "Actually make that 6 pm?","Should we make that 6 pm?","Actually make that 4 pm."] {
            let test = result([("A",first),("A",s),("A",followup)])
            expect(test.actions.count == 2 && test.actions.contains { $0.turnIDs == ["row-1"] && $0.entry?.due == "Friday 4 pm" },s)
            expect(test.actions.contains { $0.turnIDs == ["row-3"] && $0.entry?.due == "Monday" },s)
        }
        let related = result([("A",first),("A",correction),("A",followup)])
        expect(related.actions.count == 2 && related.actions.contains { $0.turnIDs == ["row-1","row-2"] && $0.entry?.due == "Friday 6 pm" },
               "A later related promise cannot absorb the correction")
        expect(related.actions.contains { $0.turnIDs == ["row-3"] && $0.entry?.due == "Monday" },"No evidence drift")
        let stale = result([("A",first),("A","The studio opens at 8 pm."),("A",correction)])
        expect(stale.actions.first?.entry?.due == "Friday 4 pm" && stale.actions.first?.turnIDs == ["row-1"],
               "Do not reach back over unrelated speech")
        let dayOnly = result([("A","I will send the deck by Friday."),("A",correction)])
        expect(dayOnly.actions.first?.entry?.due == "Friday" && dayOnly.actions.first?.turnIDs == ["row-1"],
               "The original commitment did not specify a clock")
        let cancelled = result([("A",first),("A",correction),("B","Cancel the deck.")])
        expect(cancelled.actions.isEmpty && cancelled.notes.contains { $0.category == "dropped" && $0.evidence == [1,2,3] },
               "Post-correction cancellation retains all evidence")
        print("Clock-only checks \(checked). Failures \(failures).")

    }
}
