import Foundation

// Synthetic native Mac tests, no recording or model. Compile from the checkout
// xcrun swiftc -j 1 -swift-version 5 -parse-as-library \
//   MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory,MeetingProduct}.swift \
//   MeetingProduct/tests/TaskPolishLibraryTests.swift -o "$TMPDIR/TaskPolishLibrary"
// "$TMPDIR/TaskPolishLibrary"
@main @MainActor enum TaskPolishLibraryTests {
    static let now = ISO8601DateFormatter().date(from:"2026-12-19T04:30:00Z")!
    static func check(_ condition:Bool,_ message:String,line:Int = #line) {
        guard condition else { print("FAIL · line \(line) · \(message)"); exit(1) }
    }

    static func fixture(_ root:URL, siblings:Bool = false, filler:Int = 0,
                        library:MeetingHistory? = nil, daysAgo:Int = 0) throws -> (MeetingHistory, UUID) {
        let store = library ?? MeetingHistory(directory:root.appending(path:UUID().uuidString),localNotes:true)
        let id = UUID()
        var texts = [
            "I will collect the signed forms by Monday." + (siblings ? " I will send the invitations by Thursday." : ""),
            "I will test the projector today.", "I will send the urgent entry brief today at 10:05 am.",
            "I will check the front gate today at 10:08 am.", "I will read the invitation list today.",
            "The café has a budget of 1,25,000 for the art exhibition.",
            "मेहमानों के लिए कागज़ के नक्शे मुख्य दरवाज़े के पास रखे हैं।",
            "A spare नक्शे poster hangs at the south entrance near the café.",
            "An English map appears beside the Kelvin scale."
        ]
        for i in 0..<filler { texts.append("The visitor area includes a public display and two shelves in room \(i).") }
        let rows = texts.enumerated().map { i,t in
            ReviewLine(id:"t\(i)",start:Double(5*i),end:Double(5*i+4),text:t,person:i%2 == 0 ? "A":"B",
                       uncertainWords:i==0)
        }
        var record = ReviewRecord(id:id,date:now.addingTimeInterval(-86400 * Double(daysAgo)),
            timeZone:"Asia/Kolkata",duration:Double(rows.count*5),
            expected:2,original:rows,isPartial:false,gaps:[],configuration:"fixture",
            inputRevision:"fictional",measurements:[],knownSpeakerIDs:["A","B"])
        check(record.prepareLocalNotes(),"Synthetic summary")
        record.originalNotes = record.summary
        try store.save(&record)
        return (store,id)
    }

    static func model(_ store:MeetingHistory, background:Bool = false) -> MeetingProduct {
        MeetingProduct(storage:store,backgroundReads:background,generator:{ _ in throw CocoaError(.fileReadUnknown) })
    }

    static func suggestion(_ product:MeetingProduct) -> MeetingSearchHit {
        guard let hit = product.suggestedGroups.flatMap(\.actions).first(where: { $0.turnIDs == ["t0"] }) else {
            fatalError("Missing synthetic task")
        }
        return hit
    }

    static func search(_ root:URL) async throws {
        let (store,id) = try fixture(root)
        let product = model(store,background:true)
        let initial = await product.searchLibrary("",filter:.meetings,revision:product.libraryChange)
        check(initial == nil,"No empty result while loading history")
        for _ in 0..<1000 where product.loadingHistory { try await Task.sleep(for:.milliseconds(5)) }
        check(!product.loadingHistory && product.history.count == 1,"History loaded")
        let index = MeetingSearchIndex(try store.load(id))
        for q in ["", "  \n\t"] {
            let rows = await product.searchLibrary(q,filter:.all,revision:product.libraryChange)
            check(rows?.map(\.kind) == [.meetings],"Whitespace should show recent meetings")
            check(product.search(q,filter:.transcript).count == 9,"Explicit transcript filter")
        }
        // Compare optimized ranking with Unicode string matching for every
        // document, including mixed scripts, combining marks and grouped digits.
        for q in ["café","cafe\u{301}","ＣＡＦＥ","नक्शे","कागज़","नक्शे café","poster नक्शे",
                  "दरवाज़े","Kelvin","125000","1,25,000","missing","मुख्य के पास"] {
            let phrase = MeetingSearchIndex.normalize(q)
            let terms = phrase.split(separator:" ").map(String.init)
            var expected = [[String]](repeating:[],count:7)
            for doc in index.documents {
                let rank: Int
                if doc.title == phrase { rank = 6 }
                else if doc.title.hasPrefix(phrase) { rank = 5 }
                else if doc.title.contains(phrase) { rank = 4 }
                else if terms.allSatisfy({doc.title.contains($0)}) { rank = 3 }
                else if doc.hit.kind == .people { continue }
                else if doc.body.contains(phrase) { rank = 2 }
                else if terms.allSatisfy({doc.body.contains($0)}) { rank = 1 }
                else { continue }
                expected[rank].append(doc.hit.id)
            }
            let rows = await product.searchLibrary(q,filter:.all,revision:product.libraryChange,referenceDate:now)
            check(rows?.map(\.id) == expected.reversed().flatMap{$0},"Unicode ranking \(q)")
        }
        check(product.search("आज",filter:.meetings,referenceDate:now).first?.dateMatch != nil,
              "Hindi date still matches an English title")
        check(product.homeActions.prefix(2).map(\.turnIDs) == [["t2"],["t3"]],"Timed tasks ahead of untimed today")
        let day = product.homeActions.first { $0.turnIDs == ["t1"] }!
        check(day.dueDate == day.duePrecision.date && day.homeDeadline?.timeIntervalSince(day.dueDate!) == 86400,
              "Up next ordering must keep the original day for reminders")
        let previous = product.libraryChange
        product.hideActiveRecording(id)
        let stale = await product.searchLibrary("gate",filter:.all,revision:previous)
        check(stale == nil && product.homeActions.isEmpty && product.suggestedGroups.isEmpty,"Hidden recording")
        product.hideActiveRecording(nil)
        product.delete(id)
        check(product.search("  ").isEmpty && product.homeActions.isEmpty,"Deleted meeting")
        print("PASS · waiting, whitespace, Unicode ranking, urgent tasks, stale results and deletion")
    }

    static func previews(_ root:URL) async throws {
        let (store,id) = try fixture(root,filler:100)
        let product = model(store)
        let hit = suggestion(product)
        let first = Task { @MainActor in await product.prepareActionReview(hit) }
        try await Task.sleep(for:.milliseconds(2))
        first.cancel()
        let cancelled = await first.value
        check(cancelled == nil && product.alertText.isEmpty,"Cancelled request stays quiet")
        let old = Task { @MainActor in await product.prepareActionReview(hit) }
        try await Task.sleep(for:.milliseconds(2))
        let newest = await product.prepareActionReview(hit)
        let replaced = await old.value
        check(replaced == nil && newest?.proposed?.turnIDs == ["t0"],"Only the most recent review may appear")
        check(try store.load(id).revision == 0,"Preview cannot write the record")
        product.open(id)
        check(!product.confirmAction(newest!),"A preview cannot cross from the inbox into an open meeting")
        let active = await product.prepareActionReview(hit)
        let before = product.homeActions.count
        check(active?.proposed?.entry?.owner == "A" && product.confirmAction(active!),"Confirm the current task")
        check(!product.confirmAction(active!) && product.homeActions.count == before+1,"Cannot confirm again")
        let current = try store.load(id)
        check(current.revision == 1 && current.storageVersion == product.record?.storageVersion &&
              !product.lines[0].uncertainWords && product.overviewPassages.map(\.text) == current.overviewPassages.map(\.text),
              "Current saved file, display and prepared index agree")
        let (siblings,_) = try fixture(root,siblings:true)
        let other = model(siblings)
        let sibling = await other.prepareActionReview(suggestion(other))
        check(sibling != nil && sibling?.proposed == nil && !other.confirmAction(sibling!),"A sibling cannot be promoted")
        print("PASS · cancelled and superseded previews, navigation, versioned confirmation and sibling isolation")
    }

    static func staleAndFailure(_ root:URL) async throws {
        let (store,id) = try fixture(root)
        let product = model(store)
        let preview = await product.prepareActionReview(suggestion(product))!
        var replacement = try store.load(id)
        replacement.measurements = ["Newer same-revision write"]
        try store.save(&replacement)
        check(!product.confirmAction(preview),"A newer file must win even if the transcript revision is identical")
        let reloaded = try store.load(id)
        check(reloaded.storageVersion == replacement.storageVersion && reloaded.revision == 0 &&
              reloaded.measurements == replacement.measurements,"No overwrite after stale preview")
        let next = await product.prepareActionReview(suggestion(product))!
        let elsewhere = model(store)
        elsewhere.delete(id)
        check(!product.reviewIsCurrent(next) && !product.confirmAction(next) && product.history.isEmpty,
              "A deleted meeting cannot be restored by a stale review")

        let (blocked,bid) = try fixture(root)
        let original = try blocked.load(bid)
        let p = model(blocked)
        let pending = await p.prepareActionReview(suggestion(p))!
        let copy = MeetingHistory(directory:root.appending(path:UUID().uuidString),localNotes:true)
        try FileManager.default.moveItem(at:blocked.directory,to:copy.directory)
        try Data("fixture obstruction".utf8).write(to:blocked.directory)
        check(!p.confirmAction(pending),"A save into a file must fail")
        let preserved = try copy.load(bid)
        check(preserved.storageVersion == original.storageVersion && preserved.revision == 0 &&
              !p.homeActions.contains(where:{$0.turnIDs == ["t0"]}),"Failed save cannot publish a proposed task")
        print("PASS · stale save token, cross-window deletion and failed write")
    }

    static func waitUntil(_ ready:() -> Bool) async throws {
        for _ in 0..<4000 {
            if ready() { return }
            try await Task.sleep(for:.milliseconds(5))
        }
        check(false,"Timed out waiting for the native library")
    }

    static func progressive(_ root:URL) async throws {
        let store = MeetingHistory(directory:root.appending(path:UUID().uuidString),localNotes:true)
        var ids = [UUID]()
        for day in 0..<10 {
            let (_,id) = try fixture(root,filler:35,library:store,daysAgo:day)
            ids.append(id)
        }
        // A later file write must not make the oldest recording appear first.
        var latest = try store.load(ids[0])
        latest.summary?.items[0].text = "UNTRUSTED_PRIVATE_DRAFT"
        try store.save(&latest)
        var oldest = try store.load(ids[9])
        oldest.measurements.append("Last file written")
        try store.save(&oldest)
        let writer = model(store)
        let product = model(store,background:true)
        let copy = product.libraryBrowser()
        check(copy.loadingHistory && copy.history.isEmpty,"Second browser joins initial scan")
        try await waitUntil { !product.history.isEmpty }
        check(product.loadingOlderMeetings && product.history.map(\.id) == [ids[0]] && copy.history == product.history,
              "Newest verified meeting appears before older ones in both windows")
        check(product.search("UNTRUSTED_PRIVATE_DRAFT").isEmpty && product.actionGroups.count == 1,
              "No raw notes during incremental load")
        let generation = product.searchGeneration
        let hits = await product.searchLibrary("urgent",filter:.actions,revision:product.libraryChange)
        check(hits?.map(\.meeting.id) == [ids[0]],"Search the first available meeting")
        try await waitUntil { product.history.count >= 5 }
        check(product.loadingHistory && product.searchGeneration == generation,"Appends preserve existing matches")

        // One visible deletion, one pending deletion, an edit to an unread
        // meeting, and a new import must all win against the original scan.
        writer.delete(ids[0])
        writer.delete(ids[8])
        check(product.searchGeneration != generation,"Deletion invalidates retained search hits")
        let joining = product.libraryBrowser()
        let remote = writer.suggestedGroups.first { $0.id == ids[9] }!.actions[0]
        check(writer.confirmAction(writer.reviewAction(remote)!),"Edit an older unseen task")
        let added = UUID()
        check(writer.beginImport(added,recordedAt:now.addingTimeInterval(60)),"Import during scan")
        writer.present(added,rows:[ReviewLine(id:"addition",start:0,end:3,text:"I will deliver the whiteboard tomorrow.",person:"A")],
                       duration:4,configuration:"fixture",inputRevision:"new",hostGenerating:true,knownSpeakerIDs:["A"])
        writer.ready()
        try await waitUntil { !product.loadingHistory && !copy.loadingHistory && !joining.loadingHistory }
        let expected = [added] + ids.filter { $0 != ids[0] && $0 != ids[8] }
        for browser in [product,copy,joining] {
            check(browser.history.map(\.id) == expected && !browser.incompleteHistory,"Startup must honor concurrent changes")
            check(browser.actionCounts(for:ids[9]).confirmed == 5 && browser.actionCounts(for:ids[9]).pending == 0,
                  "The older revised meeting must remain current")
            check(browser.search("whiteboard",filter:.actions).map(\.meeting.id) == [added],
                  "New import survived the last batch")
            check(!browser.homeActions.contains(where: { [ids[0],ids[8]].contains($0.meeting.id) }),"No resurrected actions")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath:store.directory.path)
        check(files.count == expected.count && files.allSatisfy{$0.hasSuffix(".json")},"No additional index files")

        let bad = store.directory.appending(path:UUID().uuidString+".json")
        try Data("unreadable fixture".utf8).write(to:bad)
        var source:MeetingProduct? = model(store,background:true)
        let survivor = source!.libraryBrowser()
        source = nil
        try await waitUntil { !survivor.loadingHistory }
        check(survivor.history.map(\.id) == expected && survivor.incompleteHistory && !survivor.alertText.isEmpty,
              "A surviving browser finishes the shared scan and reports unreadable files")
        print("PASS · progressive startup, shared browsers, checked notes, concurrent import, edit, deletion and unreadable files")
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:"LibraryTests-\(UUID())")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        try await search(root)
        try await previews(root)
        try await staleAndFailure(root)
        try await progressive(root)
    }
}
