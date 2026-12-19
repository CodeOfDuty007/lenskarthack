import Foundation
import Combine
import FoundationModels
#if os(iOS)
import UIKit
#endif

/// Presentation state. The host maps its actual speech service into these UI actions.
/// The app owns the service, the microphone and the original speech event definitions.
@MainActor
final class MeetingProduct: ObservableObject {
    enum Phase: Equatable { case idle, asking, recording, processing, done, failed }
    typealias Generator = @Sendable ([LocalBrief.Turn]) async throws -> MeetingSummary
    @Published private(set) var phase = Phase.idle
    @Published private(set) var seconds = 0.0
    @Published private(set) var meter: Float = 0
    @Published private(set) var subtitle = ""
    @Published private(set) var draft = ""
    @Published private(set) var lines: [ReviewLine] = []
    @Published private(set) var reviewItems: [SpeechReview] = []
    @Published private(set) var deletingID: UUID?
    var beforeDelete: ((UUID) async -> Void)?
    var onScreenUpdate: ((UUID,String) -> Void)?
    /// Only the original diagnostic reader accepts a fixed count.
    @Published var count = 2
    @Published private(set) var usesLegacyCount = false
    @Published private(set) var speakerIDs: [String] = []
    @Published private(set) var gaps: [String] = []
    @Published private(set) var visibleElapsed: Double?
    var waitSinceStop: Double? {
        guard let stopped, !reviewing, phase == .processing || (notesBusy && record?.revision == 0) else { return nil }
        return max(0, Self.clock - stopped)
    }
    @Published private(set) var voices = 0
    @Published private(set) var reviewing = false
    @Published private(set) var history: [MeetingListItem] = []
    @Published private(set) var actionGroups: [MeetingActionGroup] = []
    @Published private(set) var homeActions: [MeetingSearchHit] = []
    /// One-based positions resolved from stable source IDs after loading the target meeting.
    @Published private(set) var focusedRows: [Int] = []
    @Published private(set) var realTime: Double?
    @Published private(set) var elapsed: Double?
    @Published private(set) var notesPanel: MeetingSummary?
    @Published private(set) var notesStatus = ""
    @Published private(set) var notesBusy = false
    @Published private(set) var aliases: [String:String] = [:]
    @Published private(set) var editedRows: Set<Int> = []
    @Published private(set) var canUndo = false
    @Published private(set) var alertText = ""
    @Published private(set) var details: [String] = []
    @Published private(set) var isPartial = false
    @Published private(set) var canRecord = false
    @Published private(set) var canRetry = false
    @Published private(set) var readiness = "Waiting for the on-device recorder."
    private(set) var meetingID: UUID?
    private(set) var record: ReviewRecord?
    private let storage: MeetingHistory
    private var catalog: [UUID:MeetingSearchIndex] = [:]
    private struct SavedChange {
        let directory: URL
        let sender: ObjectIdentifier
        let id: UUID
        let index: MeetingSearchIndex?
    }
    // Keep other open windows in this process current without another on-disk index.
    private static let changes = PassthroughSubject<SavedChange,Never>()
    private var catalogObserver: AnyCancellable?
    private let generate: Generator
    private let engineName: String
    private let notesAvailability: String
    private var startCapture: ((UUID,Int) -> Void)?
    private var endCapture: ((UUID) -> Void)?
    private var retryCapture: ((UUID) -> Void)?
    private var releaseCapture: ((UUID) -> Void)?
    private var lastSequence: Int = -1
    private var startedAt = Date()
    private var startedZone = TimeZone.current.identifier
    private var began: Double?
    private var stopped: Double?
    private var generation: Task<Void,Never>?
    private var generationID = UUID()
    private var watchdog: Task<Void,Never>?
    private let notesTimeout: Duration
    private var eligibleForVisibleClock = false
    private var unsaved = false
    private var pendingHostRevision: Int?
    private var firstUIUpdate: Double?
    private var observedStages: Set<String> = []
    private var deleted: Set<UUID> = []
    private static var clock: Double { ProcessInfo.processInfo.systemUptime }
    private static func keepAwake(_ value: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = value
        #endif
    }

    init(storage: MeetingHistory = MeetingHistory(), engine: String = "Apple Foundation Models",
         availability: String? = nil, notesTimeout: Duration = .seconds(55),
         generator: @escaping Generator = { try await LocalBrief.extract($0) }) {
        self.storage = storage
        self.notesTimeout = notesTimeout
        self.generate = generator
        self.engineName = engine
        self.notesAvailability = availability ?? (SystemLanguageModel.default.isAvailable
          ? "Local notes ready." : "Transcript available. Enable Apple Intelligence and finish downloading its model for summaries.")
        refreshHistory()
        catalogObserver = Self.changes.sink { [weak self] change in
            guard let self, change.sender != ObjectIdentifier(self),
                  change.directory == self.storage.directory.standardizedFileURL else { return }
            self.catalog[change.id] = change.index
            self.rebuildLists()
            // A second scene can delete a meeting while its private readings
            // are still visible here. Invalidate the local state immediately.
            if change.index == nil, self.meetingID == change.id, self.deletingID == nil {
                self.deleted.insert(change.id)
                self.clearDisplay()
                self.phase = .idle
                self.releaseCapture?(change.id)
            }
        }
    }

    func connect(availability: String? = nil, start: @escaping (UUID,Int) -> Void,
                 stop: @escaping (UUID) -> Void, retry: ((UUID) -> Void)? = nil,
                 clear: @escaping (UUID) -> Void) {
        usesLegacyCount = true
        startCapture = start
        endCapture = stop
        retryCapture = retry
        releaseCapture = clear
        setAvailability(availability)
    }
    /// The fresh host chooses how to identify anonymous voices. The UI never
    /// supplies a count or creates voice IDs for this path.
    func connect(availability: String? = nil, start: @escaping (UUID) -> Void,
                 stop: @escaping (UUID) -> Void, retry: ((UUID) -> Void)? = nil,
                 clear: @escaping (UUID) -> Void) {
        connect(availability:availability, start:{ id,_ in start(id) }, stop:stop, retry:retry, clear:clear)
        usesLegacyCount = false
    }
    func setAvailability(_ problem: String?) {
        canRecord = problem == nil && startCapture != nil && endCapture != nil
        readiness = problem ?? (canRecord ? notesAvailability : "Waiting for the on-device recorder.")
    }
    private func refreshHistory() {
        do {
            let result = try storage.records()
            catalog = Dictionary(result.items.map { ($0.id,MeetingSearchIndex($0)) },uniquingKeysWith:{ first,_ in first })
            rebuildLists()
            if result.unreadable > 0 { alertText = "Some meetings could not be read. Unlock the phone and reopen the app." }
        } catch { alertText = "Couldn’t open meeting history on this device." }
    }
    private func rebuildLists() {
        history = catalog.values.map(\.meeting).sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
        }
        actionGroups = catalog.values.compactMap(\.group).sorted(by:MeetingActionGroup.precedes)
        // Interleave groups on the home screen so one meeting's undated
        // actions cannot hide an earlier deadline from another meeting.
        homeActions = actionGroups.flatMap(\.actions).enumerated().sorted {
            let left = $0.element.dueDate, right = $1.element.dueDate
            if left == right { return $0.offset < $1.offset }
            return (left ?? .distantFuture) < (right ?? .distantFuture)
        }.map(\.element)
    }
    private func updateCatalog(_ id: UUID, record: ReviewRecord?) {
        let index = record.map(MeetingSearchIndex.init)
        catalog[id] = index
        rebuildLists()
        Self.changes.send(SavedChange(directory:storage.directory.standardizedFileURL,
                            sender:ObjectIdentifier(self),id:id,index:index))
    }

    /// No disk or inference work occurs while typing. An exact day query
    /// ranks meetings held that day, then tasks due, then literal matches.
    /// Other queries rank titles, prefixes, phrases and all-word matches.
    func search(_ query: String, filter: MeetingSearchKind = .all,
                referenceDate: Date = Date()) -> [MeetingSearchHit] {
        let phrase = MeetingSearchIndex.normalize(query)
        let terms = phrase.split(separator:" ").map(String.init)
        let literal = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let dateQuery = MeetingDateQuery(literal)
        var days = [String:DateInterval]()
        var ranked = [[MeetingSearchHit]](repeating:[],count:9)
        for item in history {
            guard let index = catalog[item.id] else { continue }
            if let dateQuery, days[item.timeZone] == nil {
                days[item.timeZone] = dateQuery.interval(reference:referenceDate,timeZone:item.timeZone)
            }
            let day = days[item.timeZone]
            for doc in index.documents where filter == .all || filter == doc.hit.kind {
                if let day, let reason = doc.hit.match(in:day) {
                    var hit = doc.hit
                    hit.dateMatch = reason
                    ranked[hit.kind == .meetings ? 8 : 7].append(hit)
                    continue
                }
                if phrase.isEmpty && !literal.isEmpty {
                    let matches = doc.hit.title.contains(literal) ||
                        (doc.hit.kind != .people && doc.hit.detail.contains(literal))
                    if !matches { continue }
                }
                guard let score = doc.score(phrase,terms:terms) else { continue }
                ranked[score].append(doc.hit)
            }
        }
        return ranked.reversed().flatMap { $0 }
    }

    func start() {
        guard deletingID == nil, phase == .idle, canRecord, let startCapture else { return }
        clearDisplay()
        let id = UUID()
        meetingID = id
        startedAt = Date()
        startedZone = TimeZone.current.identifier
        phase = .asking
        subtitle = "Starting microphone…"
        startCapture(id,count)
    }
    func recordingBegan(_ id: UUID) {
        guard id == meetingID, phase == .asking else { return }
        began = Self.clock
        phase = .recording
        subtitle = ""
        Self.keepAwake(true)
    }
    /// Accept a replacement snapshot, never append overlapping drafts.
    func display(_ id: UUID, sequence: Int, seconds time: Double, level: Float, caption: String) {
        guard id == meetingID, phase == .recording, sequence > lastSequence,
              time.isFinite, time >= seconds else { return }
        lastSequence = sequence
        seconds = time
        meter = level.isFinite ? max(0,min(1,level)) : 0
        draft = caption
        if realTime == nil, !caption.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, let began {
            realTime = Self.clock - began
        }
    }
    /// SwiftUI delivery is an observable upper boundary on model computation.
    /// It cannot certify when pixels were drawn or individual phrases were spoken.
    func viewUpdated(_ stage: String) {
        guard deletingID == nil, !reviewing, let id = meetingID, !observedStages.contains(stage) else { return }
        if stage == "draft", let began, phase == .recording, !draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            firstUIUpdate = max(0, Self.clock-began)
            observedStages.insert(stage)
            onScreenUpdate?(id,stage)
            return
        }
        guard phase == .done, let stopped, id == record?.id, record?.revision == 0,
              stage == "transcript" || (stage == "notes" && notesPanel != nil) else { return }
        observedStages.insert(stage)
        let isSummary = !(notesPanel?.citedRows?.isEmpty ?? true)
        let label = stage == "transcript" ? "Transcript" : (isSummary ? "Summary and cards" : "Excerpts and cards")
        let sinceStop = max(0, Self.clock-stopped)
        let item = String(format:"%@ · %.2f s from Stop to UI update",label,sinceStop)
        if observedStages.isSuperset(of:["transcript","notes"]), eligibleForVisibleClock,
           isSummary, !isPartial, visibleElapsed == nil {
            record?.visibleElapsed = sinceStop
        }
        record?.measurements.append(item)
        guard persistChanges() else { return }
        visibleElapsed = record?.visibleElapsed
        details.append(item)
        onScreenUpdate?(id,stage)
    }
    func stop() {
        guard phase == .recording, let id = meetingID else { return }
        processing(id, message:"Finishing the transcript…")
        endCapture?(id)
    }
    func processing(_ id: UUID, message: String) {
        guard meetingID == id, phase == .recording || phase == .processing else { return }
        if stopped == nil { stopped = Self.clock }
        meter = 0
        phase = .processing
        subtitle = message
    }
    func fail(_ id: UUID, reason: String, retryable: Bool = false) {
        guard id == meetingID, [.asking,.recording,.processing].contains(phase) else { return }
        phase = .failed
        draft = ""
        canRetry = retryable && retryCapture != nil
        subtitle = reason
        meter = 0
        Self.keepAwake(false)
    }
    /// A cancelled capture is terminal. Invalidate its ID before asking the
    /// host to clear transient audio, including synchronously delivered callbacks.
    func cancelled(_ id: UUID) {
        guard id == meetingID, [.asking,.recording,.processing].contains(phase) else { return }
        clearDisplay()
        phase = .idle
        releaseCapture?(id)
    }
    func retry() {
        guard phase == .failed, canRetry, let id = meetingID, let retryCapture else { return }
        phase = .processing
        canRetry = false
        subtitle = "Retrying on this device…"
        Self.keepAwake(true)
        retryCapture(id)
    }

    /// No transcript, dates or notes are fabricated for empty or interrupted capture.
    func present(_ id: UUID, rows: [ReviewLine], duration: Double, partial: Bool = false,
                 gaps: [String] = [], configuration: String, inputRevision: String,
                 measurements: [String] = [], firstDraft: Double? = nil, hostGenerating: Bool = false,
                 knownSpeakerIDs: [String] = [], reviewItems: [SpeechReview] = []) {
        guard id == meetingID, !deleted.contains(id), [.processing,.recording].contains(phase) else { return }
        let time = Self.clock
        guard duration.isFinite, duration >= 0, !rows.isEmpty,
              rows.contains(where: { !$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) else {
            fail(id,reason:"No clear speech was found. Move closer and try again.")
            return
        }
        guard !inputRevision.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              SpeechReview.validIDs(reviewItems),
              Set(rows.map(\.id)).count == rows.count,
              !rows.contains(where: { $0.id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) else {
            fail(id,reason:"Transcript references were incomplete. Retry the recording.")
            return
        }
        let ordered = ReviewLine.timeline(rows)
        isPartial = partial || !gaps.isEmpty || stopped == nil
        var visibleGaps = gaps.filter { !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
        if isPartial && visibleGaps.isEmpty {
            visibleGaps.append("Recording interrupted. The missing interval is unknown.")
        }
        seconds = duration
        elapsed = stopped.map { max(0,time - $0) }
        if let firstDraft, firstDraft.isFinite, firstDraft >= 0 { realTime = firstDraft }
        meter = 0
        draft = ""
        let legacyIDs = usesLegacyCount ? (count == 3 ? ["A","B","C"] : ["A","B"]) : []
        record = ReviewRecord(id:id, date:startedAt, timeZone:startedZone, duration:duration,
            expected:usesLegacyCount ? count : 0, original:ordered, isPartial:isPartial, gaps:visibleGaps,
            configuration:configuration, inputRevision:inputRevision, measurements:measurements,
            firstDraft:realTime, labelled:elapsed,
            knownSpeakerIDs:knownSpeakerIDs.compactMap(ReviewLine.identity) + legacyIDs,
            reviewItems:reviewItems.isEmpty ? nil : reviewItems)
        if let firstUIUpdate {
            record?.measurements.append(String(format:"First draft UI update · %.2f s",firstUIUpdate))
        }
        if isPartial {
            notesStatus = "Partial transcript. Check the gaps before using this record."
            record?.notesState = notesStatus
        }
        guard persistChanges() else { return }
        redraw()
        phase = .done
        if isPartial {
            Self.keepAwake(false)
        } else if hostGenerating {
            pendingHostRevision = 0
            notesBusy = true
            notesStatus = "Writing notes on this iPhone…"
            watchNotes(id:id,revision:0)
        } else {
            writeNotes(initial:true)
        }
    }
    /// A host-generated response must identify the exact original transcript.
    /// Only the old count-based diagnostic adapter lacks a revision argument.
    func takeInitialNotes(_ id: UUID, _ summary: MeetingSummary?, inputRevision: String? = nil) {
        guard id == meetingID, phase == .done, record?.revision == 0, pendingHostRevision == 0,
              record?.inputRevision == inputRevision || (usesLegacyCount && inputRevision == nil) else { return }
        pendingHostRevision = nil
        finishNotes(summary, initial:true, started:nil)
    }
    private func redraw() {
        guard let record else { return }
        let view = record.view
        lines = view.lines
        reviewItems = record.pendingReviews
        aliases = view.names
        editedRows = view.edited
        canUndo = !record.changes.isEmpty
        speakerIDs = record.speakerIDs
        gaps = record.gaps
        visibleElapsed = record.visibleElapsed
        voices = Set(lines.compactMap { ReviewLine.identity($0.person) }).count
        notesPanel = record.validated
        details = [record.configuration] + record.gaps + record.measurements
        if let engine = record.notesEngine { details.append("Notes · "+engine) }
        if record.revision > 0 { details.append("Review revision \(record.revision) · \(editedRows.count) edited lines") }
        if let status = record.originalStatus, record.revision > 0 { details.append("Before edits · "+status) }
    }
    /// Publish only if this controller still owns the current snapshot.
    /// Ordinary write failures preserve the unsaved transcript for retry.
    private func persistChanges() -> Bool {
        guard deletingID == nil, var snapshot = record, !deleted.contains(snapshot.id), snapshot.id == meetingID else { return false }
        do {
            try storage.save(&snapshot)
            record = snapshot
            if unsaved { alertText = "" }
            unsaved = false
            updateCatalog(snapshot.id,record:snapshot)
        } catch let conflict as MeetingHistory.Conflict {
            let id = snapshot.id
            clearDisplay()
            phase = .idle
            catalog.removeValue(forKey:id)
            rebuildLists()
            refreshHistory()
            switch conflict {
            case .deleted:
                deleted.insert(id)
                alertText = "This meeting was deleted in another window."
            case .changed:
                alertText = "This meeting changed in another window. Reopen it to see the latest version."
            }
            releaseCapture?(id)
            return false
        } catch {
            record = snapshot
            unsaved = true
            alertText = "Couldn’t save this meeting. Unlock your phone and retry before leaving."
        }
        return true
    }
    func originalLine(_ index: Int) -> ReviewLine? {
        guard let original = record?.original, original.indices.contains(index) else { return nil }
        return original[index]
    }
    func displayName(_ speaker: String) -> String {
        if let alias = aliases[speaker] { return alias }
        guard let index = speakerIDs.firstIndex(of:speaker) else { return speaker }
        if speaker.count == 1, let c = speaker.first, c.isASCII, c.isUppercase { return speaker }
        return "Speaker \(index+1)"
    }
    func ownerName(_ entry: SummaryEntry) -> String? {
        if let named = entry.namedOwner { return named }
        guard let owner = entry.owner, speakerIDs.contains(owner) else { return nil }
        let label = displayName(owner)
        return aliases[owner] == nil && label == owner ? "Speaker \(owner)" : label
    }

    func rename(_ speaker: String, to name: String) {
        let spelling = String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(48))
        guard phase == .done, speakerIDs.contains(speaker), !spelling.isEmpty,
              spelling.rangeOfCharacter(from:.controlCharacters) == nil,
              displayName(speaker) != spelling, lines.contains(where: { $0.person == speaker }) else { return }
        let reserved = spelling.lowercased().split(whereSeparator:\.isWhitespace).joined(separator:" ")
        guard !["?", "unidentified", "speaker unconfirmed"].contains(reserved) else {
            alertText = "Choose a name that isn’t used for an uncertain speaker."
            return
        }
        guard !speakerIDs.contains(where: { key in
            guard key != speaker else { return false }
            let label = displayName(key)
            if aliases[key] == nil, let n = speakerIDs.firstIndex(of:key),
               "Speaker \(n+1)".caseInsensitiveCompare(spelling) == .orderedSame { return true }
            return label.caseInsensitiveCompare(spelling) == .orderedSame ||
                (label == key && "Speaker \(key)".caseInsensitiveCompare(spelling) == .orderedSame)
        }) else {
            alertText = "This name is already used by another speaker in this meeting."
            return
        }
        change(.alias(speaker,spelling))
    }
    func relabel(_ index: Int, as speaker: String) {
        guard phase == .done, lines.indices.contains(index),
              speaker == "?" || speakerIDs.contains(speaker),
              lines[index].person != speaker || lines[index].voiceUnclear else { return }
        change(.turnVoice(lines[index].id,speaker))
    }
    func editText(_ index: Int, to value: String) {
        let text = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard phase == .done, lines.indices.contains(index), !text.isEmpty else { return }
        let row = lines[index]
        let same = text == row.text.trimmingCharacters(in:.whitespacesAndNewlines)
        // Explicit confirmation can resolve a word warning without changing
        // the original spelling or making any assertion about the speaker.
        guard !same || row.uncertainWords else { return }
        change(.turnText(row.id,same ? row.text : text))
    }
    func resolveReview(_ id: String) {
        guard phase == .done, reviewItems.contains(where: { $0.id == id }) else { return }
        change(.confirmReview(id))
    }
    func undo() {
        guard deletingID == nil, phase == .done, let change = record?.changes.popLast() else { return }
        apply(change)
    }
    private func change(_ change: ReviewRecord.Change) {
        guard deletingID == nil else { return }
        record?.changes.append(change)
        apply(change)
    }
    private func apply(_ change: ReviewRecord.Change) {
        if !unsaved { alertText = "" }
        record?.revision += 1
        if case .alias = change, notesPanel != nil, !notesBusy {
            // Aliases are display-only. Ownership and evidence remain attached to voice IDs.
            let current = record?.sourceRevision
            record?.summaryRevision = current?.revision
            record?.notesSource = current
            guard persistChanges() else { return }
            redraw()
            return
        }
        cancelNotes()
        record?.discardCurrentNotes()
        notesStatus = isPartial ? "Partial transcript. Check the gaps before using this record." : "Changes pending review"
        record?.notesState = notesStatus
        guard persistChanges() else { return }
        redraw()
        if !isPartial { writeNotes(initial:false,debounce:true) }
    }
    func regenerateNotes() {
        guard phase == .done, !notesBusy, !isPartial else { return }
        writeNotes(initial:false)
    }
    private func cancelNotes() {
        generationID = UUID()
        generation?.cancel()
        generation = nil
        watchdog?.cancel()
        watchdog = nil
        eligibleForVisibleClock = false
        pendingHostRevision = nil
        notesBusy = false
        Self.keepAwake(false)
    }
    private func watchNotes(id: UUID, revision: Int) {
        let token = generationID
        let timeout = notesTimeout
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for:timeout) } catch { return }
            guard let self, self.meetingID == id, self.record?.revision == revision,
                  self.notesBusy, self.phase == .done, self.generationID == token else { return }
            self.cancelNotes()
            self.finishNotes(nil, initial:false, started:nil)
        }
    }

    private func writeNotes(initial: Bool, debounce: Bool = false) {
        guard deletingID == nil, phase == .done, !isPartial, let id = meetingID, let revision = record?.revision, !lines.isEmpty else { return }
        cancelNotes()
        let token = generationID
        let input = ReviewLine.turns(lines)
        watchNotes(id:id, revision:revision)
        notesBusy = true
        notesStatus = debounce ? "Updating notes after your edit…" : "Writing notes on this iPhone…"
        Self.keepAwake(true)
        let run = generate
        generation = Task { [weak self] in
            if debounce {
                do { try await Task.sleep(for:.milliseconds(320)) } catch { return }
            }
            let start = Self.clock
            let summary = try? await run(input)
            guard let self, !Task.isCancelled, self.generationID == token,
                  self.meetingID == id, self.record?.revision == revision,
                  self.phase == .done, !self.deleted.contains(id) else { return }
            self.finishNotes(summary,initial:initial,started:start)
        }
    }
    private func finishNotes(_ summary: MeetingSummary?, initial: Bool, started: Double?) {
        guard deletingID == nil, phase == .done, let id = meetingID, id == record?.id, !deleted.contains(id),
              !isPartial, let source = record?.sourceRevision else { return }
        watchdog?.cancel()
        watchdog = nil
        notesBusy = false
        generation = nil
        Self.keepAwake(false)
        // Both host and local generators pass this exact gate. Valid row
        // numbers are necessary but do not prove owner, deadline or decision.
        guard let summary, var checked = LocalBrief.validated(summary, against:ReviewLine.turns(lines)),
              let overviewIDs = checked.citedRows, overviewIDs.allSatisfy({ $0 <= lines.count }),
              checked.items.allSatisfy({ entry in
                  !entry.evidence.isEmpty && Set(entry.evidence).count == entry.evidence.count &&
                  entry.evidence.allSatisfy { (1...lines.count).contains($0) } &&
                  (entry.owner == nil || entry.namedOwner == nil) &&
                  (entry.dateNeedsReview != true || entry.due == nil) &&
                  (entry.category != "open" || (entry.owner == nil && entry.namedOwner == nil))
              }) else {
            record?.discardCurrentNotes()
            notesStatus = "Notes unavailable. Tap refresh to retry on this device."
            record?.notesState = notesStatus
            guard persistChanges() else { return }
            redraw()
            return
        }
        let end = Self.clock
        let hasOverview = !overviewIDs.isEmpty
        for i in checked.items.indices {
            let sources = checked.items[i].evidence.map { lines[$0-1] }
            if sources.contains(where: { $0.uncertainWords || $0.voiceUnclear }) {
                checked.items[i].review = true
            }
        }
        eligibleForVisibleClock = initial && source.revision == 0 && hasOverview
        record?.notesSource = source
        record?.overviewSources = overviewIDs.map { lines[$0-1].id }
        record?.summary = checked
        record?.summarySources = checked.items.map { note in note.evidence.map { lines[$0-1].id } }
        let revision = record?.revision
        record?.summaryRevision = revision
        record?.notesEngine = hasOverview ? engineName : "Local excerpts only"
        var status = hasOverview ? "Notes ready" : "Summary unavailable. Refresh to retry"
        if initial, let stopped {
            status = String(format:"%@ in %.1f s after Stop",hasOverview ? "Notes" : "Review",end-stopped)
            if !hasOverview { status += " · Summary unavailable. Refresh to retry." }
        } else if let started, hasOverview { status = String(format:"Updated in %.1f s",end-started) }
        if isPartial { status = "Partial recording · "+status }
        if initial, revision == 0 {
            record?.originalNotes = checked
            record?.originalStatus = status
        }
        record?.notesState = status
        guard persistChanges() else { return }
        notesStatus = status
        redraw()
    }

    func open(_ id: UUID) { open(id,turnIDs:[]) }
    func open(_ hit: MeetingSearchHit) { open(hit.meeting.id,turnIDs:hit.turnIDs,result:hit) }
    func open(_ id: UUID, turnIDs: [String]) { open(id,turnIDs:turnIDs,result:nil) }

    private func open(_ id: UUID, turnIDs: [String], result: MeetingSearchHit?) {
        guard deletingID == nil, phase == .idle, !deleted.contains(id) else { return }
        do {
            let stored = try storage.load(id)
            let wanted = Set(turnIDs)
            let positions = stored.original.indices.filter { wanted.contains(stored.original[$0].id) }
            // A new generator pass can withdraw a card without editing a turn.
            // Verify the result itself, not just the transcript revision.
            let current = MeetingSearchIndex(stored)
            catalog[id] = current
            rebuildLists()
            guard result.map(current.contains) ?? true,
                  positions.count == wanted.count, wanted.count == turnIDs.count else {
                alertText = "This result has changed. Choose it again from the latest results."
                return
            }
            clearDisplay()
            focusedRows = positions.map { $0 + 1 }
            record = stored
            meetingID = id
            if usesLegacyCount && [2,3].contains(stored.expected) { count = stored.expected }
            seconds = stored.duration
            realTime = stored.firstDraft
            elapsed = stored.labelled
            reviewing = true
            isPartial = stored.isPartial
            redraw()
            phase = .done
            if isPartial { notesStatus = "Partial transcript. Check the gaps before using this record." }
            else if notesPanel != nil || stored.notesState.contains("unavailable") { notesStatus = stored.notesState }
            else { notesStatus = "Transcript saved. Tap refresh to prepare notes." }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            updateCatalog(id,record:nil)
            alertText = "This meeting is no longer available."
        } catch { alertText = "Couldn’t open this meeting. Unlock your phone and try again." }
    }
    /// Called only after the UI's destructive confirmation.
    func delete(_ id: UUID) {
        guard deletingID == nil, !deleted.contains(id), (phase == .idle && history.contains(where: { $0.id == id })) ||
                (phase == .done && meetingID == id && record?.id == id) else { return }
        deletingID = id
        if meetingID == id { cancelNotes() }
        if let beforeDelete {
            Task { [self] in
                await beforeDelete(id)
                completeDeletion(id)
            }
        } else {
            completeDeletion(id)
        }
    }

    private func completeDeletion(_ id: UUID) {
        guard deletingID == id else { return }
        defer { deletingID = nil }
        do {
            try storage.remove(id)
            deleted.insert(id)
            updateCatalog(id,record:nil)
            if meetingID == id { clearDisplay(); phase = .idle }
            releaseCapture?(id)
        } catch { alertText = "This meeting couldn’t be removed. Please try again." }
    }
    func ready() {
        guard deletingID == nil, phase == .done || phase == .failed else { return }
        if unsaved { guard persistChanges(), !unsaved else { return } }
        let id = meetingID
        clearDisplay()
        phase = .idle
        if let id { releaseCapture?(id) }
    }
    private func clearDisplay() {
        cancelNotes()
        record = nil
        meetingID = nil
        stopped = nil
        began = nil
        firstUIUpdate = nil
        observedStages = []
        lastSequence = -1
        seconds = 0
        meter = 0
        draft = ""
        lines = []
        reviewItems = []
        focusedRows = []
        voices = 0
        realTime = nil
        elapsed = nil
        reviewing = false
        isPartial = false
        aliases = [:]
        speakerIDs = []
        gaps = []
        visibleElapsed = nil
        notesPanel = nil
        notesStatus = ""
        subtitle = ""
        details = []
        editedRows = []
        canUndo = false
        canRetry = false
        alertText = ""
        unsaved = false
    }
}
