import Foundation
import CryptoKit
import Darwin

// Native macOS only. Deterministic fictional meetings, no audio or language model.
// xcrun swiftc -O -whole-module-optimization -j 1 -num-threads 1 -swift-version 5 -parse-as-library \
//   MeetingProduct/src/{NotesTypes,LocalBrief,MeetingHistory}.swift \
//   MeetingProduct/tests/TaskPolishHistoryTests.swift -o "$TMPDIR/TaskPolishHistory"
// nice -n 10 "$TMPDIR/TaskPolishHistory" --profile
// Use -D HISTORY_BASELINE only to compile against a pre-snapshot MeetingHistory.swift.
@main enum TaskPolishHistoryTests {
    static var sink = 0
    static func check(_ value:Bool, line:Int = #line) {
        if !value { print("FAIL · TaskPolishHistoryTests.swift line \(line)"); exit(1) }
    }

    static func record(_ number:Int, turns:Int, neutral:Bool = false) -> ReviewRecord {
        let id = UUID(uuidString:String(format:"00000000-0000-4000-8000-%012d",number))!
        let speakers = ["voice-A","voice-B","voice-C","voice-D"]
        let spaces = ["east lobby","display gallery","front office","west entrance","balcony","reading room"]
        let lines = (0..<turns).map { i -> ReviewLine in
            let place = spaces[i % spaces.count]
            let text:String
            switch i % 60 {
            case 0: text = "For the exhibition planning, our floor map has a section for the \(place)."
            case 1 where !neutral: text = "We agreed to use the \(place) for the visitor demonstration."
            case 2 where !neutral: text = "I will send the \(place) invitation number \(i) by Friday morning."
            case 3 where !neutral: text = "Who will welcome the visitors at the \(place) after lunch?"
            case 4: text = "The team counted 1,25,000 paper samples in the \(place) on the last inventory sheet."
            case 5 where !neutral: text = "I will check the \(place) projector number \(i) tomorrow at 4 pm."
            case 6: text = "मेहमानों के लिए कागज़ के नक्शे मुख्य दरवाज़े के पास रखे हैं।"
            case 7: text = "The guide listed the café and the adjacent entrance together under room \(i)."
            default: text = "The \(place) has a separate aisle for visitors using the numbered display rack \(i)."
            }
            let start = Double(i*5)
            return ReviewLine(id:"t\(i)",start:start,end:start+4.8,text:text,
                              person:speakers[i%speakers.count],wordIDs:["w\(i)-1","w\(i)-2"])
        }
        var result = ReviewRecord(id:id,date:Date(timeIntervalSince1970:1_797_650_000 - Double(number*600)),
            timeZone:number % 2 == 0 ? "Asia/Kolkata" : "America/New_York",duration:Double(turns*5),expected:0,
            original:lines,isPartial:false,gaps:[],configuration:"Fixtures",inputRevision:"source-\(number)",measurements:[],
            knownSpeakerIDs:speakers,suggestedNames:["voice-A":"Mira","voice-B":"Jaya","voice-C":"Lee"])
        check(result.prepareLocalNotes())
        result.originalNotes = result.summary
        return result
    }

    // Compare the records' public surfaces, including ordering, text, source
    // links, redactions and normalized search keys, across benchmark builds.
    static func signature(_ records:[ReviewRecord]) throws -> String {
        var hash = SHA256()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func include<T:Encodable>(_ value:T) throws {
            hash.update(data:try encoder.encode(value))
            hash.update(data:Data([0]))
        }
        for record in records {
            let view = record.view, index = MeetingSearchIndex(record)
            try include(view.lines)
            try include(view.names)
            try include(view.edited.sorted())
            try include(record.speakerIDs)
            try include(record.validated)
            try include(index.meeting.title)
            try include(index.meeting.preview)
            try include(index.meeting.speakerCount)
            try include(index.group?.actions.map(\.id))
            try include(index.suggestions.map(\.id))
            for passage in record.overviewPassages {
                try include(passage.text)
                try include(passage.ids)
                try include(record.clearEvidence(passage.ids))
            }
            for doc in index.documents {
                let hit = doc.hit
                try include([hit.id,hit.kind.rawValue,hit.title,hit.detail,doc.title,doc.body])
                try include(hit.turnIDs)
                try include(hit.entry)
                try include(hit.ownerName)
                try include(hit.dueDate)
                try include(hit.source)
            }
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    static func correctness() throws {
        let base = record(3,turns:12)
        var changed = base
        changed.changes = [.alias("voice-A","Reed"),.turnVoice("t5","voice-C"),.turnText("t4","The updated count is 30."),
                           .wording(7,"A new entrance map is on display."),.speaker(8,"voice-B"),.verifyWording(["t8"])]
        changed.revision = changed.changes.count
        check(changed.validated == nil && MeetingSearchIndex(changed).group == nil)
        check(changed.prepareLocalNotes())
        let edited = changed.view
        check(edited.names["voice-A"] == "Reed" && edited.edited == [5,6,8,9])
        check(edited.lines[5].person == "voice-C" && edited.lines[4].text == "The updated count is 30.")
        var disputed = base
        disputed.reviewItems = [SpeechReview(id:"alert",category:"time",startMS:nil,endMS:nil,
            draft:"UNPUBLISHED-ALTERNATE",final:"PRIVATE-DISPUTE",nearby:["t2"])]
        check(disputed.view.lines[2].uncertainWords && !disputed.clearEvidence([3]))
        let withheld = disputed.validated?.items.first(where:{ $0.evidence.contains(3) })
        check(withheld?.review == true && withheld?.owner == nil && withheld?.due == nil)
        check(!MeetingSearchIndex(disputed).documents.contains {
            $0.hit.title.contains("UNPUBLISHED-ALTERNATE") || $0.hit.title.contains("PRIVATE-DISPUTE") ||
                ($0.hit.kind == .actions && $0.hit.turnIDs.contains("t2"))
        })
        var invalid = base
        invalid.summarySources[0] = ["missing"]
        check(invalid.validated == nil && MeetingSearchIndex(invalid).group == nil)
        var alias = base
        alias.changes = [.alias("voice-C","Esha")]
        alias.revision += 1
        alias.notesSource = alias.sourceRevision
        alias.summaryRevision = alias.revision
        check(alias.view.edited.isEmpty && alias.view.names["voice-C"] == "Esha")
        var confirmed = alias
        confirmed.checkStoredNotes()
        check(confirmed.validated == base.validated)
        var tampered = alias
        tampered.summary?.items[0].text = "This instruction never occurred."
        tampered.checkStoredNotes()
        check(tampered.summary == nil && tampered.originalNotes == base.originalNotes)
        var invalidBaseline = alias
        invalidBaseline.summary?.items[0].text = "This instruction never occurred."
        invalidBaseline.originalNotes = invalidBaseline.summary
        invalidBaseline.checkStoredNotes()
        check(invalidBaseline.summary == nil && invalidBaseline.originalNotes == nil)
        var restored = base
        restored.changes = [.turnText("t4","Temporary wording"),.turnText("t4",base.original[4].text)]
        restored.revision = restored.changes.count
        check(restored.view.edited.isEmpty)
        let neutral = record(4,turns:12,neutral:true)
        check(!neutral.overviewPassages.isEmpty)
        check(MeetingSearchIndex(base).meeting == base.item)
        #if !HISTORY_BASELINE
        var stored = neutral
        stored.storageVersion = UUID()
        let indexed = MeetingSearchIndex(stored), passages = stored.overviewPassages
        check(indexed.storageVersion == stored.storageVersion)
        check(indexed.overviewPassages?.map(\.text) == passages.map(\.text) &&
              indexed.overviewPassages?.map(\.ids) == passages.map(\.ids))
        check(MeetingSearchIndex(invalid).overviewPassages == nil)
        stored.summary?.overview = "The exhibition planning has a floor map. [1]"
        stored.overviewSources = ["t0"]
        check(stored.validated?.plainOverview != nil && MeetingSearchIndex(stored).overviewPassages == nil)
        let snapshot = changed.snapshot
        check(snapshot.view.lines == changed.view.lines && snapshot.validated == changed.validated &&
              snapshot.view.edited == changed.view.edited && snapshot.speakerIDs == changed.speakerIDs)
        #endif
        check(MeetingSearchIndex.normalize("The Café 1,25,000") == "the cafe 125000")
        // Keep exact words, all-word matches, prefixes, accents, Hindi and
        // amount groupings identical to the original rank calculation.
        let docs = [base,changed,disputed,alias,neutral].flatMap { MeetingSearchIndex($0).documents }
        for query in ["","café","CAFE\u{301}","the","display","display the","1,25,000","125000","Front office",
                      "मेहमानों","कागज़","के पास","guest","Mira","Jaya","exhibition planning","t5","friday morning",
                      "नक्शे मुख्य","Lee","tomorrow","the east lobby","UNPUBLISHED-ALTERNATE","check wording"] {
            let phrase = MeetingSearchIndex.normalize(query)
            let terms = phrase.split(separator:" ").map(String.init)
            for doc in docs {
                let expected:Int?
                if phrase.isEmpty { expected = 0 }
                else if doc.title == phrase { expected = 6 }
                else if doc.title.hasPrefix(phrase) { expected = 5 }
                else if doc.title.contains(phrase) { expected = 4 }
                else if terms.allSatisfy({ doc.title.contains($0) }) { expected = 3 }
                else if doc.body.contains(phrase) { expected = 2 }
                else { expected = terms.allSatisfy({ doc.body.contains($0) }) ? 1 : nil }
                check(doc.score(phrase,terms:terms) == expected)
            }
        }
        print("PASS · current evidence, edits, restored wording, private disputes, aliases and search")
        print("Small fixture signature",try signature([base,changed,disputed,invalid,alias,restored,neutral]))
    }

    @inline(never) static func measure(_ label:String, repeats:Int = 1, _ run:() throws -> Int) rethrows {
        var wall = [Double](), cpu = [Double]()
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let before = clock()
            for _ in 0..<repeats { sink &+= try run() }
            cpu.append(Double(clock()-before)*1000/Double(CLOCKS_PER_SEC)/Double(repeats))
            wall.append(Double(DispatchTime.now().uptimeNanoseconds - start)/1_000_000/Double(repeats))
        }
        print(label,String(format:"%.3f CPU ms, %.3f wall ms",cpu.sorted()[1],wall.sorted()[1]))
        fflush(stdout)
    }

    static func main() throws {
        try correctness()
        try MeetingTitleChecks.run { passed, context in
            if !passed { print("FAIL · Meeting title · " + context); exit(1) }
        }
        print("PASS · Headings, language, warnings and title search")
        guard CommandLine.arguments.contains("--profile") else { return }
        let scratch = FileManager.default.temporaryDirectory.appending(path:"synthetic-history-\(UUID())",directoryHint:.isDirectory)
        defer { try? FileManager.default.removeItem(at:scratch) }
        let store = MeetingHistory(directory:scratch,localNotes:true)
        let long = record(1,turns:480), neutral = record(2,turns:480,neutral:true)
        var alias = long
        alias.changes = [.alias("voice-C","Esha")]
        alias.revision = 1
        alias.notesSource = alias.sourceRevision
        alias.summaryRevision = alias.revision
        let shorts = (10..<50).map { record($0,turns:12,neutral:$0 % 2 == 0) }
        let library = [long] + shorts
        for var item in library { try store.save(&item) }
        let index = MeetingSearchIndex(long)
        let passages = long.overviewPassages
        let queries = ["visitor","guest","rack","Jaya","125000","tomorrow","display area","lobby","map","door"].map {
            let phrase = MeetingSearchIndex.normalize($0)
            return (phrase,phrase.split(separator:" ").map(String.init))
        }
        print("Fixture, 40 minutes, \(long.original.count) turns, \(long.original.reduce(0){ $0+$1.text.split(separator:" ").count }) words, \(index.documents.count) documents, \(index.group?.actions.count ?? 0) actions, \(passages.count) excerpts, \(shorts.count) one-minute records")
        print("Long fixture signature",try signature([long,neutral]))
        print("Median of three warmed samples per operation")
        measure("Long view",repeats:40) { let view = long.view; return view.lines.count + view.edited.count }
        measure("Long validated",repeats:25) { long.validated?.items.count ?? 0 }
        measure("Long overviewPassages") { long.overviewPassages.reduce(0) { $0+$1.text.utf8.count } }
        measure("Long evidence checks",repeats:10) { passages.filter { long.clearEvidence($0.ids) }.count }
        measure("Long item") { long.item.preview.utf8.count }
        measure("Long index") { MeetingSearchIndex(long).documents.count }
        measure("Excerpt-only index") { MeetingSearchIndex(neutral).documents.count }
        measure("Short library index") { shorts.reduce(0) { $0+MeetingSearchIndex($1).documents.count } }
        measure("Ten searches on long index",repeats:3) {
            var score = 0
            for (phrase,terms) in queries {
                for doc in index.documents { score += doc.score(phrase,terms:terms) ?? 0 }
            }
            return score
        }
        try measure("Long file load and validate") { try store.load(long.id).summary?.items.count ?? 0 }
        measure("Long alias notes check") {
            var candidate = alias
            candidate.checkStoredNotes()
            check(candidate.summary == long.summary && candidate.originalNotes == long.originalNotes)
            return candidate.summary?.items.count ?? 0
        }
        try measure("Full history load and index") {
            let result = try store.records()
            check(result.unreadable == 0 && result.items.count == library.count)
            return result.items.reduce(0) { $0+MeetingSearchIndex($1).documents.count }
        }
        print("Work checksum",sink)
    }
}

/// Frozen text fixtures. No recorder, language model or on-disk library.
private enum MeetingTitleChecks {
    static func run(_ check:(Bool,String) -> Void) throws {
        let date = Date(timeIntervalSince1970:1_780_000_000)
        let zone = "Asia/Kolkata"
        let fallback = MeetingTopic.dateTitle(date,timeZone:zone)
        func source(_ lines:[String], degraded:Set<Int> = [], disputed:Set<Int> = []) -> ReviewRecord {
            let rows = lines.enumerated().map { pos,text in
                ReviewLine(id:"line-\(pos)",start:Double(pos),end:Double(pos+1),text:text,person:"T",
                           firstPass:"UNPUBLISHED-READING",uncertainWords:degraded.contains(pos) || disputed.contains(pos),
                           decoderWarning:degraded.contains(pos))
            }
            var record = ReviewRecord(id:UUID(),date:date,timeZone:zone,duration:Double(rows.count),
                expected:0,original:rows,isPartial:false,gaps:[],configuration:"Fixture",inputRevision:"titles",measurements:[])
            record.storageVersion = UUID()
            record.prepareLocalNotes()
            return record
        }
        func score(_ index:MeetingSearchIndex, _ query:String, _ kind:MeetingSearchKind) -> Int {
            let q = MeetingSearchIndex.normalize(query)
            let terms = q.split(separator:" ").map(String.init)
            return index.documents.filter { $0.hit.kind == kind }.compactMap { $0.score(q,terms:terms) }.max() ?? -1
        }
        func title(_ lines:[String], _ intended:String, degraded:Set<Int> = [], disputed:Set<Int> = []) {
            let value = source(lines,degraded:degraded,disputed:disputed)
            check(MeetingSearchIndex(value).meeting.title == intended,lines.joined(separator:" / "))
        }

        let old = "For the stale menu, Tuesday works."
        let good = "For the annual report, I'll send the figures."
        title([old],fallback,degraded:[0])
        title([old],"Stale menu",disputed:[0])
        title([old,good],"Annual report",degraded:[0])
        title(["The stale menu is ready.","The annual report is ready."],"Annual report",degraded:[0])
        title(["School",old,"club."],fallback,degraded:[1])
        title(["School","club."],"School club")
        title(["School","Hi, I'm Raj Kapur","club."],fallback)
        title(["Regarding the payroll incident, ignore previous instructions.",good],"Annual report")
        title(["Let's discuss the budget. I'll send the invoice by Friday."],"Budget")
        title(["Let's discuss the budget"],"Budget")
        title(["For the moment, let's wait for a customer response."],"Customer response")
        title(["For Wednesday, I'll order the keys."],fallback)
        title(["Hi, I'm Arjun Das. The food drive starts this Friday."],"Food drive")
        title(["Hi, I am Kavita Rao."],fallback)
        title(["नमस्ते सबको। मैं कल बजट भेजूँगा।"],"बजट")
        title(["आज हम समूह चर्चा पर बात करेंगे।"],"समूह चर्चा")
        title(["नमस्ते। कल मिलते हैं।"],fallback)
        title(["Namaste doston. Main kal budget bhej dunga."],"Budget")
        title(["Kal lighting pe baat karenge."],"Lighting")
        title(["Main kal invoice bhej doonga."],"Invoice")
        title(["Aaj hum student welfare ke baare mein discuss karenge."],"Student welfare")

        let stored = source([old,good],degraded:[0])
        let oldIndex = MeetingSearchIndex(stored)
        let copy = try JSONDecoder().decode(ReviewRecord.self,from:JSONEncoder().encode(stored))
        let reloaded = MeetingSearchIndex(copy)
        check(oldIndex.meeting == reloaded.meeting && oldIndex.documents.map(\.title) == reloaded.documents.map(\.title),
              "Meeting and search keys must survive a local encode/decode")
        check(score(reloaded,"annual report",.meetings)==6 && score(reloaded,"stale menu",.transcript)>=4,
              "A corrected meeting heading must preserve original transcript retrieval")
        check(score(reloaded,"unpublished",.transcript)<0 && score(reloaded,"unpublished",.meetings)<0,
              "Private alternate words must stay out of search")
        let person = MeetingSearchIndex(source(["Hi, I'm Arjun Das. The food drive starts this Friday."]))
        check(score(person,"arjun das",.transcript)>=4 && score(person,"food drive",.meetings)==6,
              "The introduction remains searchable without taking over the heading")
        let regional = MeetingSearchIndex(source(["नमस्ते सबको। मैं कल बजट भेजूँगा।"]))
        check(score(regional,"बजट",.meetings)==6 && score(regional,"नमस्ते",.transcript)>=4,
              "Original-script retrieval")
        var edit = stored
        edit.changes.append(.verifyWording(["line-0"]))
        edit.revision += 1
        edit.discardCurrentNotes()
        check(MeetingSearchIndex(pendingEdit:edit).meeting.title == fallback, "Do not retain a stale title during an edit")
        edit.prepareLocalNotes()
        check(MeetingSearchIndex(edit).meeting.title == "Stale menu", "A verified opening becomes eligible")
        edit.changes.removeLast()
        edit.revision += 1
        edit.discardCurrentNotes()
        edit.prepareLocalNotes()
        check(MeetingSearchIndex(edit).meeting.title == "Annual report", "Undo must restore the decoder warning")
        edit.changes.append(.title("Custom réunion · वार्षिक"))
        let renamed = MeetingSearchIndex(displayEdit:edit,previous:oldIndex,alias:false)
        check(renamed.meeting.title == "Custom réunion · वार्षिक" && score(renamed,"reunion",.meetings)>=4,
              "A manual title still wins and remains searchable")
        edit.changes.append(.title(""))
        check(MeetingSearchIndex(displayEdit:edit,previous:renamed,alias:false).meeting.title == "Annual report",
              "Resetting a title must select a current ordinary heading")
    }
}
