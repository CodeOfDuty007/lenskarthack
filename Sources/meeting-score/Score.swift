import Foundation
import MeetingContract
import SpeechPipeline
import SpeechText
import SpeakerAttribution

struct Reference: Decodable {
    struct Contribution: Decodable {
        struct Span: Decodable { let startMS, endMS: Int }
        let speaker, text: String
        let sample: Bool
        let fragmentIDs: [TurnID]
        let consequential: [Span]
    }
    struct Phrase: Decodable { let phraseEndMS: Int; let firstCorrectMS: Int? }
    let meetingUUID: UUID
    let turns: [Contribution]
    let labelMap: [String: String]
    let captions: [Phrase]
    let protectedWords: Set<String>?
    // Optional explicit hypothesis slice for boundary turns and insertions.
    let sampleWordIDs: [WordID]?
}

enum Invalid: Error {
    case meeting, mapping, evidence, clock, sample
}

struct Score: Encodable {
    struct Check: Encodable {
        enum Status: String, Encodable { case PASS, FAIL, UNVERIFIED }
        let id: String
        let status: Status
        let observer: String
    }

    struct Rate: Encodable {
        let correct, total: Int
        let rate: Double
        init(_ counts: TurnRate) {
            correct = counts.correct
            total = counts.total
            rate = Double(correct) / Double(total)
        }
    }

    let meetingUUID: UUID
    let durationMS, gaps, detectedSpeakers, expectedSpeakers: Int
    let referenceWords, substitutions, deletions, insertions: Int
    let wordErrorRate: Double?
    let equivalenceMap = WordErrorScorer.version
    let perSpeaker: [String: Rate]
    let overall: Rate
    let weakestSpeaker: String
    let missing, unresolved, wrongLabel, overlapFragments: Int
    let consequentialSpans, criticalTurnsWithSpeakerErrors: Int
    let captionDelayMS: [Int?]
    let withinThreeSeconds, missedCaptions: Int
    let captionPass: Bool?
    let stopToVisibleMS: [String: Int]
    let totalVisibleMS: Int?
    let checks: [Check]

    init(_ t: OriginalTranscript, _ trace: RunTrace.Report, _ ref: Reference) throws {
        guard t.revision == 1, trace.meetingUUID == ref.meetingUUID,
              UUID(uuidString: t.meetingID.rawValue) == ref.meetingUUID else { throw Invalid.meeting }
        meetingUUID = ref.meetingUUID
        if let counts = trace.counts, counts != RunTrace.Counts(t) { throw Invalid.evidence }
        durationMS = t.durationMS
        gaps = t.gaps.count
        detectedSpeakers = Set(t.speakerIDs).count
        let people = Set(ref.turns.map(\.speaker)).sorted()
        expectedSpeakers = people.count
        guard !people.isEmpty, people.allSatisfy({ $0.utf8.count == 1 && ("A"..."Z").contains($0) }),
              Set(ref.labelMap.values).isSubset(of: people),
              Set(ref.labelMap.values).count == ref.labelMap.count,
              Set(ref.labelMap.keys).isSubset(of: t.speakerIDs.map(\.rawValue)),
              detectedSpeakers == t.speakerIDs.count else { throw Invalid.mapping }
        guard Set(t.turns.map(\.id)).count == t.turns.count,
              Set(t.words.map(\.id)).count == t.words.count,
              ref.turns.allSatisfy({ turn in turn.consequential.allSatisfy {
                  $0.startMS >= 0 && $0.endMS > $0.startMS && $0.endMS <= t.durationMS
              } }) else { throw Invalid.evidence }
        let turns = Dictionary(uniqueKeysWithValues: t.turns.map { ($0.id, $0) })
        let openings = ref.labelMap.map { (label: $0.key, person: people.firstIndex(of: $0.value)!) }
        var sampleIDs = Set<WordID>()
        var rows: [ReferenceContribution<String>] = []
        for row in ref.turns {
            let labels: [String?] = try row.fragmentIDs.map { id in
                guard let turn = turns[id] else { throw Invalid.evidence }
                if row.sample { sampleIDs.formUnion(turn.wordIDs) }
                return turn.status == .resolved ? turn.speakerID?.rawValue : nil
            }
            rows.append(ReferenceContribution(people.firstIndex(of: row.speaker)!, labels))
        }
        let attribution = TurnScorer(openings: openings).score(rows)
        overall = Rate(attribution.overall)
        perSpeaker = Dictionary(uniqueKeysWithValues: attribution.perSpeaker.map { (people[$0.key], Rate($0.value)) })
        let lowest = attribution.lowestIndividual
        guard let weakest = people.indices.first(where: { attribution.perSpeaker[$0] == lowest })
        else { throw Invalid.evidence }
        weakestSpeaker = people[weakest]
        missing = attribution.outcomes.filter { $0 == .missing }.count
        unresolved = attribution.outcomes.filter { $0 == .unresolved }.count
        wrongLabel = attribution.outcomes.filter { $0 == .wrongLabel }.count
        overlapFragments = t.turns.filter(\.overlap).count
        consequentialSpans = ref.turns.reduce(0) { $0 + $1.consequential.count }
        criticalTurnsWithSpeakerErrors = zip(ref.turns, attribution.outcomes).filter {
            !$0.0.consequential.isEmpty && $0.1 != .correct
        }.count

        if let selection = ref.sampleWordIDs {
            sampleIDs = Set(selection)
            guard sampleIDs.count == selection.count else { throw Invalid.sample }
        } else if ref.turns.allSatisfy(\.sample) {
            sampleIDs = Set(t.words.map(\.id))
        }
        let hypothesis = t.words.filter { sampleIDs.contains($0.id) }
        guard sampleIDs.count == hypothesis.count else { throw Invalid.sample }
        let wer = WordErrorScorer.score(reference: ref.turns.filter(\.sample).map(\.text).joined(separator: " "),
                                        hypothesis: hypothesis.map(\.text).joined(separator: " "),
                                        protectedWords: ref.protectedWords ?? [])
        referenceWords = wer.referenceWords
        substitutions = wer.substitutions
        deletions = wer.deletions
        insertions = wer.insertions
        wordErrorRate = wer.rate

        let marks = trace.marks
        guard marks.values.allSatisfy({ $0 >= 0 }), t.durationMS >= 0,
              ref.captions.allSatisfy({ $0.phraseEndMS >= 0 && ($0.firstCorrectMS ?? 0) >= 0 })
        else { throw Invalid.clock }
        var liveEnd = t.durationMS
        if let stop = marks["stopTap"], let mic = marks["micStart"] {
            guard stop >= mic else { throw Invalid.clock }
            liveEnd = stop - mic
        }
        let phrases = ref.captions.map { CaptionDelay(phraseEndMS: $0.phraseEndMS, firstCorrectMS: $0.firstCorrectMS) }
        captionDelayMS = phrases.map { $0.liveDelayMS(captureEndMS: liveEnd) }
        withinThreeSeconds = captionDelayMS.compactMap { $0 }.filter { $0 <= 3_000 }.count
        missedCaptions = captionDelayMS.filter { $0 == nil }.count
        captionPass = phrases.count == 10 ? CaptionDelay.passesMeeting(phrases, captureEndMS: liveEnd) : nil

        let visible: [RunTrace.Presentation] = [.finalText, .labelledTranscript, .summaryAndDecisions, .actionsAndOpenItems]
        var waits: [String: Int] = [:]
        if let stop = marks["stopTap"] {
            for item in visible {
                guard let shown = marks[item.rawValue] else { continue }
                guard shown >= stop else { throw Invalid.clock }
                if item != .finalText, let delivery = marks["delivery"], shown < delivery {
                    throw Invalid.clock
                }
                waits[item.rawValue] = shown - stop
            }
        }
        stopToVisibleMS = waits
        totalVisibleMS = waits.count == visible.count ? waits.values.max() : nil

        // Per-run numeric failures stand. A passing submetric alone cannot
        // certify a check that also requires independent observation.
        let complete = t.status == .complete && gaps == 0 && trace.outcome == "complete"
        let qualified = liveEnd >= 300_000 && people.count >= 3 && rows.count >= 20 &&
            trace.countMode == .automatic && marks["stopTap"] != nil && marks["micStart"] != nil
        let twoPerMinute = (0..<5).allSatisfy { minute in
            phrases.filter { min(4, $0.phraseEndMS / 60_000) == minute }.count == 2
        }
        let captionStatus: Check.Status
        if captionPass == false { captionStatus = .FAIL }
        else if qualified && twoPerMinute && captionPass == true { captionStatus = .PASS }
        else { captionStatus = .UNVERIFIED }
        let speed: Check.Status
        if waits.values.contains(where: { $0 >= 60_000 }) || t.status == .partial { speed = .FAIL }
        else if totalVisibleMS != nil && qualified && complete && marks["delivery"] != nil { speed = .PASS }
        else { speed = .UNVERIFIED }
        checks = [
            Check(id: "01", status: .UNVERIFIED, observer: "Offline cold launch, network and storage inspection"),
            Check(id: "02", status: gaps > 0 || t.status == .partial ? .FAIL : .UNVERIFIED,
                  observer: "Verify start, tail and separate interruption recovery"),
            Check(id: "03", status: captionStatus, observer: "Verify preselection and first visible correctness"),
            Check(id: "04", status: referenceWords >= 100 && (wer.rate ?? 0) > 0.15 ? .FAIL : .UNVERIFIED,
                  observer: "Confirm fixed 100+ sample, all language modes and no translation"),
            Check(id: "05", status: !attribution.meetsRateThresholds || detectedSpeakers != expectedSpeakers ? .FAIL : .UNVERIFIED,
                  observer: "Verify turn alignment, identity continuity and count"),
            Check(id: "06", status: criticalTurnsWithSpeakerErrors > 0 ? .FAIL : .UNVERIFIED,
                  observer: "Verify every critical fact and correction against actual speech"),
            Check(id: "07", status: .UNVERIFIED, observer: "Audit summary, decisions and evidence"),
            Check(id: "08", status: .UNVERIFIED, observer: "Audit actions, dates, owners and open items"),
            Check(id: "09", status: speed, observer: "Confirm complete validated results were visible"),
            Check(id: "10", status: .UNVERIFIED, observer: "Replay, edit, rename, undo, reopen and deletion")
        ]
    }
}
