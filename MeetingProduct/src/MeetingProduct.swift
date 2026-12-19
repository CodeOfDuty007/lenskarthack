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
    @Published var count = 2
    @Published private(set) var voices = 0
    @Published private(set) var reviewing = false
    @Published private(set) var history: [MeetingListItem] = []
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
         availability: String? = nil, generator: @escaping Generator = { try await LocalBrief.extract($0) }) {
        self.storage = storage
        self.generate = generator
        self.engineName = engine
        self.notesAvailability = availability ?? (SystemLanguageModel.default.isAvailable
          ? "Local notes ready." : "Transcript available. Enable Apple Intelligence and finish downloading its model for summaries.")
        refreshHistory()
    }

    func connect(availability: String? = nil, start: @escaping (UUID,Int) -> Void,
                 stop: @escaping (UUID) -> Void, retry: ((UUID) -> Void)? = nil,
                 clear: @escaping (UUID) -> Void) {
        startCapture = start
        endCapture = stop
        retryCapture = retry
        releaseCapture = clear
        setAvailability(availability)
    }
    func setAvailability(_ problem: String?) {
        canRecord = problem == nil && startCapture != nil && endCapture != nil
        readiness = problem ?? (canRecord ? notesAvailability : "Waiting for the on-device recorder.")
    }
    private func refreshHistory() {
        do {
            let result = try storage.recent()
            history = result.items
            if result.unreadable > 0 { alertText = "Some meetings could not be read. Unlock the phone and reopen the app." }
        } catch { alertText = "Couldn’t open meeting history on this device." }
    }
    func start() {
        guard phase == .idle, canRecord, let startCapture else { return }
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
        guard !reviewing, let id = meetingID, !observedStages.contains(stage) else { return }
        if stage == "draft", let began, phase == .recording, !draft.isEmpty {
            firstUIUpdate = max(0, Self.clock-began)
            observedStages.insert(stage)
            return
        }
        guard phase == .done, let stopped, id == record?.id, record?.revision == 0,
              stage == "transcript" || (stage == "notes" && notesPanel != nil) else { return }
        observedStages.insert(stage)
        let isSummary = !(notesPanel?.citedRows?.isEmpty ?? true)
        let label = stage == "transcript" ? "Transcript" : (isSummary ? "Summary and cards" : "Excerpts and cards")
        let item = String(format:"%@ · %.2f s from Stop to UI update",label,Self.clock-stopped)
        record?.measurements.append(item)
        details.append(item)
        save()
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
        canRetry = retryable && retryCapture != nil
        subtitle = reason
        meter = 0
        Self.keepAwake(false)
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
                 measurements: [String] = [], firstDraft: Double? = nil, hostGenerating: Bool = false) {
        guard id == meetingID, !deleted.contains(id), [.processing,.recording].contains(phase) else { return }
        let time = Self.clock
        guard duration.isFinite, duration >= 0, !rows.isEmpty,
              rows.contains(where: { !$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) else {
            fail(id,reason:"No clear speech was found. Move closer and try again.")
            return
        }
        guard Set(rows.map(\.id)).count == rows.count, !rows.contains(where: { $0.id.isEmpty }) else {
            fail(id,reason:"Transcript references were incomplete. Retry the recording.")
            return
        }
        isPartial = partial || !gaps.isEmpty || stopped == nil
        seconds = duration
        elapsed = stopped.map { max(0,time - $0) }
        realTime = firstDraft ?? realTime
        meter = 0
        draft = ""
        record = ReviewRecord(id:id, date:startedAt, timeZone:startedZone, duration:duration, expected:count,
            original:rows, isPartial:isPartial, gaps:gaps, configuration:configuration,
            inputRevision:inputRevision, measurements:measurements, firstDraft:realTime, labelled:elapsed)
        if let firstUIUpdate {
            record?.measurements.append(String(format:"First draft UI update · %.2f s",firstUIUpdate))
        }
        redraw()
        phase = .done
        save()
        if isPartial {
            notesStatus = "Partial transcript. Check for gaps. Automatic notes paused."
            Self.keepAwake(false)
        } else if hostGenerating {
            pendingHostRevision = 0
            notesBusy = true
            notesStatus = "Writing notes on this iPhone…"
        } else {
            writeNotes(initial:true)
        }
    }
    /// For a host that already launched its own local generation job for the original rows.
    func takeInitialNotes(_ id: UUID, _ summary: MeetingSummary?) {
        guard id == meetingID, phase == .done, record?.revision == 0, pendingHostRevision == 0 else { return }
        pendingHostRevision = nil
        finishNotes(summary, initial:true, started:nil)
    }
    private func redraw() {
        guard let record else { return }
        let view = record.view
        lines = view.lines
        aliases = view.names
        editedRows = view.edited
        canUndo = !record.changes.isEmpty
        voices = Set(lines.map(\.person).filter { $0 != "?" }).count
        notesPanel = record.validated
        details = [record.configuration] + record.gaps + record.measurements
        if let engine = record.notesEngine { details.append("Notes · "+engine) }
        if record.revision > 0 { details.append("Review revision \(record.revision) · \(editedRows.count) edited lines") }
        if let status = record.originalStatus, record.revision > 0 { details.append("Before edits · "+status) }
    }
    private func save() {
        guard let record, !deleted.contains(record.id), record.id == meetingID else { return }
        do {
            try storage.save(record)
            if unsaved { alertText = "" }
            unsaved = false
            history.removeAll { $0.id == record.id }
            history.append(record.item)
            history.sort { $0.date > $1.date }
        } catch {
            unsaved = true
            alertText = "Couldn’t save this meeting. Unlock your phone and retry before leaving."
        }
    }
    func originalLine(_ index: Int) -> ReviewLine? {
        guard let original = record?.original, original.indices.contains(index) else { return nil }
        return original[index]
    }
    func displayName(_ speaker: String) -> String { aliases[speaker] ?? speaker }

    func rename(_ speaker: String, to name: String) {
        let spelling = String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(48))
        guard phase == .done, speaker != "?", !spelling.isEmpty,
              displayName(speaker) != spelling, lines.contains(where: { $0.person == speaker }) else { return }
        guard !aliases.contains(where: { $0.key != speaker && $0.value.caseInsensitiveCompare(spelling) == .orderedSame }) else {
            alertText = "This name is already used by another speaker in this meeting."
            return
        }
        change(.alias(speaker,spelling))
    }
    func relabel(_ index: Int, as speaker: String) {
        guard phase == .done, lines.indices.contains(index),
              (["A","B","?"].contains(speaker) || (speaker == "C" && count >= 3)),
              lines[index].person != speaker || lines[index].voiceUnclear else { return }
        change(.speaker(index,speaker))
    }
    func editText(_ index: Int, to value: String) {
        let text = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard phase == .done, lines.indices.contains(index), !text.isEmpty, text != lines[index].text else { return }
        change(.wording(index,text))
    }
    func undo() {
        guard phase == .done, let change = record?.changes.popLast() else { return }
        apply(change)
    }
    private func change(_ change: ReviewRecord.Change) {
        record?.changes.append(change)
        apply(change)
    }
    private func apply(_ change: ReviewRecord.Change) {
        if !unsaved { alertText = "" }
        record?.revision += 1
        if case .alias = change, notesPanel != nil, !notesBusy {
            // Aliases are display-only. Ownership and evidence remain attached to voice IDs.
            let current = record?.revision
            record?.summaryRevision = current
            redraw()
            save()
            return
        }
        cancelNotes()
        record?.summary = nil
        record?.summaryRevision = nil
        record?.summarySources = []
        record?.overviewSources = []
        record?.notesState = "Changes pending review"
        notesStatus = "Changes pending review"
        redraw()
        save()
        if !isPartial { writeNotes(initial:false,debounce:true) }
        else { notesStatus = "Partial transcript. Check gaps before retrying notes." }
    }
    func regenerateNotes() {
        guard phase == .done, !notesBusy else { return }
        writeNotes(initial:false)
    }
    private func cancelNotes() {
        generationID = UUID()
        generation?.cancel()
        generation = nil
        pendingHostRevision = nil
        notesBusy = false
        Self.keepAwake(false)
    }
    private func writeNotes(initial: Bool, debounce: Bool = false) {
        guard phase == .done, let id = meetingID, let revision = record?.revision, !lines.isEmpty else { return }
        cancelNotes()
        let token = generationID
        let input = lines.enumerated().map { i,row in
            LocalBrief.Turn(id:i+1,speaker:row.voiceUnclear ? nil : row.person,
                            text:row.text,uncertainSpeaker:row.voiceUnclear)
        }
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
        let end = Self.clock
        notesBusy = false
        generation = nil
        Self.keepAwake(false)
        guard let summary, !summary.overview.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              let overviewIDs = summary.citedRows,
              overviewIDs.allSatisfy({ $0 <= lines.count }),
              summary.items.allSatisfy({ !$0.evidence.isEmpty && $0.evidence.allSatisfy { (1...lines.count).contains($0) } }) else {
            notesStatus = "Notes unavailable. Tap refresh to retry on this device."
            record?.notesState = notesStatus
            save()
            return
        }
        let hasOverview = !overviewIDs.isEmpty
        var checked = summary
        for i in checked.items.indices {
            let sources = checked.items[i].evidence.map { lines[$0-1] }
            if isPartial || sources.contains(where: { $0.uncertainWords || $0.voiceUnclear }) {
                checked.items[i].review = true
            }
            if checked.items[i].category == "task", let owner = checked.items[i].owner,
               !sources.contains(where: { !$0.voiceUnclear && $0.person == owner }) {
                checked.items[i].owner = nil
                checked.items[i].review = true
            }
        }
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
        notesStatus = status
        redraw()
        save()
    }

    func open(_ id: UUID) {
        guard phase == .idle, !deleted.contains(id) else { return }
        do {
            let stored = try storage.load(id)
            clearDisplay()
            record = stored
            meetingID = id
            count = stored.expected
            seconds = stored.duration
            realTime = stored.firstDraft
            elapsed = stored.labelled
            reviewing = true
            isPartial = stored.isPartial
            redraw()
            phase = .done
            notesStatus = notesPanel == nil ? "Transcript saved. Tap refresh to prepare notes." : stored.notesState
        } catch { alertText = "Couldn’t open this meeting. Unlock your phone and try again." }
    }
    /// Called only after the UI's destructive confirmation.
    func delete(_ id: UUID) {
        guard history.contains(where: { $0.id == id }), phase == .idle || (phase == .done && meetingID == id) else { return }
        if meetingID == id { cancelNotes() }
        do {
            try storage.remove(id)
            deleted.insert(id)
            releaseCapture?(id)
            history.removeAll { $0.id == id }
            if meetingID == id { clearDisplay(); phase = .idle }
        } catch { alertText = "This meeting couldn’t be removed. Please try again." }
    }
    func ready() {
        guard phase == .done || phase == .failed else { return }
        if unsaved { save(); if unsaved { return } }
        if let id = meetingID { releaseCapture?(id) }
        clearDisplay()
        phase = .idle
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
        voices = 0
        realTime = nil
        elapsed = nil
        reviewing = false
        isPartial = false
        aliases = [:]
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
