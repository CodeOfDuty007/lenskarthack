import Foundation

// Synthetic native Mac checks. No microphone, live library, model or services.
// xcrun --sdk macosx swiftc -j 1 -swift-version 5 -parse-as-library \
//   MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift \
//   MeetingProduct/tests/TaskPolishEditTests.swift -o "$TMPDIR/TaskPolishEdit"
// "$TMPDIR/TaskPolishEdit"
@main @MainActor enum TaskPolishEditTests {
    static let replacement = "I will submit the lighthouse brief by Tuesday."
    static let other = "I will send the revised seating chart by Thursday."

    static func check(_ condition:Bool, _ message:String, line:Int = #line) {
        guard condition else { print("FAIL · line \(line) · \(message)"); exit(1) }
    }
    static func wait(_ ready:() -> Bool, line:Int = #line) async throws {
        for _ in 0..<2000 {
            if ready() { return }
            try await Task.sleep(for:.milliseconds(5))
        }
        check(false,"Timed out",line:line)
    }
    static func model(_ store:MeetingHistory, sharing:MeetingProduct? = nil,
                      background:Bool = true) -> MeetingProduct {
        MeetingProduct(storage:store,backgroundReads:background,sharingHistoryFrom:sharing,
                       generator:{ _ in throw CocoaError(.fileReadUnknown) })
    }
    static func fixture(_ root:URL) async throws -> (MeetingHistory, UUID, MeetingProduct, URL) {
        let store = MeetingHistory(directory:root.appending(path:UUID().uuidString),localNotes:true)
        let texts = [
            "I will collect the signed forms by Monday.",
            "I will deliver the blueprints by Friday.",
            "The café has a budget of 1,25,000 for the art exhibition.",
            "मेहमानों के लिए कागज़ के नक्शे मुख्य दरवाज़े के पास रखे हैं।"
        ]
        let rows = texts.enumerated().map { i,text in
            ReviewLine(id:"t\(i)",start:Double(i*5),end:Double(i*5+4),
                       text:text,person:i%2 == 0 ? "A":"B",uncertainWords:i==0)
        }
        let id = UUID()
        var record = ReviewRecord(id:id,date:Date(timeIntervalSince1970:1797654600),timeZone:"Asia/Kolkata",
            duration:20,expected:2,original:rows,isPartial:false,gaps:[],configuration:"fixture",
            inputRevision:"fictional",measurements:[],knownSpeakerIDs:["A","B"])
        check(record.prepareLocalNotes(),"Fixture summary")
        record.originalNotes = record.summary
        try store.save(&record)
        let product = model(store)
        try await wait { !product.loadingHistory }
        product.open(id)
        try await wait { product.openingID == nil }
        check(product.phase == .done && product.currentMeetingActions.count == 1 &&
              product.currentMeetingSuggestions.count == 1,"Fixture tasks")
        return (store,id,product,store.directory.appending(path:id.uuidString+".json"))
    }

    static func matches(_ model:MeetingProduct, _ saved:ReviewRecord, line:Int = #line) {
        let index = MeetingSearchIndex(saved)
        check(model.history == [index.meeting] && model.lines == saved.view.lines &&
              model.notesPanel == saved.validated && model.currentMeetingActions == (index.group?.actions ?? []) &&
              model.currentMeetingSuggestions == index.suggestions &&
              model.overviewPassages.map(\.text) == (index.overviewPassages ?? []).map(\.text) &&
              model.overviewPassages.map(\.ids) == (index.overviewPassages ?? []).map(\.ids),
              "Screen and task index must match fresh disk read",line:line)
    }

    static func commitAndUndo(_ root:URL) async throws {
        let (store,id,product,url) = try await fixture(root)
        let browser = model(store,sharing:product)
        let stale = await product.prepareActionReview(product.currentMeetingSuggestions[0])!
        let oldRevision = browser.libraryChange, oldGeneration = browser.searchGeneration
        product.editText(1,to:replacement)
        let pending = browser.libraryChange
        check(!product.hasPendingSave && product.notesBusy && product.notesPanel == nil &&
              product.overviewPassages.isEmpty && product.currentMeetingActions.isEmpty &&
              product.currentMeetingSuggestions.isEmpty && browser.actionGroups.isEmpty &&
              browser.suggestedGroups.isEmpty && !product.confirmAction(stale),"No stale evidence while indexing")
        check(pending != oldRevision && browser.searchGeneration != oldGeneration &&
              browser.search("lighthouse",filter:.transcript).count == 1 &&
              browser.search("blueprints").isEmpty,"Immediate shared search")
        let raw = try JSONDecoder().decode(ReviewRecord.self,from:Data(contentsOf:url))
        check(raw.summary == nil && raw.view.lines[1].text == replacement && raw.original[1].text.contains("blueprints") &&
              raw.revision == 1 && raw.originalNotes != nil,"Saved edit already durable before yielding")
        let recovered = try store.load(id)
        check(recovered.storageVersion == raw.storageVersion && recovered.validated != nil &&
              recovered.notesSource == raw.sourceRevision,"Interrupted edit recovers from file alone")
        let obsolete = await browser.searchLibrary("blueprints",filter:.all,revision:oldRevision)
        check(obsolete == nil,"Stale search suppressed")
        try await wait { product.notesPanel != nil }
        check(pending != browser.libraryChange && browser.search("lighthouse",filter:.actions).count == 1,
              "New actions reach passive browser")
        matches(product,recovered)
        product.rename("B",to:"Mira")
        product.setMeetingTitle("Café exhibits",meeting:id)
        try await wait { !product.notesBusy }
        matches(product,try store.load(id))
        check(product.history.first?.title == "Café exhibits" && browser.search("mira",filter:.people).count == 1 &&
              product.currentMeetingActions.first?.ownerName == "Mira","Fresh title and alias during notes refresh")
        product.undo()
        matches(product,try store.load(id))
        product.undo()
        matches(product,try store.load(id))
        product.editText(1,to:other)
        product.relabel(1,as:"A")
        product.undo()
        product.undo()
        try await wait { !product.notesBusy }
        matches(product,try store.load(id))
        check(product.lines[1].text == replacement && product.lines[1].person == "B" &&
              browser.search("seating").isEmpty,"Rapid superseded changes")
        let review = await product.prepareActionReview(product.currentMeetingSuggestions[0])!
        check(product.confirmAction(review) && product.currentMeetingActions.count == 2,"Review after edit")
        product.undo()
        try await wait { !product.notesBusy }
        check(product.lines[0].uncertainWords && product.currentMeetingSuggestions.count == 1,"Undo review")
        matches(product,try store.load(id))
        print("PASS · durable edit, search, recovery, alias, title, undo and review")
    }

    static func closeAndReopen(_ root:URL) async throws {
        let (store,id,product,url) = try await fixture(root)
        let browser = model(store,sharing:product)
        product.editText(1,to:replacement)
        let data = try Data(contentsOf:url)
        product.ready()
        check(product.phase == .idle && !product.notesBusy && product.lines.isEmpty,"Back during edit")
        var reader:MeetingProduct? = model(store,sharing:browser)
        reader?.open(id)
        try await wait { !browser.actionGroups.isEmpty && reader?.openingID == nil }
        check(reader?.phase == .done && product.phase == .idle && product.lines.isEmpty &&
              browser.search("lighthouse",filter:.actions).count == 1,"Same-file refresh preserves concurrent open")
        matches(reader!,try store.load(id))
        check(try Data(contentsOf:url) == data,"Closed screen cannot issue a delayed write")
        reader?.editText(1,to:other)
        let newer = try Data(contentsOf:url)
        reader?.ready()
        reader = nil
        try await wait { !browser.actionGroups.isEmpty }
        check(browser.search("seating",filter:.actions).count == 1 && product.search("lighthouse").isEmpty,
              "Dismissed editor still updates other windows")
        check(try Data(contentsOf:url) == newer,"No write from detached indexing")
        product.open(id)
        try await wait { product.openingID == nil }
        matches(product,try store.load(id))
        print("PASS · immediate back, concurrent reopen and dismissal")
    }

    static func newerAndDeleted(_ root:URL) async throws {
        let (store,id,product,url) = try await fixture(root)
        product.editText(1,to:replacement)
        // Commit a newer version before the first worker can publish.
        let writer = model(store,background:false)
        writer.open(id)
        writer.editText(1,to:other)
        writer.ready()
        let newer = try Data(contentsOf:url)
        try await wait { !product.notesBusy }
        check(product.currentMeetingActions.isEmpty && product.search("lighthouse").isEmpty &&
              product.search("seating",filter:.actions).count == 1,"Newer edit wins in another window")
        check(try Data(contentsOf:url) == newer,"Older editor cannot overwrite the latest file")
        product.ready()
        product.open(id)
        try await wait { product.openingID == nil }
        matches(product,try store.load(id))
        product.editText(1,to:replacement)
        writer.delete(id)
        try await Task.sleep(for:.milliseconds(100))
        check(product.history.isEmpty && product.lines.isEmpty && product.phase == .idle &&
              !product.notesBusy && writer.history.isEmpty && !FileManager.default.fileExists(atPath:url.path),
              "Deleting a synthetic meeting cancels its pending publication")
        print("PASS · superseding write and cross-window deletion")
    }

    static func failedSave(_ root:URL) async throws {
        let (store,id,product,url) = try await fixture(root)
        let browser = model(store,sharing:product)
        // A second edit fails before the first edit's worker can finish.
        product.editText(1,to:other)
        let backup = root.appending(path:UUID().uuidString)
        let original = try Data(contentsOf:url)
        try FileManager.default.moveItem(at:store.directory,to:backup)
        try Data("fixture obstruction".utf8).write(to:store.directory)
        product.editText(1,to:replacement)
        check(product.hasPendingSave && product.lines[1].text == replacement && product.notesPanel != nil &&
              product.currentMeetingActions.isEmpty && product.currentMeetingSuggestions.isEmpty &&
              product.search("lighthouse").isEmpty,"Keep failed edit local")
        product.ready()
        check(product.phase == .done && product.hasPendingSave,"Cannot silently abandon unsaved changes")
        try await wait { !product.notesBusy && !browser.actionGroups.isEmpty }
        check(product.hasPendingSave && product.lines[1].text == replacement && product.currentMeetingActions.isEmpty &&
              browser.search("seating",filter:.actions).count == 1 && browser.search("lighthouse").isEmpty,
              "Shared library shows last saved edit without replacing unsaved words")
        try FileManager.default.moveItem(at:store.directory,to:root.appending(path:UUID().uuidString))
        try FileManager.default.moveItem(at:backup,to:store.directory)
        check(try Data(contentsOf:url) == original,"Failed write left version intact")
        product.retryPendingSave()
        try await wait { !product.notesBusy }
        check(!product.hasPendingSave && product.currentMeetingActions.count == 1 &&
              product.search("lighthouse",filter:.actions).count == 1,"Unlock retry succeeds")
        matches(product,try store.load(id))
        print("PASS · failed write, leave guard and retry")
    }

    static func generated(_ root:URL) async throws {
        let (store,id,reader,_) = try await fixture(root)
        reader.ready()
        let editor = MeetingProduct(storage:store,backgroundReads:true,sharingHistoryFrom:reader) { input in
            let draft = LocalBrief.Draft(overview:"The team discussed the art exhibition.",evidence:[3],
                decisions:[],open:[],tasks:[],dropped:[])
            return LocalBrief.assemble(LocalBrief.cleanTurns(input),draft,reason:"Synthetic fixture")
        }
        editor.open(id)
        try await wait { editor.openingID == nil }
        editor.editText(1,to:replacement)
        try await wait { !editor.notesBusy }
        check(editor.notesPanel?.citedRows == [3] && reader.history == editor.history,
              "Verified generated overview replaces provisional notes")
        matches(editor,try store.load(id))
        editor.rename("B",to:"Tara")
        check(editor.notesPanel?.citedRows == [3] && !editor.notesBusy,
              "A settled display edit preserves generated citations")
        let named = try store.load(id)
        matches(editor,named)
        check(editor.combineVoice("B",into:"A",at:named.sourceRevision) &&
              !editor.combineVoice("B",into:"A",at:named.sourceRevision),"Merge is revision scoped")
        try await wait { !editor.notesBusy }
        matches(editor,try store.load(id))
        check(editor.currentMeetingActions.first?.entry?.owner == "A","Merged task owner")
        editor.undo()
        try await wait { !editor.notesBusy }
        matches(editor,try store.load(id))
        check(editor.currentMeetingActions.first?.ownerName == "Tara","Undo merge restores named owner")
        print("PASS · generated overview, evidence, voice merge and undo")
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:"TaskPolishEdit-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        try await commitAndUndo(root)
        try await closeAndReopen(root)
        try await newerAndDeleted(root)
        try await failedSave(root)
        try await generated(root)
    }
}
