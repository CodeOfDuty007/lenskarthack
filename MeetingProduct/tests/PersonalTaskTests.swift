import Foundation

// All files are synthetic. The generator fails locally. A saved-destination
// marker exercises the duplicate check without opening an Apple editor.
@main @MainActor enum PersonalTaskTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func check(_ value: Bool, _ message: String, line: Int = #line) throws {
        if !value { throw Failure(description:"PersonalTaskTests line \(line) · \(message)") }
    }

    private static func need<T>(_ value: T?, _ message: String, line: Int = #line) throws -> T {
        guard let value else { throw Failure(description:"PersonalTaskTests line \(line) · \(message)") }
        return value
    }

    private static func settle(_ model: MeetingProduct, line: Int = #line) async throws {
        for _ in 0..<2000 {
            if !model.loadingHistory && model.openingID == nil && !model.notesBusy { return }
            try await Task.sleep(for:.milliseconds(5))
        }
        throw Failure(description:"PersonalTaskTests line \(line) · Timed out waiting for saved notes")
    }

    @MainActor private struct Fixture {
        let root: URL
        let id = UUID()
        let store: MeetingHistory
        var file: URL { store.directory.appending(path:id.uuidString+".json") }
        var ledger: BetaTaskState { BetaTaskState(directory:root.appending(path:"status")) }
        var receipts: BetaActionReceipts { BetaActionReceipts(directory:root.appending(path:"receipts")) }

        init(_ root: URL, partial: Bool = false, timeZone:String = "Asia/Kolkata",
             personalTasks:[ReviewRecord.PersonalTask]? = nil) throws {
            self.root = root
            store = MeetingHistory(directory:root.appending(path:"records"),localNotes:true,
                                   validationFile:root.appending(path:"validation"))
            let lines = [
                ReviewLine(id:"forms",start:0,end:4,text:"I will collect the signed forms by Monday.",
                           person:"A",uncertainWords:true),
                ReviewLine(id:"plans",start:5,end:9,text:"I will deliver the blueprints by Friday.",person:"B"),
                ReviewLine(id:"map",start:10,end:14,text:"The gallery map hangs beside the willow arch.",person:"A")
            ]
            var file = ReviewRecord(id:id,date:Date(timeIntervalSince1970:1797654600),timeZone:timeZone,
                duration:15,expected:2,original:lines,isPartial:partial,gaps:partial ? ["Missing interval"] : [],
                configuration:"Synthetic",inputRevision:"one",measurements:[],knownSpeakerIDs:["A","B"],
                personalTasks:personalTasks)
            if !partial {
                try PersonalTaskTests.check(file.prepareLocalNotes(),"Missing fixture notes")
                file.originalNotes = file.summary
            }
            try store.save(&file)
        }

        func open(_ hit: MeetingSearchHit? = nil, background: Bool = true) async throws -> MeetingProduct {
            let model = MeetingProduct(storage:store,backgroundReads:background,
                                       generator:{ _ in throw CocoaError(.fileReadUnknown) })
            try await PersonalTaskTests.settle(model)
            if let hit { model.open(hit) } else { model.open(id) }
            try await PersonalTaskTests.settle(model)
            try PersonalTaskTests.check(model.phase == .done && model.meetingID == id,"Failed to reopen meeting")
            return model
        }

        func projection() throws -> Data {
            var report = MeetingProjection.Report()
            let meeting = try MeetingProjection.meeting(store.load(id),ledger:ledger,report:&report)
            try PersonalTaskTests.check(report.actions == 1,"Remote projection must contain only the spoken commitment")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(meeting)
        }
    }

    private static func personal(_ model: MeetingProduct, _ id: UUID) throws -> MeetingSearchHit {
        try need(model.currentPersonalTasks.first { $0.entry?.personalID == id },"Missing personal task")
    }

    private static func provenance(_ saved: ReviewRecord, _ hit: MeetingSearchHit) throws {
        let entry = try need(hit.entry,"Missing local projection")
        let encoded = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(SummaryEntry.self,from:encoded)
        try check(decoded.personalID == nil,"A personal identifier escaped into serialized model notes")
        var damaged = saved
        let invalidSources: [[String]] = [[],["map","missing"],["map","map"]]
        for ids in invalidSources {
            let task = ReviewRecord.PersonalTask(id:UUID(),title:"Orphan",turnIDs:ids,due:nil,includeTime:false)
            damaged.personalTasks?.append(task)
        }
        try check(MeetingSearchIndex(damaged).personalTasks == [hit],"Invalid or incomplete sources entered the inbox")
    }

    private static func verify(_ f: Fixture, _ model: MeetingProduct, count: Int, line: Int = #line) throws {
        let saved = try f.store.load(f.id), index = MeetingSearchIndex(saved)
        let local = model.localActionGroups.flatMap(\.actions)
        let spoken = model.actionGroups.flatMap(\.actions)
        let visible = Set(model.currentPersonalTasks.map(\.id))
        let expected = Set(index.personalTasks.map(\.id))
        try check((saved.personalTasks?.count ?? 0) == count && index.personalTasks.count == count &&
                  expected.count == count && visible == expected &&
                  index.personalTasks.allSatisfy { index.contains($0) && model.currentPersonalTasks.contains($0) },
                  "Saved tasks, screen and source links disagree",line:line)
        try check(spoken == (index.group?.actions ?? []) && spoken.count == 1 &&
                  spoken.allSatisfy { $0.entry?.personalID == nil } && local.count == count + 1 &&
                  Set(local.map(\.id)) == expected.union(spoken.map(\.id)),
                  "Local actions must include each task once and keep the shared group separate",line:line)
    }

    private static func editing(_ f: Fixture) async throws {
        let model = try await f.open()
        let original = try f.store.load(f.id)
        let remote = try f.projection()
        let suggestion = try need(model.currentMeetingSuggestions.first,"Missing disputed commitment")
        let review = try need(await model.prepareActionReview(suggestion),"Missing review preview")
        let originalDraft = try need(model.personalDraft(turnID:"map"),"Missing transcript draft")
        let stale = try need(model.personalDraft(suggestion),"Missing suggestion draft")
        let due = try need(ISO8601DateFormatter().date(from:"2037-11-19T11:15:00Z"),"Bad fixture date")
        let title = "Pack the saffron satchel"
        try check(!originalDraft.isEditing && model.personalDraft(turnID:"absent") == nil,"Draft provenance")
        let before = try Data(contentsOf:f.file)
        try check(!(await model.savePersonalTask(originalDraft,title:"  \n ",due:nil)),"Blank title accepted")
        try check(try Data(contentsOf:f.file) == before,"Rejected title changed the file")
        try check(await model.savePersonalTask(originalDraft,title:title,due:due,includeTime:true),"Create timed task")
        try verify(f,model,count:1)
        let hit = try personal(model,originalDraft.id)
        let note = try need(hit.entry,"Missing task entry")
        try check(hit.turnIDs == ["map"] && note.evidence == [3] && note.namedOwner == "You" &&
                  note.owner == nil && hit.duePrecision == .clock(due) && hit.title == title,
                  "Personal owner, source or explicit time changed")
        let schedule = BetaTaskFlow.Suggestion(note:note,meeting:hit.meeting)
        try check(schedule.schedule == .timed && schedule.start == due &&
                  BetaTaskFlow.taskTitle(note,meeting:hit.meeting) == title,"Editor changed the title or selected time")
        try check(model.search("saffron",filter:.actions).map(\.id) == [hit.id] &&
                  model.search("saffron",filter:.transcript).isEmpty,"Search must not rewrite transcript text")
        let stored = try f.store.load(f.id)
        try provenance(stored,hit)
        try check(stored.storageVersion != original.storageVersion && stored.sourceRevision == original.sourceRevision &&
                  stored.original == original.original && stored.changes == original.changes &&
                  stored.validated == original.validated && stored.summarySources == original.summarySources &&
                  stored.originalNotes == original.originalNotes && model.currentMeetingSuggestions == [suggestion],
                  "A personal task changed a review flag, source revision or cached notes")
        try check(!model.confirmAction(review),"A stale suggestion preview overwrote the task")
        let after = try Data(contentsOf:f.file)
        try check(!(await model.savePersonalTask(stale,title:"Check the access list",due:nil)),
                  "An old draft survived another save on the same source revision")
        try check(!(await model.savePersonalTask(originalDraft,title:"Second tap",due:nil)),"Repeated submit")
        let transcript = try need(model.search("willow",filter:.transcript).first,"Missing transcript search result")
        let another = try need(model.personalDraft(transcript),"Missing second draft")
        try check(!(await model.savePersonalTask(another,title:title,due:nil)),"Duplicate title within one source")
        let unchanged = try need(model.personalDraft(hit),"Missing edit draft")
        try check(unchanged.isEditing && unchanged.id == originalDraft.id && unchanged.title == title &&
                  unchanged.due == due && unchanged.includeTime,"Editor did not restore the saved task")
        _ = await model.savePersonalTask(unchanged,title:unchanged.title,due:unchanged.due,includeTime:unchanged.includeTime)
        try check(try Data(contentsOf:f.file) == after,"A stale, duplicate or unchanged edit rewrote the file")

        let key = BetaActionReceipts.Key(note:note,meeting:hit.meeting)
        let status = f.ledger
        try check(status.setStatus("in_progress",note:note,meeting:hit.meeting,expectedVersion:1) &&
                  status.toggle(note:note,meeting:hit.meeting,expectedVersion:2),"Set personal completion")
        try f.receipts.record(.reminder,for:key)
        let otherTitle = "Inspect the fern display"
        try check(await model.savePersonalTask(another,title:otherTitle,due:nil),"Distinct task on the same turn")
        let existing = try personal(model,originalDraft.id)
        let next = try need(model.personalDraft(existing),"Missing edit after a sibling was added")
        try check(!(await model.savePersonalTask(next,title:otherTitle,due:nil)),"Edit collided with sibling title")
        let moved = due.addingTimeInterval(86_400)
        try check(await model.savePersonalTask(next,title:"Pack the cobalt satchel",due:moved,includeTime:true),
                  "Rename and reschedule personal task")
        try check(!(await model.removePersonalTask(next)),"Stale removal erased an edited task")
        let renamed = try personal(model,next.id)
        try check(renamed.id == hit.id && renamed.duePrecision == .clock(moved) && model.search("saffron").isEmpty &&
                  model.search("cobalt",filter:.actions).map(\.id) == [hit.id],"Identity and search on rename")
        let editKey = BetaActionReceipts.Key(note:try need(renamed.entry,"Missing renamed entry"),meeting:renamed.meeting)
        let flags = try f.receipts.saved(for:editKey)
        try check(editKey == key && flags == [.reminder] && !f.ledger.canSchedule(editKey),
                  "Renaming lost a destination or offered a completed task again")
        let inbox = f.ledger.inbox(model.localActionGroups)
        try check(inbox.done == 1 && inbox.active == 2 && f.ledger.isCompleted(renamed),
                  "Completion leaked to a sibling or a spoken action")

        let disputed = try need(model.currentMeetingSuggestions.first,"Review disappeared")
        let own = try need(model.personalDraft(disputed),"Missing personal draft on review card")
        try check(await model.savePersonalTask(own,title:"Check the driftwood count",due:due),"Create day-only task")
        let day = try personal(model,own.id)
        let dayDraft = try need(model.personalDraft(day),"Missing day-only edit")
        guard case .day = day.duePrecision else { throw Failure(description:"Day-only date became a clock") }
        try check(day.turnIDs == ["forms"] && dayDraft.due != nil && !dayDraft.includeTime &&
                  model.currentMeetingSuggestions == [suggestion] && model.lines[0].uncertainWords,
                  "A reminder must not resolve disputed speech")
        try verify(f,model,count:3)
        try check(try f.projection() == remote,"Personal content, status or a changed action ID reached the export")
        model.ready()
        try await replay(f,hit:renamed,task:next.id,siblingID:another.id,dayID:own.id)
    }

    private static func replay(_ f: Fixture, hit: MeetingSearchHit, task: UUID, siblingID: UUID,
                               dayID: UUID) async throws {
        // Force the next reader through local summary reconstruction.
        var previous = try f.store.load(f.id)
        previous.localNotesVersion = ReviewRecord.extractionVersion - 1
        try f.store.save(&previous)
        let reopened = try await f.open(hit)
        let restored = try personal(reopened,task)
        try check(reopened.focusedRows == [3] && f.ledger.isCompleted(restored),
                  "Cold source navigation or completion lost after summary upgrade")
        try verify(f,reopened,count:3)
        let dayAgain = try personal(reopened,dayID)
        let expired = try need(reopened.personalDraft(dayAgain),"Missing removal draft")
        reopened.rename("A",to:"Mira")
        try await settle(reopened)
        try check(!(await reopened.removePersonalTask(expired)),"A draft survived a voice rename")
        reopened.relabel(2,as:"B")
        try await settle(reopened)
        reopened.editText(2,to:"The gallery map hangs beside the north doors.")
        try await settle(reopened)
        let linked = try personal(reopened,task)
        try check(linked.turnIDs == ["map"] && linked.entry?.namedOwner == "You" &&
                  linked.title == hit.title && f.ledger.isCompleted(linked),"Source edit replaced a personal task")
        reopened.undo()
        try await settle(reopened)
        reopened.regenerateNotes()
        try await settle(reopened)
        try verify(f,reopened,count:3)
        let current = try personal(reopened,task)
        let currentNote = try need(current.entry,"Missing task after undo")
        let fresh = f.ledger
        try check(!fresh.toggle(note:currentNote,meeting:current.meeting,expectedVersion:2) &&
                  fresh.toggle(note:currentNote,meeting:current.meeting,expectedVersion:3) &&
                  fresh.state(note:currentNote,meeting:current.meeting) == ("in_progress",4),
                  "Stale completion or lost reopen history")
        let sibling = try personal(reopened,siblingID)
        let remove = try need(reopened.personalDraft(sibling),"Missing removal draft")
        try check(await reopened.removePersonalTask(remove),"Remove a personal task")
        try check(!(await reopened.removePersonalTask(remove)),"Repeated removal")
        try check(reopened.search("fern",filter:.actions).isEmpty,"Removed task remained searchable")
        try verify(f,reopened,count:2)
        reopened.ready()
        let last = try await f.open(background:false)
        try verify(f,last,count:2)
        try check(last.currentPersonalTasks.allSatisfy { $0.entry?.personalID != siblingID } &&
                  last.currentMeetingSuggestions.count == 1,"Removed task returned or review was cleared")
    }

    private static func rollback(_ f: Fixture) async throws {
        let model = try await f.open(background:false)
        let draft = try need(model.personalDraft(turnID:"map"),"Missing rollback draft")
        let backup = f.root.appending(path:"parked-records")
        let bytes = try Data(contentsOf:f.file)
        let manager = FileManager.default
        try manager.moveItem(at:f.store.directory,to:backup)
        try Data("Synthetic write obstruction".utf8).write(to:f.store.directory,options:.withoutOverwriting)
        let saved = await model.savePersonalTask(draft,title:"Reserve a quartz stand",due:nil)
        try manager.moveItem(at:f.store.directory,to:f.root.appending(path:"obstruction"))
        try manager.moveItem(at:backup,to:f.store.directory)
        try check(!saved && !model.hasPendingSave && model.currentPersonalTasks.isEmpty &&
                  model.search("quartz").isEmpty,"Failed write published a phantom task")
        try check(try Data(contentsOf:f.file) == bytes,"Failed write changed the saved meeting")
        let recovered = try await f.open()
        let retry = try need(recovered.personalDraft(turnID:"map"),"Draft unavailable after unlock")
        try check(await recovered.savePersonalTask(retry,title:"Reserve a quartz stand",due:nil),"Retry after unlock")
        try verify(f,recovered,count:1)
        try check(!(await model.savePersonalTask(draft,title:"Older window",due:nil)),
                  "Older window overwrote a later personal task")
        let disk = MeetingSearchIndex(try f.store.load(f.id))
        try check(disk.personalTasks.map(\.title) == ["Reserve a quartz stand"],"Later saved task changed")
    }

    private static func twoWindows(_ f: Fixture) async throws {
        let first = try await f.open()
        let second = try await f.open()
        let draft = try need(first.personalDraft(turnID:"map"),"No initial draft")
        let title = "Prepare Friday handouts"
        try check(await first.savePersonalTask(draft,title:title,due:nil),"New window task failed")
        let hit = try personal(second,draft.id)
        try check(second.personalTaskIsCurrent(hit) && second.currentMeetingActions.count == 1 &&
                  second.currentMeetingSuggestions.count == 1,"Another window lost its original meeting rows")
        let spoken = try need(second.currentMeetingActions.first,"Missing spoken task")
        var recorded = hit
        recorded.dateMatch = .recorded(hit.meeting.date)
        var due = spoken
        due.dateMatch = .due(try need(spoken.dueDate,"Missing spoken deadline"))
        try check(first.taskIsCurrent(recorded) && second.taskIsCurrent(due),
                  "Date search decoration blocked an unchanged task")
        let inbox = f.ledger.inbox(second.localActionGroups)
        try check(inbox.sections(filter:.active,byDate:false,query:title).flatMap(\.rows).map(\.id) == [hit.id],
                  "A weekday within an undated personal task hid its literal title")
        try check(inbox.sections(filter:.active,byDate:true,query:"Friday").flatMap(\.rows).allSatisfy({ $0.id != hit.id }),
                  "An undated personal task leaked into a date-only filter")

        let key = BetaActionReceipts.Key(meetingID:f.id,personalID:draft.id)
        let receipts = f.receipts
        let editor = BetaTaskFlow.Request(target:.reminder,title:title,due:nil,suggestion:.init())
        try check(try receipts.reserve(key,request:editor),"Editor never opened")
        try check(!receipts.beginEdit(key),"A concurrent edit can reschedule an active native editor")
        try check(receipts.release(key,id:editor.id) && receipts.beginEdit(key),"Editor didn't release")
        try check(try !receipts.reserve(key,request:editor),"A system editor can race a task write")
        receipts.endEdit(key)

        let old = try need(first.personalDraft(hit),"Missing edit from first window")
        let latest = try need(second.personalDraft(hit),"Missing edit from second window")
        let held = try f.store.prepareReplacement(f.store.load(f.id))
        try check(await second.savePersonalTask(latest,title:"Print the new handouts",due:nil),"Reschedule failed")
        try check(!first.personalTaskIsCurrent(hit) && !second.personalTaskIsCurrent(hit),"An old editor still appeared current")
        try check(!first.taskIsCurrent(recorded) && !second.taskIsCurrent(hit) && first.taskIsCurrent(due),
                  "A status or destination action targeted a changed title or blocked an unrelated spoken task")
        try check(!(await first.removePersonalTask(old)),"Old window deleted the new task")
        do {
            _ = try f.store.commit(held)
            throw Failure(description:"An out-of-date prepared write replaced another window's changes")
        } catch MeetingHistory.Conflict.changed {}
        let current = try personal(first,draft.id)
        try check(current.title == "Print the new handouts","Another window's display stayed stale")
        let remove = try need(first.personalDraft(current),"Missing removal draft after second edit")
        try check(await first.removePersonalTask(remove),"Fresh removal failed")
        try check(!second.taskIsCurrent(current) && second.taskIsCurrent(spoken),
                  "A removed personal task stayed actionable or hid a spoken task")
        try check(second.currentPersonalTasks.isEmpty && second.currentMeetingActions.count == 1 &&
                  !second.personalTaskIsCurrent(current) && second.search("handouts").isEmpty,
                  "A removed task remains available in a sibling window")
    }

    private static func chooseSource(_ f:Fixture) async throws {
        let model = try await f.open()
        let source = try need(model.transcriptSources(for:.task),"Missing task picker for a saved transcript")
        let before = try Data(contentsOf:f.file)
        let initial = try source.matching("")
        let rows = initial.map { source.index.documents[$0.id].hit }
        try check(rows.map(\.turnIDs) == [["forms"],["plans"],["map"]] && initial.map(\.start) == [0,5,10],
                  "Only transcript rows in chronological order should appear in the picker")
        try check(model.currentTranscriptRow(rows[1]) == 2 && model.transcriptSources(for:.find) != nil,
                  "Find in transcript lost the original position")
        try check(rows[0].detail.contains("Check wording"),"Lost uncertainty in source list")
        let search = try source.matching(" ＷＩＬＬＯＷ   gallery ")
        try check(search.count == 1 && search[0].id == initial[2].id,
                  "Folded multiword search lost the quote")
        let person = try source.matching(rows[1].detail)
        try check(person.map(\.id) == [initial[1].id],"Wrong speaker filter")
        try check(try source.matching("unmentioned").isEmpty,"Unrelated quote matched")
        try check(try source.matching("?!").isEmpty,"Punctuation returned the whole meeting")
        let cancelled = Task { @MainActor in try source.matching("map") }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure(description:"A cancelled quote search returned stale rows")
        } catch is CancellationError {}
        let draft = try need(model.personalDraft(source.index.documents[search[0].id].hit),"Picker lost its source link")
        try check(draft.title.isEmpty && draft.due == nil && draft.quotes.first?.text.contains("willow") == true,
                  "A source was treated as a personal assignment")
        try check(draft.quotes.count == 1 && draft.quotes[0].speaker == rows[2].detail &&
                  draft.quotes[0].start == 10 && draft.quotes[0].id == "map", "The quote lost its speaker or clock")
        try check(draft.sourceID == rows[2].id && model.changeSource(for:draft)?.id == source.id,
                  "The editor could not locate its selected quote")
        let changed = try need(model.changingSource(of:draft,to:rows[0]),"Could not switch quotes")
        try check(changed.id == draft.id && changed.sourceID == rows[0].id &&
                  changed.quotes.count == 1 && changed.quotes[0].id == "forms" &&
                  changed.quotes[0].start == 0 && changed.quotes[0].speaker.contains("Check wording"),
                  "Changing the linked quote must keep identity, time and warning")
        let another = try Fixture(f.root.appending(path:"other-meeting"))
        let separate = try await another.open()
        let otherSource = try need(separate.transcriptSources(for:.task),"Missing other meeting")
        let elsewhere = try need(otherSource.index.documents.first(where:{ $0.hit.kind == .transcript }),"Missing other quote")
        try check(model.changingSource(of:draft,to:elsewhere.hit) == nil &&
                  separate.changingSource(of:draft,to:elsewhere.hit) == nil,
                  "A quote picker crossed meeting boundaries")
        let returned = try need(model.changingSource(of:changed,to:rows[2]),"Could not restore quote")
        try check(returned.id == draft.id && returned.sourceID == draft.sourceID &&
                  returned.quotes[0].id == "map" && returned.quotes[0].start == 10,
                  "The draft changed when returning to the original line")
        let uncertain = try need(model.personalDraft(rows[0]),"Missing uncertain quote")
        try check(uncertain.quotes.first?.speaker.contains("Check wording") == true &&
                  uncertain.quotes.first?.start == 0, "The editor dropped the warning or the true zero start")
        let untimed = ReviewLine(id:"untimed",start:nil,end:nil,text:"We need a bus.",person:"A")
        let sample = ReviewRecord(id:UUID(),date:Date(),timeZone:"Asia/Kolkata",duration:15,expected:1,
                                  original:[untimed],isPartial:false,gaps:[],configuration:"Test",
                                  inputRevision:"untimed",measurements:[])
        let doc = try need(MeetingSearchIndex(sample).documents.first(where: { $0.hit.kind == .transcript }),
                           "An untimed quote should be searchable")
        try check(doc.transcriptStart == nil, "An unknown start was presented as zero")
        try check(try Data(contentsOf:f.file) == before,"Browsing quotes wrote to the meeting")
        try check(await model.savePersonalTask(draft,title:"Bring spare passes",due:nil),"Couldn't save the extra follow-up")
        let fresh = try need(model.transcriptSources(for:.task),"Picker did not refresh")
        let matches = try fresh.matching("spare passes")
        try check(fresh.id != source.id && matches.isEmpty,"A task was returned as spoken text")
        try check(model.currentPersonalTasks.first?.turnIDs == ["map"],"Saved link missed the selected quote")
        try check(model.changeSource(for:draft) == nil && model.changingSource(of:draft,to:rows[1]) == nil,
                  "Changing the quote accepted an old revision")
        let saved = try need(model.currentPersonalTasks.first,"No saved task")
        let editing = try need(model.personalDraft(saved),"No saved edit")
        try check(editing.sourceID == nil && model.changeSource(for:editing) == nil &&
                  model.changingSource(of:editing,to:rows[1]) == nil,
                  "An already saved task could silently change its transcript link")
        let freshDraft = try need(model.personalDraft(turnID:"plans"),"Missing fresh draft")
        let duplicate = try need(model.changingSource(of:freshDraft,to:rows[2]),"Couldn't choose original quote")
        try check(duplicate.otherTitles == ["Bring spare passes"],"Changing the line lost the duplicate check")
    }

    private static func repeatedClock(_ root:URL) async throws {
        // 01:45 occurs twice, thirty minutes apart. Save only the title of
        // the old card. A newly chosen copy of either clock must fail.
        let iso = ISO8601DateFormatter()
        let first = iso.date(from:"2026-04-04T14:45:00Z")!
        let second = iso.date(from:"2026-04-04T15:15:00Z")!
        for (index,pair) in [(first,second),(second,first)].enumerated() {
            let row = ReviewRecord.PersonalTask(id:UUID(),title:"Map",turnIDs:["map"],due:pair.0,includeTime:true)
            let fixture = try Fixture(root.appending(path:String(index)),timeZone:"Australia/Lord_Howe",
                                      personalTasks:[row])
            let model = try await fixture.open()
            let old = try personal(model,row.id)
            try check(old.duePrecision == .unknown && old.dueDate == nil,"An ambiguous time became schedulable")
            let draft = try need(model.personalDraft(old),"No edit for older card")
            try check(draft.due == pair.0 && draft.includeTime,"Lost the exact saved time")
            try check(!(await model.savePersonalTask(draft,title:"Wrong",due:pair.1,includeTime:true)),
                      "Changed to a different occurrence of the repeated time")
            try check(await model.savePersonalTask(draft,title:"Handouts",due:draft.due,includeTime:true),
                      "A title edit rejected an unchanged time")
            let saved = try need(fixture.store.load(fixture.id).personalTasks?.first,"Lost personal card")
            try check(saved.id == row.id && saved.turnIDs == row.turnIDs && saved.title == "Handouts" &&
                      saved.includeTime && saved.due == pair.0,"A title edit replaced the saved time or evidence")
            let fresh = try need(model.personalDraft(turnID:"map"),"No new draft")
            try check(!(await model.savePersonalTask(fresh,title:"New map",due:pair.0,includeTime:true)),
                      "Created a new task at an ambiguous minute")
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:"personal-tasks-\(UUID())")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        try await editing(Fixture(root.appending(path:"edits")))
        try await rollback(Fixture(root.appending(path:"rollback")))
        try await twoWindows(Fixture(root.appending(path:"windows")))
        try await chooseSource(Fixture(root.appending(path:"picker")))
        try await repeatedClock(root.appending(path:"repeated"))
        let partial = try Fixture(root.appending(path:"partial"),partial:true)
        let model = try await partial.open()
        try check(model.transcriptSources(for:.task) == nil && model.personalDraft(turnID:"map") == nil && model.currentPersonalTasks.isEmpty &&
                  model.localActionGroups.isEmpty,"Partial meeting offered a personal task")
        let readable = try need(model.transcriptSources(for:.find),"Partial transcript is still searchable")
        let match = try need(try readable.matching("willow").first,"Missing visible turn in partial meeting")
        let found = readable.index.documents[match.id].hit
        try check(model.currentTranscriptRow(found) != nil && model.personalDraft(found) == nil,
                  "Finding a line in a partial meeting must never create a task")
        model.ready()
        try check(model.currentTranscriptRow(found) == nil && model.transcriptSources(for:.find) == nil,
                  "A closed transcript still accepted a previous search result")
        print("PASS · personal task identity, projection, review, search, reopen, rollback and partial meetings")
    }
}
