import Foundation

// This fixture has no user inputs and must only run inside a temporary sandbox.
@main enum LibrarySnapshotTests {
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw LibrarySnapshot.Failure.arguments }
        let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        guard root.lastPathComponent.hasPrefix("synthetic-library-") else { throw CocoaError(.fileReadUnknown) }
        let folder = root.appendingPathComponent("BuddyMeetings", isDirectory:true)
        let taskFolder = root.appendingPathComponent("BuddyBetaTasks",isDirectory:true)
        let history = MeetingHistory(directory:folder)
        let date = Date(timeIntervalSince1970:1_800_000_000)
        func record(_ number: Int, _ rows: [ReviewLine], partial: Bool = false) -> ReviewRecord {
            ReviewRecord(id:UUID(),date:date.addingTimeInterval(Double(number)*60),timeZone:"UTC",
                duration:8,expected:0,original:rows,isPartial:partial,gaps:partial ? ["gap-private-do-not-export"] : [],
                configuration:"configuration-private-do-not-export",inputRevision:"input-v1",measurements:[])
        }
        let sample = BetaSample.make(now:date,timeZone:TimeZone(secondsFromGMT:0)!)
        var complete = record(4,sample.original)
        complete.changes = sample.changes
        complete.revision = sample.revision
        complete.knownSpeakerIDs = sample.knownSpeakerIDs
        complete.summaryRevision = complete.revision
        complete.notesSource = complete.sourceRevision
        complete.summary = sample.validated
        complete.summarySources = sample.summarySources
        complete.overviewSources = sample.overviewSources
        try history.save(&complete)
        let task = MeetingSearchIndex(complete).group!.actions[0]
        let status = BetaTaskState(directory:taskFolder)
        precondition(status.applyConnectorChanges([(hit:task,expectedVersion:1,status:"done",version:2)]))
        let rows = [ReviewLine(id:"old-wording",start:0,end:1,text:"Old price should never appear.",person:"opaque-secret"),
                    ReviewLine(id:"unknown",start:2,end:3,text:"I will inspect the lens.",person:nil,sourceSpeakerID:"hidden-candidate"),
                    ReviewLine(id:"unclear",start:4,end:5,text:"It is on Monday.",person:"opaque-secret")]
        var edited = record(3,rows)
        edited.changes = [.turnText("old-wording","The corrected plan is to move the mirror."),.alias("opaque-secret","Tia")]
        edited.revision = 2
        edited.reviewItems = [SpeechReview(id:"private-review",category:"number",startMS:nil,endMS:nil,
            draft:"forbidden-draft",final:"forbidden-reading",nearby:["unclear"])]
        try history.save(&edited)
        var partial = record(2,[ReviewLine(id:"x",start:1,end:2,text:"The parcel is on the shelf.",person:nil)],partial:true)
        try history.save(&partial)
        var provisional = record(1,[ReviewLine(id:"y",start:nil,end:nil,text:"I will ship the parcel tomorrow.",person:"B")])
        try history.save(&provisional)
        let file = root.appendingPathComponent("snapshot.json")
        let report = try LibrarySnapshot.export(folder,to:file)
        precondition(report.meetings==4 && report.partial==1 && report.unknownSpeakers==2)
        precondition(report.actions==4 && report.taskLedgerPresent && report.actionsWithoutLedger==0)
        precondition(report.validatedOverviews==1 && report.uncertainWords==1 && report.excerptSummaries==2)
        precondition(report.pendingReviews==1 && report.withoutVerifiedOverview==3)
        let data=try Data(contentsOf:file)
        let all=String(decoding:data,as:UTF8.self)
        for s in ["forbidden-","opaque-secret","hidden-candidate","-private-do-not-export","Old price"] {
            precondition(!all.contains(s))
        }
        let output=try JSONSerialization.jsonObject(with:data) as! [String:Any]
        let meetings=output["meetings"] as! [[String:Any]]
        let actions=meetings[0]["actions"] as! [[String:Any]]
        precondition(actions[0]["id"] as? String == BetaExchange.actionID(task))
        precondition(actions[0]["status"] as? String == "done" && actions[0]["version"] as? Int == 2)
        let editedText=meetings[1]["transcript"] as! [[String:String]]
        precondition(editedText[0]["speaker"] == "Tia" && editedText[0]["text"] == "The corrected plan is to move the mirror.")
        precondition(editedText[1]["speaker"] == nil && editedText[1]["text"]!.contains("Speaker unknown"))
        precondition(editedText[2]["text"]!.contains("Wording uncertain"))
        precondition((meetings[1]["summary"] as! String).contains("[line-1]"))
        precondition((meetings[1]["summary"] as! String).hasPrefix("Pending speech review"))
        precondition((meetings[2]["title"] as! String).hasPrefix("[Partial]"))
        // An old complete recording gets the same local upgrade as the app.
        // The transcript-only card has a definite owner. Partial and uncertain
        // recordings are still excluded from assignments.
        let recovered = meetings[3]["actions"] as! [[String:Any]]
        precondition(recovered.count == 1 && recovered[0]["owner"] as? String == "Speaker 1")
        precondition((meetings[2]["actions"] as! [[String:Any]]).isEmpty)
        precondition((meetings[1]["actions"] as! [[String:Any]]).isEmpty)
        print("PASS · current text, reviewed aliases, unknown speaker, legacy recovery, partial, task identity and version, no private draft")
    }
}
