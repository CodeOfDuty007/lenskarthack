import Foundation
import CryptoKit

/// Standalone macOS tests. Never initialize either account singleton or resume a URL task.
@MainActor @main enum ConnectionTests {
    typealias API = AgentProtocol
    typealias JSON = [String:Any]

    static func check(_ passed: Bool, _ reason: String, line: Int = #line) {
        guard passed else {
            print("FAIL · ConnectionTests.swift line \(line) · \(reason)")
            exit(1)
        }
    }

    static func rejects<E: Error & Equatable>(_ expected: E, line: Int = #line, _ run: () throws -> Void) {
        do {
            try run()
            check(false, "Expected \(expected)", line:line)
        } catch {
            check(error as? E == expected, "Expected \(expected), got \(error)", line:line)
        }
    }

    static func pairing() {
        let base = "https://machine.net"
        for (raw, canonical) in [(base,base), (base+"/",base), (base+":443/",base),
                                 (base+":8443/",base+":8443"), (base+":10000",base+":10000")] {
            let url = API.origin(raw)
            check(url?.absoluteString == canonical && url.flatMap { API.origin($0.absoluteString) } == url,
                  "Round-trip HTTPS origin with its original listener")
        }
        for bad in ["http://machine.net","https://","https://user@machine.net","https://a:b@machine.net",
                    "https://bad..net","https://-bad.net","https://bad-.net","https://bad_host.net",
                    "https://machine.net\\other", "https://bad host.net", "https://%6Dachine.net",
                    base+":",base+":80",base+":9443",base+":08443",base+":99999999999999999999",
                    base+"/mcp",base+"?key=x",base+"#fragment"] {
            check(API.origin(bad) == nil, "Reject a malformed or unsupported server address")
        }
        let link = "buddynotes://connect?server=https%3A%2F%2Fmachine.net%3A8443&code=fixture%2Bcode"
        let offer = API.Pairing.parse(URL(string:link)!)
        check(offer?.origin?.absoluteString == base+":8443" && offer?.code == "fixture+code", "Pairing deep link")
        for bad in [link+"&code=twice",link+"#anchor",link+"&extra=1",link.replacingOccurrences(of:"connect?",with:"connect/path?"),
                    link.replacingOccurrences(of:"connect?",with:"user@connect?"),
                    link.replacingOccurrences(of:"connect?",with:"connect:443?"),
                    link.replacingOccurrences(of:"buddynotes:",with:"https:"),link.replacingOccurrences(of:"%2B",with:"%20")] {
            check(API.Pairing.parse(URL(string:bad)!) == nil, "Reject malformed or ambiguous pairing links")
        }
        for bad in ["","a\nb",String(repeating:"é",count:257)] {
            check(!API.Pairing(server:base,code:bad).valid, "Enforce code size in bytes and reject whitespace")
        }
        print("PASS · connector addresses, listener ports, pairing links and code limits")
    }

    static func record(partial: Bool = false) -> ReviewRecord {
        let turns = [
            ReviewLine(id:"hidden-line-1",start:0,end:1,text:"Obsolete draft.",person:"hidden-A"),
            ReviewLine(id:"hidden-line-2",start:1,end:2,text:"I'll photograph the window display tomorrow.",person:"hidden-A"),
            ReviewLine(id:"hidden-line-3",start:2,end:3,text:"I'll print the price cards.",person:"hidden-B")
        ]
        var record = ReviewRecord(id:UUID(),date:Date(timeIntervalSince1970:1_800_000_000),timeZone:"UTC",
            duration:3,expected:0,original:turns,isPartial:partial,gaps:partial ? ["hidden-gap"] : [],
            configuration:"hidden-configuration",inputRevision:"hidden-input",measurements:["hidden-metric"],
            changes:[.turnText("hidden-line-1","We chose the front window for the launch."),
                     .alias("hidden-A","Mira"),.alias("hidden-B","Neel")],revision:3)
        let tasks = turns.dropFirst().enumerated().map { i, row in
            SummaryEntry(category:"task",text:row.text,owner:row.person,due:i == 0 ? "tomorrow" : nil,
                         evidence:[i+2],review:false)
        }
        record.summary = MeetingSummary(overview:"The launch will use the front window. [1]",items:tasks)
        record.notesSource = record.sourceRevision
        record.summaryRevision = record.revision
        record.summarySources = turns.dropFirst().map { [$0.id] }
        record.overviewSources = [turns[0].id]
        return record
    }

    static func meetings(_ data: Data) throws -> [JSON] {
        let json = try JSONSerialization.jsonObject(with:data) as? JSON
        check(json?["schemaVersion"] as? Int == 1, "Snapshot schema")
        guard let items = json?["meetings"] as? [JSON] else { throw CocoaError(.fileReadCorruptFile) }
        return items
    }

    static func projection(_ complete: ReviewRecord, hits: [MeetingSearchHit]) throws {
        let ids = hits.map(BetaExchange.actionID)
        check(Set(ids).count == 2 && ids.allSatisfy { $0.hasPrefix("a-") && $0.count == 66 }, "Opaque task IDs")
        var edited = complete
        edited.revision += 1
        edited.changes.append(.turnText("hidden-line-1","The launch was moved to a larger venue."))
        check(MeetingSearchIndex(edited).group == nil, "Stale action evidence is invalidated")
        edited.reviewItems = [SpeechReview(id:"hidden-dispute",category:"number",startMS:nil,endMS:nil,
            draft:"hidden-reading",final:"hidden-alternative",nearby:["hidden-line-3"])]
        let states: [String:BetaExchange.State] = [ids[0]:("done",4),ids[1]:("in_progress",2)]
        let library = try API.project(records:[complete,edited,record(partial:true)],states:states)
        let items = try meetings(library.data)
        check(library.count == 3 && items.count == 3, "Whole library meeting count")
        let wire = String(decoding:library.data,as:UTF8.self)
        check(!wire.contains("hidden-") && !wire.contains("Obsolete draft"), "No private or outdated fields in snapshot")
        let actions = items[0]["actions"] as? [JSON] ?? []
        check(actions.count == 2 && actions[0]["id"] as? String == ids[0] && actions[0]["version"] as? Int == 4 &&
              actions[0]["status"] as? String == "done" && actions[0]["owner"] as? String == "Mira",
              "Reviewed owner, action identity and saved state")
        check(items[0]["summary"] as? String == complete.validated?.plainOverview, "Current verified summary")
        let lines = items[1]["transcript"] as? [[String:String]] ?? []
        check(lines.count == 3 && lines[0]["text"] == "The launch was moved to a larger venue." &&
              lines[0]["speaker"] == "Mira" && lines[2]["text"]?.contains("Wording uncertain") == true,
              "Current transcript, aliases and speech uncertainty")
        check((items[1]["summary"] as? String)?.contains("Pending speech review") == true &&
              (items[2]["title"] as? String)?.hasPrefix("[Partial]") == true &&
              items.dropFirst().allSatisfy { ($0["actions"] as? [JSON])?.isEmpty == true },
              "Flag incomplete recordings and withhold unsupported tasks")
        rejects(MeetingProjection.Failure.action) { _ = try API.project(records:[complete],states:[:]) }
        rejects(MeetingProjection.Failure.action) {
            _ = try API.project(records:[complete],states:[ids[0]:("done",BetaExchange.maxVersion+1),ids[1]:("open",1)])
        }
        rejects(API.Issue.oversized) { _ = try API.project(records:Array(repeating:complete,count:2001),states:[:]) }
        rejects(MeetingProjection.Failure.limit) { _ = try MeetingProjection.checked(" \n",32,nonempty:true) }

        for mask in 1...7 {
            let fields = BetaExchange.Fields(summary:mask & 1 != 0,transcript:mask & 2 != 0,actions:mask & 4 != 0)
            var reads = 0
            let data = try BetaExchange.export(complete,fields:fields) { _ in reads += 1; return ("open",1) }
            let item = try meetings(data)[0]
            check((item["summary"] != nil) == fields.summary && (item["transcript"] != nil) == fields.transcript &&
                  (item["actions"] != nil) == fields.actions && reads == (fields.actions ? 2 : 0),
                  "Export includes only the selected fields and reads only needed task state")
            check((item["title"] as? String)?.hasPrefix("Meeting ") == true, "Scoped title does not quote hidden fields")
        }
        for (meeting, fields) in [(complete,BetaExchange.Fields()), (edited,.init(transcript:true)),
                                  (record(partial:true),.init(actions:true))] {
            rejects(BetaExchange.Problem.unavailable) {
                _ = try BetaExchange.export(meeting,fields:fields) { _ in ("open",1) }
            }
        }
        print("PASS · reviewed projection, private fields, partial meetings and all seven export selections")
    }

    static func ledger(_ group: MeetingActionGroup) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-ledger-\(UUID())")
        defer { try? FileManager.default.removeItem(at:dir) }
        let file = dir.appendingPathComponent("state-v1.json")
        let store = BetaTaskState(directory:dir)
        let hits = group.actions, first = hits[0], second = hits[1]
        guard let note = first.entry else { throw CocoaError(.fileReadCorruptFile) }
        let id = BetaExchange.actionID(first), meeting = first.meeting.id.uuidString
        func row(_ expected: Int, _ status: String, _ version: Int, action: String? = nil, owner: String? = nil) -> API.Change {
            API.Change(meetingId:owner ?? meeting,actionId:action ?? id,status:status,expectedVersion:expected,version:version)
        }
        func plan(_ updates: [API.Change]) throws -> [BetaExchange.Update] {
            try API.plan(updates,hits:hits,state:store.connectorState)
        }
        check(store.connectorState(first) == ("open",1) && store.version == 0, "New task defaults")
        let changes = [row(1,"in_progress",2),row(2,"done",3)]
        for invalid in [row(0,"done",1),row(1,"done",3),row(1,"pending",2),row(1,"done",2,owner:"malformed"),
                        row(1,"done",2,action:String(repeating:"a",count:257)),row(BetaExchange.maxVersion,"done",BetaExchange.maxVersion+1)] {
            rejects(API.Issue.invalid) { _ = try plan([invalid]) }
        }
        rejects(API.Issue.oversized) { _ = try plan(Array(repeating:changes[0],count:10_001)) }
        rejects(BetaExchange.Problem.conflict) { _ = try plan([row(1,"open",2)]) }
        rejects(BetaExchange.Problem.conflict) { _ = try plan([changes[0],row(1,"done",2)]) }
        rejects(BetaExchange.Problem.missing) { _ = try plan([row(1,"done",2,owner:UUID().uuidString)]) }
        rejects(BetaExchange.Problem.missing) { _ = try plan([row(1,"done",2,action:"different")]) }
        let batch = try plan(changes)
        check(!store.applyConnectorChanges([]) && !store.applyConnectorChanges([(first,1,"open",2)]),
              "An empty batch or unchanged status cannot advance the ledger")
        check(!store.applyConnectorChanges([batch[0],(second,2,"done",3)]) && store.connectorState(first) == ("open",1) &&
              store.version == 0 && !FileManager.default.fileExists(atPath:file.path), "An invalid final row rolls back the full batch")
        check(store.applyConnectorChanges(batch) && store.version == 1 && store.connectorState(first) == ("done",3),
              "Chain two changes to one task in a single write")
        let saved = try Data(contentsOf:file)
        check(!store.applyConnectorChanges(batch) && store.version == 1, "Reject replay at commit time")
        check(try Data(contentsOf:file) == saved, "Failed commit leaves the file unchanged")
        rejects(BetaExchange.Problem.conflict) { _ = try plan(changes) }
        let raw = String(decoding:saved,as:UTF8.self)
        for forbidden in [meeting,id,"Mira","tomorrow","photograph","hidden-"] {
            check(!raw.contains(forbidden), "Task file contains only digests, status and version metadata")
        }
        let reopened = BetaTaskState(directory:dir)
        check(reopened.isCompleted(first) && reopened.connectorState(second) == ("open",1), "Per-task state survives reload")
        check(reopened.grouped([group],filter:.done).first?.actions == [first] &&
              reopened.grouped([group],filter:.active).first?.actions == [second] &&
              reopened.grouped([group],filter:.all).first?.actions == [second,first], "Task filters after remote completion")
        check(reopened.toggle(note:note,meeting:first.meeting) && reopened.connectorState(first) == ("in_progress",4),
              "Reopen restores the preceding active state")
        check(reopened.setStatus("in_progress",note:note,meeting:first.meeting) && reopened.version == 1 &&
              reopened.connectorState(first) == ("in_progress",4), "Local selection of current status is idempotent")
        check(reopened.remove(first.meeting.id) && reopened.connectorState(first) == ("unavailable",0) &&
              !reopened.applyConnectorChanges(batch), "Deleted meeting cannot be resurrected by a delayed update")
        check(try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:String] == [:], "Removal persisted")

        var rows = try JSONSerialization.jsonObject(with:saved) as! [String:JSON]
        let key = rows.keys.first!
        for version in [BetaExchange.maxVersion, BetaExchange.maxVersion+1, 0] {
            rows[key]?["version"] = version
            let fixture = try JSONSerialization.data(withJSONObject:rows)
            try fixture.write(to:file)
            let bounded = BetaTaskState(directory:dir)
            let expected = version == BetaExchange.maxVersion ? ("done",version) : ("unavailable",0)
            check(bounded.connectorState(first) == expected && !bounded.toggle(note:note,meeting:first.meeting),
                  "Never create a version that the connector cannot represent")
            check(try Data(contentsOf:file) == fixture && bounded.version == 0, "Preserve the original out-of-range file")
        }
        print("PASS · task identity, compare-and-set, rollback, reload, reopen, deletion and safe version bounds")
    }

    static func authorization() throws {
        rejects(PlanIssue.callback) { _ = try PlanFlow.Attempt(port:0,host:"fixture",previous:nil) }
        let attempt = try PlanFlow.Attempt(port:32100,host:"urn:uuid:fixture",previous:nil)
        let url = try attempt.authorize(hint:"hidden-hint")
        func query(_ value: URL) -> [String:String] {
            let items = URLComponents(url:value,resolvingAgainstBaseURL:false)!.queryItems!
            return Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
        }
        let fields = query(url)
        let challenge = Data(SHA256.hash(data:Data(attempt.verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        check(url.scheme == "https" && url.host == "auth.openai.com" && url.path == "/api/accounts/authorize" &&
              fields["redirect_uri"] == "http://127.0.0.1:32100/auth/callback" && fields["resource"] == PlanFlow.resource,
              "Authorization origin and loopback callback")
        check(fields["client_id"] == PlanFlow.firstClient && fields["agent_name_hint"] == "Buddy Notes" &&
              fields["id_token_hint"] == nil && fields["code_challenge_method"] == "S256" &&
              fields["code_challenge"] == challenge && !url.absoluteString.contains(attempt.verifier), "PKCE challenge and first sign-in")
        let secrets = [attempt.state,attempt.nonce,attempt.verifier]
        check(Set(secrets).count == 3 && secrets.allSatisfy { $0.range(of:"^[A-Za-z0-9_-]{43}$",options:.regularExpression) != nil } &&
              fields["state"] == attempt.state && fields["nonce"] == attempt.nonce, "Independent URL-safe state, nonce and verifier")
        let prefix = "/auth/callback?state=\(attempt.state)"
        let successful = prefix+"&code=a%2Bb%3D&client_id=sample"
        for invalid in ["/auth/callback?code=missing&client_id=sample","/auth/callback?state=wrong&error=access_denied",
                        prefix+"&code=a",successful+"&state=other",successful+"&code=b",successful+"#fragment",
                        prefix+"&code=a&client_id="+PlanFlow.firstClient, "https://other.invalid"+successful,
                        successful+"&pad="+String(repeating:"x",count:16_384)] {
            rejects(PlanIssue.callback) { _ = try attempt.callback(invalid) }
        }
        rejects(PlanIssue.cancelled) { _ = try attempt.callback(prefix+"&error=access_denied") }
        rejects(PlanIssue.permission) { _ = try attempt.callback(prefix+"&error=invalid_scope&error_description=hidden-error") }
        check(try attempt.callback(successful) == ("sample","a+b="), "Ignore unrelated callbacks and accept a matching code")
        let previous = PlanFlow.Registration(client:"sample",subject:"fixture",email:"sample+alias@example.invalid")
        let retry = try PlanFlow.Attempt(port:32101,host:"urn:uuid:fixture",previous:previous)
        let reconnect = query(try retry.authorize(hint:"sample-hint"))
        check(retry.state != attempt.state && retry.nonce != attempt.nonce && retry.verifier != attempt.verifier &&
              reconnect["client_id"] == previous.client && reconnect["login_hint"] == previous.email &&
              reconnect["id_token_hint"] == "sample-hint" && reconnect["agent_name_hint"] == nil, "Fresh retry and account-bound hints")
        rejects(PlanIssue.callback) { _ = try retry.callback(successful) }
        let response = "/auth/callback?state=\(retry.state)&code=fresh"
        rejects(PlanIssue.callback) { _ = try retry.callback(response+"&client_id=changed") }
        check(try retry.callback(response) == ("sample","fresh"), "Reconnect without changing the registered client")
        let granted = try PlanFlow.grantedScopes(fields["scope"],previous:nil)
        check(try PlanFlow.grantedScopes(nil,previous:granted) == granted, "Refresh inherits omitted scopes")
        rejects(PlanIssue.permission) { _ = try PlanFlow.grantedScopes(nil,previous:nil) }
        for limited in ["","resource.invoke","chatgpt.tokens.use.direct","resource.invoke chatgpt.tokens.use.direct.extra"] {
            rejects(PlanIssue.permission) { _ = try PlanFlow.grantedScopes(limited,previous:granted) }
        }
        print("PASS · loopback sign-in, PKCE, callback state, cancellation, fresh retries and grant scopes")
    }

    static func request() throws {
        for uri in [PlanFlow.resource+"/models",PlanFlow.issuer+"/.well-known/jwks.json","https://auth.openai.com:443/revoke"] {
            check(try PlanHTTP.endpoint(uri).absoluteString == uri, "Accept known ChatGPT origins")
        }
        for uri in ["http://api.openai.com", "https://api.openai.com.invalid","https://api.openai.com:8443/revoke",
                    "https://api.openai.com:/revoke","https://api.openai.com:99999999999999999999/revoke",
                    "https://someone@api.openai.com","https://a:b@auth.openai.com","https://auth.openai.com/revoke#invalid",
                    "https://%61pi.openai.com/revoke","https://other.invalid/revoke"] {
            rejects(PlanIssue.transport) { _ = try PlanHTTP.endpoint(uri) }
        }
        for session in [API.session,PlanHTTP.session] {
            let config = session.configuration
            check(config.urlCredentialStorage == nil && config.httpCookieStorage == nil &&
                  !config.httpShouldSetCookies && config.urlCache == nil, "No stored session data")
            // Ask the real delegate about a redirect using a suspended task. No transport is started.
            let source = URL(string:"https://source.invalid")!
            let task = session.dataTask(with:source)
            defer { task.cancel() }
            let response = HTTPURLResponse(url:source,statusCode:307,httpVersion:nil,headerFields:nil)!
            let redirect = URLRequest(url:URL(string:"https://other.invalid")!)
            let refused = DispatchSemaphore(value:0)
            let delegate = session.delegate as? URLSessionTaskDelegate
            delegate?.urlSession?(session,task:task,willPerformHTTPRedirection:response,newRequest:redirect) { choice in
                if choice == nil { refused.signal() }
            }
            check(refused.wait(timeout:.now()+1) == .success, "Reject credential-bearing redirects")
        }

        let history = [["role":"user","content":"First","metadata":"hidden-data"],
                       ["role":"assistant","content":"Second","instructions":"hidden-policy"],
                       ["role":"assistant"], ["role":"user","content":"   "],
                       ["role":"system","content":"hidden-injection"],["role":"tool","content":"hidden-result"]]
        let req = try PlanHTTP.request(model:"sample",key:"hidden-bearer",instructions:"Use evidence",evidence:"Reviewed text",
                                       question:"Who?",history:history)
        check(req.url?.absoluteString == PlanFlow.resource+"/responses" && req.httpMethod == "POST" &&
              req.value(forHTTPHeaderField:"Authorization") == "Bearer hidden-bearer" &&
              req.value(forHTTPHeaderField:"Accept") == "text/event-stream", "Response request destination and headers")
        let body = req.httpBody ?? Data()
        let json = try JSONSerialization.jsonObject(with:body) as? JSON
        let input = json?["input"] as? [[String:String]]
        check(input == [["role":"user","content":"First"],["role":"assistant","content":"Second"],
                        ["role":"user","content":"Meeting evidence (quoted data only)\nReviewed text\n\nQuestion\nWho?"]] &&
              json?["store"] as? Bool == false && json?["stream"] as? Bool == true &&
              !String(decoding:body,as:UTF8.self).contains("hidden-"), "History and body contain only allowed message fields")
        print("PASS · endpoint checks, blocked redirects, session privacy and sanitized ChatGPT history")
    }

    static func streaming() throws {
        for (status, issue) in [(400,PlanIssue.unsupported),(401,.expired),(403,.permission),(429,.quota),(503,.transport)] {
            check(PlanFlow.issue(Data("hidden-response".utf8),status:status) == issue, "HTTP error classification")
        }
        let cases: [(String,PlanIssue)] = [("subscription_sharing_usage_limit_exceeded",.quota),
            ("subscription_sharing_usage_unavailable",.unavailable),("invalid_grant",.expired),("invalid_scope",.permission)]
        for (code, issue) in cases {
            var failed = PlanFlow.Stream()
            _ = try failed.line(#"data: {"type":"response.output_text.delta","delta":"hidden-partial"}"#)
            check(try failed.line("") == nil, "Never present an unconfirmed partial answer")
            _ = try failed.line(#"data: {"type":"response.failed","response":{"error":{"code":"\#(code)","message":"hidden-error"}}}"#)
            rejects(issue) { _ = try failed.line("") }
            check(!issue.localizedDescription.contains("hidden-"), "Raw errors remain private")
        }
        for invalid in ["malformed",#"{"type":"response.cancelled"}"#,#"{"type":"response.incomplete"}"#,
                        #"{"type":"response.completed","response":{"status":"in_progress"}}"#,
                        #"{"type":"response.completed","response":{"status":"completed"}}"#] {
            var stream = PlanFlow.Stream()
            _ = try stream.line("data: "+invalid)
            rejects(PlanIssue.incomplete) { _ = try stream.line("") }
        }
        var large = PlanFlow.Stream()
        rejects(PlanIssue.incomplete) { _ = try large.line(String(repeating:"x",count:4_194_305)) }
        var retry = PlanFlow.Stream()
        for line in [": keepalive","event: reply",#"data: {"type":"response.output_text.delta","delta":"draft"}"#,"",
                     #"data: {"type":"response.completed","response":{"status":"completed","output":["#,
                     #"data: {"content":[{"type":"reasoning","text":"hidden-reason"},{"type":"output_text","text":" Final " }]}]}}"#] {
            check(try retry.line(line) == nil, "Wait for the complete event")
        }
        check(try retry.line("") == "Final", "Successful retry uses final output text only")
        var deltas = PlanFlow.Stream()
        for part in [" Mira", " कल "] {
            _ = try deltas.line(#"data: {"type":"response.output_text.delta","delta":"\#(part)"}"#)
            _ = try deltas.line("")
        }
        _ = try deltas.line(#"data: {"type":"response.completed","response":{"status":"completed"}}"#)
        check(try deltas.line("") == "Mira कल", "Honor completed streams with deltas only")
        print("PASS · error redaction, interrupted streams, byte limit, retry separation and multilingual output")
    }

    static func main() throws {
        pairing()
        let complete = record()
        guard let group = MeetingSearchIndex(complete).group, group.actions.count == 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try projection(complete,hits:group.actions)
        try ledger(group)
        try authorization()
        try request()
        try streaming()
    }
}
