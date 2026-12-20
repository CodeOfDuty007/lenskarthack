import Foundation
import MeetingContract

/// Standalone host checks. No microphone, user profiles, names or files required.
@main enum VoiceTests {
    static func check(_ passed: Bool, _ reason: String) {
        if !passed { print("FAIL \(reason)"); exit(1) }
    }

    static func vector(_ x: Float = 1, _ y: Float = 0) -> [Float] {
        [x, y] + Array(repeating: Float(0), count: 510)
    }
    static func sample(_ x: Float = 1, _ y: Float = 0) -> VoiceSample {
        VoiceSample(vectors: [vector(x,y), vector(x,y)], turnIDs: ["turn"])!
    }

    static func names() {
        let positives = [
            ("Hi, I'm Anil Sharma. I'll bring a projector.", "Anil Sharma"),
            ("My name is uma.", "Uma"), ("My name’s Noor.", "Noor"),
            ("I’m AJ.", "AJ"), ("This is RIA speaking.", "RIA"),
            ("Hi, I'm Adrian.", "Adrian"), ("I’m Ahmed.", "Ahmed"),
            ("I am Nina French.", "Nina French"), ("I'm Ming.", "Ming"),
            ("My name is Sana Fleming.", "Sana Fleming"),
            ("Hello everyone! I am Riya, from design.", "Riya"),
            ("This is Reema speaking.", "Reema"), ("Hi, this is Jay.", "Jay"),
            ("Namaste, mera naam Kriti hai. Kal milte hain.", "Kriti"),
            ("Main Suresh bol raha hoon.", "Suresh"), ("Main Isha hoon.", "Isha"),
            ("मेरा नाम निशा है।", "निशा"), ("मैं अनिल हूँ।", "अनिल"),
            ("मैं रिया हूँ।", "रिया"), ("मेरा नाम रिया शर्मा है।", "रिया शर्मा"),
            ("नमस्ते। मैं रीमा बोल रही हूँ।", "रीमा")
        ]
        for (phrase, name) in positives {
            let got = VoiceNames.introducedName(in: phrase)
            check(got == name, "expected \(name) from \(phrase), got \(String(describing: got))")
        }
        for phrase in ["Send the report to Jay.", "This is Priya’s task.", "Anil, can you help?",
                       "निशा कल आएंगी।", "Main tumse baat karunga.", "My name is not Alex.",
                       "Hi, I am Ready.", "I'm working.", "I am in Delhi.", "Main busy hoon.",
                       "She said I'm Josh.", "This is the agenda.", "I am Going.", "I'm happy.",
                       "I’m Canadian.", "I am Excited.", "Hello, this is Important.",
                       "Hello, this is Important News.", "I'm Very Excited.", "I am QA.",
                       "I'm CEO.", "This is HR speaking.", "I am Project Manager.",
                       "I am Leaving.", "My name is Missing.", "Main Engineer hoon.", "मैं उत्साहित हूँ।", "मैं भारतीय हूँ।",
                       "I am Uma's assistant.", "I'm from India.", "I'm A Designer.", "I'm Hi, Noor.",
                       "हाँ, मैं तैयार हूँ।", "“My name is Ravi.”", "Whose name is Mira?"] {
            check(VoiceNames.introducedName(in: phrase) == nil, "false introduction from \(phrase)")
        }
        check(VoiceNames(introductions: ["a":["Mira"],"b":["mira"]]).names.isEmpty, "duplicate name")
        check(VoiceNames(introductions: ["a":["Mira","Tia"]]).names.isEmpty, "conflicting introductions")
        check(VoiceNames(introductions: ["a":["Mira"]], matches: ["a":"Tia"]).names.isEmpty, "voice conflict")
        let conflict = VoiceNames(introductions: ["a":["Mira"], "b":["mira"], "c":["Ria","Ria"]],
                                  matches: ["b":"Tia", "c":"Ria"])
        check(conflict.names == ["c":"Ria"] && conflict.origins == ["c":"introduction"],
              "a disputed label still makes a second claim ambiguous")
        let disputed = VoiceNames(introductions: ["a":["Mira"]], matches: ["a":"Tia","b":"mira"])
        check(disputed.names.isEmpty && disputed.origins.isEmpty, "conflict also withholds a remembered name")
        print("PASS introductions, mentions, disputes and duplicate names")
    }

    static func windows() {
        func turn(_ id: String, _ start: Int, _ stop: Int, overlap: Bool = false) -> Turn {
            Turn(id: id, startMS: start, endMS: stop, wordIDs: ["1","2","3"], text: "A quiet day.",
                 speakerID: SpeakerID(rawValue: id), status: .resolved, overlap: overlap)
        }
        let activity = DiarizationSegment(localSpeaker: "97", startMS: 0, endMS: 12_000)
        let count = 12_000 * 16
        let single = VoiceWindows.candidates(turns: [turn("abc", 0, 6_000)], segments: [activity], sampleCount: count)
        check(single["abc"]?.count == 2 && single["abc"]?.first?.cluster == "97", "map by time, not label")
        let other = Turn(id:"second", startMS:6_000, endMS:12_000, wordIDs:["4","5","6"],
                         text:"A long answer.", speakerID:.init(rawValue:"abc"), status:.resolved)
        let separate = VoiceWindows.candidates(turns:[turn("abc",0,6_000),other],
                                              segments:[activity],sampleCount:count)["abc"] ?? []
        check(separate.count == 2 && Set(separate.map(\.turn)).count == 2 &&
              separate.allSatisfy { $0.span.count == 5_000 && $0.span.lowerBound >= 120 &&
                  $0.span.upperBound <= 11_880 }, "independent longer examples with edge margin")
        let lone = VoiceWindows.candidates(turns:[turn("abc",0,10_544)],
                                          segments:[activity],sampleCount:count)["abc"] ?? []
        let spans = lone.map(\.span).sorted { $0.lowerBound < $1.lowerBound }
        check(spans.count == 3 && spans[0].lowerBound >= 120 && spans[2].upperBound <= 10_424 &&
              !spans[0].overlaps(spans[1]) && !spans[1].overlaps(spans[2]),"one long utterance yields independent clips")
        let collision = VoiceWindows.candidates(turns: [turn("abc",0,6_000),turn("def",6_000,12_000)],
                                                 segments: [activity], sampleCount: count)
        check(collision.isEmpty, "shared cluster")
        for bad in [turn("abc", 0, 6_000, overlap: true), turn("abc", 0, 1_000)] {
            check(VoiceWindows.candidates(turns: [bad], segments: [activity], sampleCount: count).isEmpty,
                  "overlap or short recording")
        }
        for level: Float in [0, 0.1, 1, .nan] {
            check(!VoiceWindows.usable(Array(repeating: level, count: 40_000)[...]), "noise/silence/clipping")
        }
        let changing = (0..<40_000).map { Float($0 / 640 % 5 + 1) * 0.02 }
        check(VoiceWindows.usable(changing[...]), "nonstationary signal")
        print("PASS overlapping, short, silent, clipped and ambiguous voice handling")
    }

    static func matching() {
        let a = RememberedVoice(name: "A", sample: sample())
        let b = RememberedVoice(name: "B", sample: sample(0,1))
        check(VoiceSample(vectors: [vector(), vector(0,1)], turnIDs:["t"]) == nil, "inconsistent speaker")
        check(VoiceSample(vectors: [vector(), vector(.nan,1)], turnIDs:["t"]) == nil, "malformed vector")
        check(VoiceSample(vectors: [vector()], turnIDs:["t"]) == nil, "single example")
        check(VoiceMatching.matches(["new":sample(0.95,0.2)], profiles: [b,a]) == ["new":"A"], "matched")
        check(VoiceMatching.matches(["new":sample(-1,0)], profiles: [b,a]).isEmpty, "unknown")
        check(VoiceMatching.matches(["x":sample(),"y":sample(0.99,0.03)], profiles: [a]).isEmpty, "fragments")
        let near = RememberedVoice(name: "Nearly", sample: sample(0.90,0.38))
        check(VoiceMatching.matches(["new":sample()], profiles: [near,a]).isEmpty, "small margin")
        // These two profiles are distinct enough to enroll. A mixed label
        // still clears the average and margin checks for A, although the
        // third passage is an exact match to the other person.
        let other = sample(0.64,0.768375)
        let c = RememberedVoice(name: "C", sample: other)
        let mixed = VoiceSample(vectors: [vector(),vector(),vector(0.64,0.768375)],
                                turnIDs: ["first","second","third"])!
        check(VoiceMatching.matches(["a":sample(),"c":other], profiles: [c,a]) == ["a":"A","c":"C"],
              "distinct known speakers remain eligible")
        for profiles in [[a,c],[c,a]] {
            check(VoiceMatching.matches(["merged":mixed], profiles: profiles).isEmpty,
                  "one passage matching a different saved person withholds the name")
        }
        check(VoiceMatching.matches(["x":sample(0.8,0.6),"y":sample(0.8,-0.6)], profiles: [a]).isEmpty,
              "separate labels cannot claim the same saved profile")
        print("PASS score floor, competing voice margin and fragment rejection")
    }

    @MainActor static func history() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("voices")
        let vault = VoiceMemory(directory: directory)
        let storage = MeetingHistory(directory: root.appendingPathComponent("history"), localNotes: true)
        let product = MeetingProduct(storage: storage, engine:"Test", availability:"Test", generator: { _ in
            throw CancellationError()
        })
        let adapter = HandoffAdapter(product: product, voices: vault)
        product.connect(start: { [weak adapter] id in adapter?.begin(id, configuration:"test") },
                        stop: { _ in }, clear: { [weak adapter] id in adapter?.clear(id) })
        @discardableResult func add(_ speaker: String, _ phrase: String,
                                     uncertain: Bool = false, imported: Bool = false) -> UUID {
            if product.phase != .idle { product.ready() }
            let id: UUID
            if imported {
                id = UUID()
                check(product.beginImport(id, recordedAt: Date()), "import start")
                adapter.begin(id, configuration: "test")
            } else {
                product.start()
                id = product.meetingID!
                product.recordingBegan(id)
                product.stop()
            }
            let mid = MeetingID(rawValue: id.uuidString)
            let sid = SpeakerID(rawValue: speaker)
            vault.receive([speaker:sample()], for: id)
            let turn = Turn(id:"turn", startMS:0, endMS:6_000, wordIDs:["w"], text:phrase, speakerID:sid,
                            status:.resolved, wordReviewReasons: uncertain ? [.unclearWords] : [])
            let source = OriginalTranscript(meetingID:mid, status:.complete, durationMS:6_000,
                words:[Word(id:"w", text:phrase)], turns:[turn], speakerIDs:[sid], configurationID:"test")
            adapter.receive(.terminal(meetingID:mid, outcome:.complete(source)), id:id)
            check(product.phase == .done, "saved")
            return id
        }
        let first = add("first", "Hi, I'm Lena.")
        check(product.aliases == ["first":"Lena"], "detected introduction")
        product.rename("first", to:"Leena")
        check(product.displayName("first") == "Leena", "editable")
        let stored = try storage.load(first)
        check(stored.original.first?.person == "first" && stored.view.names["first"] == "Leena", "overlay")
        let json = String(decoding:try JSONEncoder().encode(stored), as: UTF8.self)
        check(!json.contains("vector") && !json.contains("centroid"), "vectors never reach history")
        check(!FileManager.default.fileExists(atPath: directory.path), "manual rename did not enroll")
        check(!vault.canRemember("first", meeting:first, verifiedTurns:[]), "edited voice cannot enroll")
        try vault.remember("first", meeting:first, verifiedTurns:["turn"], name:"Leena")
        check(vault.people.count == 1, "explicit enrollment")
        let reopened = VoiceMemory(directory:directory)
        reopened.refresh()
        check(reopened.people.first?.name == "Leena", "protected store readable")
        let second = add("other", "Please send the invoice.", imported:true)
        check(product.aliases == ["other":"Leena"] && product.record?.nameOrigins?["other"] == "voice",
              "later voice match on a different ID")
        product.clearSpeakerName("other")
        check(product.aliases.isEmpty, "can reject suggestion")
        product.undo()
        check(product.aliases == ["other":"Leena"], "can undo")
        check(!vault.canRemember("first", meeting:first, verifiedTurns:["turn"]), "temporary sample expired")
        let profile = vault.people.first!.id
        try vault.rename(profile, to:"Li")
        check(try storage.load(second).view.names["other"] == "Leena", "future-only rename")
        add("three", "My name is Nina.")
        check(product.aliases.isEmpty, "conflict with remembered voice")
        try vault.forget(profile)
        reopened.refresh()
        check(reopened.people.isEmpty, "forgotten profile stays gone on reopening")
        add("again", "The original voice has returned.")
        check(product.aliases.isEmpty, "a forgotten voice no longer matches clear speech")
        add("four", "I am Nina.", uncertain:true)
        check(product.aliases.isEmpty && vault.people.isEmpty, "forgotten and disputed words")
        add("five", "Please ask Nina.")
        check(product.aliases.isEmpty, "mention ignored")
        try vault.remember("five", meeting:product.meetingID!, verifiedTurns:["turn"], name:"Rita")
        try vault.forgetAll()
        reopened.refresh()
        check(reopened.people.isEmpty, "all deleted")
        print("PASS handoff, explicit consent, protected persistence, edits, future-only matches and deletion")
    }

    @MainActor static func partialHandoff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VoiceMemory(directory: root.appendingPathComponent("voices"))
        let storage = MeetingHistory(directory: root.appendingPathComponent("history"), localNotes: true)
        let product = MeetingProduct(storage: storage, engine: "Test", availability: "Test", generator: { _ in
            check(false, "partial transcript reached notes")
            throw CancellationError()
        })
        let adapter = HandoffAdapter(product: product, voices: vault)
        let owner = SpeakerID(rawValue: "speaker")
        let turns = [
            Turn(id: "turn", startMS: 0, endMS: 1_000, text: "Hi, I'm Lena.", speakerID: owner, status: .resolved),
            Turn(id: "crossing", startMS: 900, endMS: 2_100, text: "Check this.", speakerID: owner, status: .resolved),
            Turn(id: "after", startMS: 2_000, endMS: 3_000, text: "Thank you.", speakerID: owner, status: .resolved),
            Turn(id: "untimed", text: "Maybe.", speakerID: owner, status: .resolved)
        ]
        let lost = Gap(startMS: 1_000, endMS: 2_000, reason: .recognitionFailed)
        let capture = Gap(startMS: 3_000, endMS: 3_100, reason: .interruption)
        func deliver(_ gaps: [Gap], reported: [Gap] = []) throws {
            if product.phase != .idle { product.ready() }
            let id = UUID()
            check(product.beginImport(id, recordedAt: Date()), "partial import start")
            adapter.begin(id, configuration: "test")
            vault.receive(["speaker": sample()], for: id)
            check(vault.canRemember("speaker", meeting: id, verifiedTurns: ["turn"]), "temporary sample missing")
            let mid = MeetingID(rawValue: id.uuidString)
            let source = OriginalTranscript(meetingID: mid, status: .partial, durationMS: 3_100,
                words: [], turns: turns, speakerIDs: [owner], gaps: gaps, configurationID: "test")
            adapter.receive(.terminal(meetingID: mid, outcome: .partial(source, gaps: reported)), id: id)
            check(product.phase == .done && product.isPartial, "partial status")
            check(!product.notesBusy && product.notesPanel == nil && product.aliases.isEmpty, "notes or name suggested")
            check(!vault.canRemember("speaker", meeting: id, verifiedTurns: ["turn"]), "partial voice enrollment")
            let stored = try storage.load(id)
            check(stored.isPartial && stored.original == product.lines && stored.gaps == product.gaps, "saved partial")
        }
        try deliver([capture], reported: [capture, lost])
        check(product.gaps.count == 2 && product.gaps.contains("Transcription interrupted · 1000–2000 ms"),
              "timed gap or capture loss missing")
        for line in product.lines {
            let affected = line.id == "crossing" || line.id == "untimed"
            check(line.uncertainWords == affected && line.voiceUnclear == affected, "uncertainty escaped failed interval")
            if !affected { check(line.person == owner.rawValue, "lost a reliable speaker") }
        }
        try deliver([lost], reported: [lost, Gap(reason: .attributionFailed)])
        check(product.lines.allSatisfy(\.voiceUnclear) && !product.lines[0].uncertainWords, "second failure lost scope")
        try deliver([lost], reported: [lost, lost])
        check(product.lines.allSatisfy { $0.voiceUnclear && $0.uncertainWords }, "duplicate report hid invalid intervals")
        for invalid in [[lost, Gap(reason: .recognitionFailed)],
                        [lost, Gap(startMS: 1_500, endMS: 2_100, reason: .recognitionFailed)],
                        [lost, Gap(startMS: 100, endMS: 200, reason: .recognitionFailed)],
                        [Gap(startMS: 2_000, endMS: 3_101, reason: .recognitionFailed)],
                        [Gap(startMS: 400, endMS: 400, reason: .recognitionFailed)], []] {
            try deliver(invalid)
            check(product.lines.allSatisfy { $0.voiceUnclear && $0.uncertainWords }, "trusted malformed loss")
        }
        print("PASS timed and unknown recognition loss, retained speaker labels, no automatic notes or enrollment")
    }

    static func longMeetingPolicy() {
        typealias Policy = MeetingVoicePolicy
        func spans(_ lengths: [Int]) -> [DiarizationSegment] {
            lengths.enumerated().map {
                DiarizationSegment(localSpeaker: "s\($0.offset)", startMS: 0, endMS: $0.element)
            }
        }
        let threshold = 300 * 16_000
        check(!Policy.longMeeting(sampleCount: threshold - 1, mode: .automatic), "short meeting")
        check(Policy.longMeeting(sampleCount: threshold, mode: .automatic), "long meeting")
        check(!Policy.longMeeting(sampleCount: threshold, mode: .knownDiagnostic(3)), "retain fixed count")
        check(Policy.next([], long: true) == nil, "no alternate for no speech")
        check(Policy.next(spans([0,3]), long: true) == nil, "invalid duration")
        for initial in 1...3 {
            let checkSmall = Policy.next(spans(Array(repeating: 2000, count: initial)), long: true)
            check(checkSmall?.threshold == 0.60, "small groups always need comparison")
            check(checkSmall?.accepts(0) == false, "empty pass does not replace speech")
            for count in 1...30 {
                check(checkSmall?.accepts(count) == !Policy.useRegrouped(previous: count, next: initial),
                      "two-pass order preserves the small-group rule")
            }
        }
        for n in 4...20 {
            let equal = spans(Array(repeating: 9000, count: n))
            check(Policy.next(equal, long: true) == nil, "balanced groups only need one pass")
            check((Policy.next(equal, long: false)?.threshold == 0.72) == (n >= 5), "short policy retained")
        }
        let many = spans([90_000,200,200,200,200,200,200])
        let decision = Policy.next(many, long: true)
        check(decision?.threshold == 0.76, "high imbalance")
        check(decision?.accepts(2) == false && decision?.accepts(3) == true &&
              decision?.accepts(7) == false, "contraction floor and actual improvement")
        let veto = Policy.next(spans([30_000,30_000,30_000,100,100,100,100]), long: true)
        check(veto?.accepts(3) == false && veto?.accepts(4) == true, "preserve the effective speaker count")
        let split = many.flatMap { span in
            [DiarizationSegment(localSpeaker:span.localSpeaker, startMS:0, endMS:span.endMS / 2),
             DiarizationSegment(localSpeaker:span.localSpeaker, startMS:span.endMS / 2, endMS:span.endMS)]
        }
        check(Policy.next(split.reversed(), long: true) == decision, "order-independent occupancy")
    }

    static func longVoiceChecks() {
        typealias Review = LongMeetingVoiceCheck
        let frames = 400_000 * 16
        func span(_ id:String,_ start:Int,_ length:Int = 5_000) -> DiarizationSegment {
            .init(localSpeaker:id,startMS:start,endMS:start+length)
        }
        func plan(_ overlap:Int) -> Review {
            var rows = (0..<4).map { span("short",$0 * 6_000) }
            if overlap > 0 { rows.append(span("long",18_000,overlap)) }
            rows += (0..<5).map { span("long",30_000 + $0 * 6_000) }
            rows += (0..<3).map { span("other",70_000 + $0 * 6_000) }
            rows += (0..<4).map { span("guest\($0)",100_000 + $0 * 3_000,800) }
            return Review(rows,sampleCount:frames,mode:.automatic)!
        }
        func matches(_ review:Review, tie:Bool = false, disagree:Bool = false) -> Set<Review.Pair> {
            var examples = [Review.Window:[Float]]()
            for window in review.windows {
                let id = review.segments[window.index].localSpeaker
                if id == "other", !tie { examples[window] = vector(0,1) }
                else { examples[window] = vector(disagree && id == "short" ? -1 : 1) }
            }
            return review.matches(examples)
        }

        let active = plan(1_000), before = active.segments
        let first = matches(active)
        let repaired = active.applying(first.intersection(matches(active)))
        check(repaired.prefix(3).allSatisfy { $0.localSpeaker == "long" } &&
              before.dropFirst(3) == repaired.dropFirst(3), "only isolated intervals may move")
        check(zip(before,repaired).allSatisfy { $0.startMS == $1.startMS && $0.endMS == $1.endMS },
              "acoustic checks changed timing")
        check(active.applying(first.intersection(matches(active,disagree:true))) == before,
              "a single model changed a speaker")
        check(matches(active,tie:true).isEmpty, "tied evidence changed a speaker")
        check(matches(plan(3_000)).isEmpty, "co-speech conflict was ignored")
        check(matches(plan(0)).isEmpty, "a fully isolated voice would be erased")
        check(Review(before,sampleCount:frames,mode:.knownDiagnostic(7)) == nil, "fixed count was changed")
        check(Review(before,sampleCount:4_799_999,mode:.automatic) == nil, "short audio was rechecked")
        let many = (0..<102).map { span("group\($0/6)",$0*3_000,3_000) }
        check(Review(Array(many.prefix(96)),sampleCount:frames,mode:.automatic)?.windows.count == 96,
              "budget boundary")
        check(Review(many,sampleCount:frames,mode:.automatic) == nil, "partial sampling hides competitors")
        check(Review.permitted(lowPower:false,thermal:.fair) &&
              !Review.permitted(lowPower:true,thermal:.nominal) &&
              !Review.permitted(lowPower:false,thermal:.serious) &&
              !Review.permitted(lowPower:false,thermal:.critical), "energy bypass")
    }

    @MainActor static func main() throws {
        longMeetingPolicy()
        longVoiceChecks()
        names()
        check(!MeetingVoicePolicy.useMeetingModel(sampleCount: 799_999, mode: .automatic), "short model")
        check(MeetingVoicePolicy.useMeetingModel(sampleCount: 800_000, mode: .automatic), "meeting model")
        check(!MeetingVoicePolicy.useMeetingModel(sampleCount: 16_000_000, mode: .knownDiagnostic(3)), "preserve diagnostic")
        check(!MeetingVoicePolicy.needsSecondLook(4) && MeetingVoicePolicy.needsSecondLook(5), "second pass")
        check(MeetingVoicePolicy.useRegrouped(previous: 8, next: 5), "moderate reduction")
        check(!MeetingVoicePolicy.useRegrouped(previous: 8, next: 2), "excess reduction")
        check(!MeetingVoicePolicy.useRegrouped(previous: 5, next: 5), "no difference")
        windows()
        matching()
        try history()
        try partialHandoff()
    }
}
