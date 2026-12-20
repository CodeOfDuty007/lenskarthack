import Foundation

// Native Mac host, using the sources listed in TaskPolishTests.swift and this
// file as the only test entry point. Each launch below is a separate process.
// Only synthetic history, task state and saved-destination flags are created.
@main @MainActor enum TaskPolishDatesTests {
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        guard condition else { print("FAIL at line \(line) · \(message)"); exit(1) }
    }
    static func instant(_ iso:String) -> Date { ISO8601DateFormatter().date(from:iso)! }
    static let anchor = instant("2026-12-19T04:30:00Z") // Saturday, 10 am IST

    static func record(_ phrase:String, _ index:Int) -> ReviewRecord {
        let id = UUID(uuidString:String(format:"00000000-0000-4000-8000-%012d",index))!
        let row = ReviewLine(id:"a",start:0,end:10,text:"मैं \(phrase) तक रिपोर्ट भेज दूँगा।",person:"A")
        var value = ReviewRecord(id:id,date:anchor,timeZone:"Asia/Kolkata",duration:10,expected:1,
            original:[row],isPartial:false,gaps:[],configuration:"Fixture",inputRevision:"v1",measurements:[])
        check(value.prepareLocalNotes() && value.summary?.items.count == 1,phrase)
        return value
    }

    static func key(_ note:SummaryEntry, _ meeting:MeetingListItem) -> BetaActionReceipts.Key {
        .init(meetingID:meeting.id,evidence:note.evidence,title:note.text,due:note.due,
              owner:note.owner,namedOwner:note.namedOwner)
    }

    static func clocks() {
        let fixtures: [(String,Int,Int)] = [
            ("शुक्रवार सुबह दस बजे",10,0), ("शुक्रवार दोपहर १२ बजे",12,0),
            ("Friday dopahar barah baje",12,0), ("शुक्रवार दोपहर साढ़े बारह बजे",12,30),
            ("शुक्रवार शाम पाँच बजे",17,0), ("शुक्रवार को शाम ०५:३० बजे",17,30),
            ("शुक्रवार शाम ५:३०",17,30), ("Friday shaam saade paanch baje",17,30),
            ("Friday ko subah 7:05 baje",7,5), ("शुक्रवार रात नौ बजे",21,0), ("Friday at 3 pm",15,0),
            ("Friday shaam 5:30 pm",17,30), ("Friday shaam 5:30pm",17,30)
        ]
        for (phrase,hour,minute) in fixtures {
            let value = record(phrase,0)
            let hit = MeetingSearchIndex(value).group!.actions[0]
            var raw = hit.entry!
            raw.due = phrase
            let expected = instant("2026-12-24T18:30:00Z").addingTimeInterval(Double(hour*3600+minute*60))
            check(hit.dueDate == expected,phrase)
            for note in [hit.entry!,raw] {
                let event = BetaTaskFlow.Suggestion(note:note,meeting:hit.meeting)
                check(event.schedule == .timed && event.start == expected,phrase)
                let reminder = event.schedule.components(for:expected,zone:event.zone)
                check(reminder?.hour == hour && reminder?.minute == minute && reminder?.date == expected,phrase)
                let after = BetaTaskDeadline(note:note,meeting:hit.meeting,now:expected.addingTimeInterval(1))
                check(after.late,phrase)
            }
        }
        for phrase in ["Friday raat do baje","शुक्रवार रात बारह बजे","शुक्रवार रात २ बजे",
                       "शुक्रवार पाँच बजे","Friday shaam 5:90 baje","Friday at ten",
                       "शुक्रवार शाम 5:30 am","Friday ko shaam 5:30 AM","शुक्रवार शाम 5:30:55 बजे"] {
            let value = record(phrase,0)
            let hit = MeetingSearchIndex(value).group!.actions[0]
            let event = BetaTaskFlow.Suggestion(note:hit.entry!,meeting:hit.meeting)
            check(event.schedule == .day && event.start == instant("2026-12-24T18:30:00Z"),phrase)
            check(event.schedule.components(for:event.start!,zone:event.zone)?.hour == nil,phrase)
        }
        for phrase in ["कल शाम साढ़े पाँच बजे","अगले शुक्रवार शाम ५:३० बजे","kal shaam 5:30 baje"] {
            let value = record(phrase,0)
            let note = value.validated!.items[0]
            check(note.review && MeetingSearchIndex(value).group == nil,phrase)
            check(BetaTaskFlow.Suggestion(note:note,meeting:value.item).schedule == .unscheduled,phrase)
        }
        print("PASS · qualified clocks, uncertain days and bare hours")
    }

    static func launch(_ phase:String, root:URL) throws {
        let history = MeetingHistory(directory:root.appending(path:"meetings"),localNotes:true)
        let tasks = BetaTaskState(directory:root.appending(path:"tasks"))
        let saved = BetaActionReceipts(directory:root.appending(path:"receipts"))
        let cases = [
            ("शुक्रवार रात दो बजे","शुक्रवार 2 pm"), ("Friday ko raat do baje","Friday 2 pm"),
            ("शुक्रवार शाम ५:३० बजे","शुक्रवार शाम"), ("शुक्रवार शाम साढ़े पाँच बजे","शुक्रवार शाम"),
            ("Friday ko shaam 5:30 baje","Friday ko shaam"), ("शुक्रवार दोपहर बारह बजे","शुक्रवार दोपहर बारह बजे"),
            ("शुक्रवार, रात दो बजे","शुक्रवार 2 pm"), ("Friday, shaam 5:30 baje","Friday shaam"),
            ("शुक्रवार, शाम साढ़े पाँच बजे","शुक्रवार शाम"), ("Friday at shaam 5:30 baje","Friday shaam")
        ]
        for (i,pair) in cases.enumerated() {
            let (phrase,prior) = pair
            var value = record(phrase,i)
            if phase == "seed" {
                // Simulate the original saved date on a build with the new
                // parser. A separate baseline build checks the same fixture.
                #if TASK_DATE_BASELINE
                check(value.summary?.items[0].due == prior,phrase)
                #else
                value.summary?.items[0].due = prior
                #endif
                value.originalNotes = value.summary
                try history.save(&value)
                let note = value.summary!.items[0]
                check(tasks.setStatus("in_progress",note:note,meeting:value.item,expectedVersion:1),phrase)
                try saved.record(.calendar,for:key(note,value.item))
                continue
            }
            let loaded = try history.load(value.id)
            let group = MeetingSearchIndex(loaded).group!
            let note = group.actions[0].entry!, item = group.meeting
            let expected = phrase.replacingOccurrences(of:",",with:"").replacingOccurrences(of:" at ",with:" ")
            check(note.due == expected && note.evidence == [1],phrase)
            let id = key(note,item)
            let receipts = try saved.saved(for:id)
            let state = tasks.state(note:note,meeting:item)
            let inbox = tasks.inbox([group],now:anchor)
            for target in receipts {
                let request = BetaTaskFlow.Request(target:target,title:"Fixture",due:nil,suggestion:.init())
                check(try !saved.reserve(id,request:request),"Duplicate offer · " + phrase)
            }
            switch phase {
            case "finish":
                check(state == ("in_progress",2) && receipts == [.calendar],phrase)
                check(inbox.active == 1 && inbox.done == 0,phrase)
                try saved.record(.reminder,for:id)
                check(tasks.toggle(note:note,meeting:item,expectedVersion:2),phrase)
            case "reopen":
                check(state == ("done",3) && receipts == [.calendar,.reminder],phrase)
                check(!tasks.canSchedule(id) && inbox.active == 0 && inbox.done == 1,phrase)
                check(!tasks.toggle(note:note,meeting:item,expectedVersion:2),phrase)
                check(tasks.toggle(note:note,meeting:item,expectedVersion:3),phrase)
            case "verify":
                check(state == ("in_progress",4) && receipts == [.calendar,.reminder],phrase)
                check(tasks.canSchedule(id) && inbox.active == 1 && inbox.done == 0,phrase)
                let edit = record("शुक्रवार शाम ५:४५ बजे",i).validated!.items[0]
                check(tasks.state(note:edit,meeting:item) == ("open",1),phrase)
                check(try saved.saved(for:key(edit,item)).isEmpty,"A changed time must have its own key")
            default: exit(2)
            }
        }
        print("PASS · \(phase) · \(cases.count) synthetic meetings · \(TimeZone.current.identifier)")
    }

    static func main() throws {
        if CommandLine.arguments.count == 3 {
            try launch(CommandLine.arguments[1],root:URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        clocks()
        CalendarClockRegressions.run()
        let root = FileManager.default.temporaryDirectory.appending(path:"TaskPolish-\(UUID())")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        for (index,phase) in ["seed","finish","reopen","verify"].enumerated() {
            let run = Process()
            run.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
            run.arguments = [phase,root.path]
            var environment = ProcessInfo.processInfo.environment
            environment["TZ"] = index.isMultiple(of:2) ? "Asia/Kolkata" : "America/Los_Angeles"
            run.environment = environment
            try run.run()
            run.waitUntilExit()
            check(run.terminationStatus == 0,phase)
        }
    }
}

@MainActor private enum CalendarClockRegressions {
    static func run() {
        func instant(_ text:String) -> Date { ISO8601DateFormatter().date(from:text)! }
        func check(_ civil:String, in name:String, exact utc:String?, repeated:[String] = [],
                   line:UInt = #line) {
            let zone = TimeZone(identifier:name)!
            let meeting = MeetingListItem(id:UUID(),date:instant("2026-01-01T00:00:00Z"),
                duration:60,title:"Sample",isPartial:false,timeZone:name)
            let note = SummaryEntry(category:"task",text:"I will send the map.",owner:"A",
                                    due:civil,evidence:[1],review:false)
            let result = MeetingDue.precision(for:note,anchor:meeting.date,timeZone:name)
            let event = BetaTaskFlow.Suggestion(note:note,meeting:meeting)
            let away = TimeZone(identifier:"Pacific/Honolulu")!
            if let utc {
                let date = instant(utc)
                precondition(result == .clock(date), civil, line:line)
                precondition(event.eventRange(in:away)?.start == date, civil, line:line)
                precondition(event.eventRange(in:away)?.end == date.addingTimeInterval(1800), civil, line:line)
                let reminder = BetaTaskFlow.Schedule.timed.components(for:date.addingTimeInterval(15),zone:zone)
                precondition(reminder?.date == date && reminder?.timeZone == zone, civil, line:line)
                return
            }
            precondition(result == .unknown && event.schedule == .unscheduled, civil, line:line)
            for text in repeated {
                let date = instant(text)
                let personal = ReviewRecord.PersonalTask(id:UUID(),title:"Check map",turnIDs:["t1"],
                                                        due:date,includeTime:true)
                precondition(personal.dueText(in:name) == civil, civil, line:line)
                precondition(BetaTaskFlow.Schedule.timed.components(for:date,zone:zone) == nil, civil, line:line)
                precondition(BetaTaskFlow.Schedule.day.components(for:date,zone:zone)?.hour == nil, civil, line:line)
            }
        }
        check("2026-04-05 1:45 am", in:"Australia/Lord_Howe",exact:nil,
              repeated:["2026-04-04T14:45:00Z","2026-04-04T15:15:00Z"])
        check("2026-04-05 1:29 am",in:"Australia/Lord_Howe",exact:"2026-04-04T14:29:00Z")
        check("2026-04-05 2:00 am",in:"Australia/Lord_Howe",exact:"2026-04-04T15:30:00Z")
        check("2026-10-04 2:15 am",in:"Australia/Lord_Howe",exact:nil)
        check("2026-10-04 2:30 am",in:"Australia/Lord_Howe",exact:"2026-10-03T15:30:00Z")
        check("2026-11-01 1:30 am",in:"America/New_York",exact:nil,
              repeated:["2026-11-01T05:30:00Z","2026-11-01T06:30:00Z"])
        check("2026-03-08 2:30 am",in:"America/New_York",exact:nil)
        check("2026-03-08 2:30 am",in:"Asia/Kolkata",exact:"2026-03-07T21:00:00Z")
    }
}
