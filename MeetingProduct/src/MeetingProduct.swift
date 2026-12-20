import Foundation
import Combine
import FoundationModels
#if os(iOS)
import UIKit
#endif

/// A short-lived edit anchored to the exact source shown in the editor.
/// Its UUID also makes repeated taps on Save idempotent.
struct PersonalTaskDraft: Identifiable, Sendable {
    let id: UUID
    let title: String
    let due: Date?
    let includeTime: Bool
    let isEditing: Bool
    struct Quote: Identifiable, Sendable {
        let id: String
        let speaker: String
        let start: Double?
        let text: String
    }
    let quotes: [Quote]
    let otherTitles: [String]
    var meetingID: UUID { hit.meeting.id }
    var sourceID: String? { !isEditing && inMeeting && hit.kind == .transcript ? hit.id : nil }
    var zone: TimeZone { TimeZone(identifier:hit.meeting.timeZone) ?? .current }
    fileprivate let hit: MeetingSearchHit
    fileprivate let version: UUID
    fileprivate let inMeeting: Bool

    func keepsSavedClock(_ choice:Date?) -> Bool {
        isEditing && includeTime && due != nil && due == choice && hit.duePrecision == .unknown
    }
}

/// Presentation state. The host maps its actual speech service into these UI actions.
/// The app owns the service, the microphone and the original speech event definitions.
@MainActor
final class MeetingProduct: ObservableObject {
    enum Phase: Equatable { case idle, asking, recording, processing, done, failed }
    typealias Generator = @Sendable ([LocalBrief.Turn]) async throws -> MeetingSummary
    /// Protect the Stop handoff synchronously. The SwiftUI view may already
    /// be suspended when a lock or a lost input ends a live recording.
    typealias RequestFinishingTime = (@escaping @MainActor @Sendable () -> Void) -> (() -> Void)?
    var requestFinishingTime: RequestFinishingTime?

    @MainActor private final class FinishingTime {
        private var end: (() -> Void)?
        private var expired = false
        init(_ request: RequestFinishingTime) {
            let release = request { [self] in finish() }
            if expired { release?() }
            else { end = release }
        }
        func finish() {
            guard !expired else { return }
            expired = true
            let release = end
            end = nil
            release?()
        }
    }

    private var finishingTime: FinishingTime?
    private func phaseChanged() {
        if phase != .processing { pendingImportID = nil }
        if phase == .done {
            releaseTimeIfSettled()
            return
        }
        finishingTime?.finish()
        finishingTime = nil
        if phase == .processing, let requestFinishingTime {
            finishingTime = FinishingTime(requestFinishingTime)
        }
    }

    private func releaseTimeIfSettled() {
        guard let current = finishingTime else { return }
        // Transitioning to .done can start the optional summary in the
        // same turn. An expired request can never end the next meeting's.
        Task { @MainActor [weak self] in
            guard let self, self.finishingTime === current, self.phase == .done, !self.notesBusy else { return }
            self.finishingTime = nil
            current.finish()
        }
    }

    @Published private(set) var phase = Phase.idle {
        didSet { if oldValue != phase { phaseChanged() } }
    }
    @Published private(set) var seconds = 0.0
    @Published private(set) var meter: Float = 0
    @Published private(set) var hadHiddenCaptions = false
    private var captionsVisible = true
    @Published private(set) var subtitle = ""
    @Published private(set) var draft = ""
    @Published private(set) var earlyReading: [String] = []
    private(set) var readingThroughMS = 0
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
    @Published private(set) var libraryChange = 0
    @Published private(set) var loadingHistory = false
    @Published private(set) var incompleteHistory = false
    // A list may retain already displayed hits across pure append batches.
    // Any edit, removal, visibility change or replacement invalidates them.
    private(set) var searchGeneration = UUID()
    var loadingOlderMeetings: Bool { loadingHistory && activeRead?.progressive == true && !history.isEmpty }
    @Published private(set) var openingID: UUID?
    /// Only verified meeting tasks enter the shared projection.
    @Published private(set) var actionGroups: [MeetingActionGroup] = []
    private(set) var localActionGroups: [MeetingActionGroup] = []
    @Published private(set) var suggestedGroups: [MeetingActionGroup] = []
    @Published private(set) var homeActions: [MeetingSearchHit] = []
    /// One-based positions resolved from stable source IDs after loading the target meeting.
    @Published private(set) var focusedRows: [Int] = []
    @Published private(set) var realTime: Double?
    @Published private(set) var elapsed: Double?
    @Published private(set) var notesPanel: MeetingSummary?
    private(set) var overviewPassages: [LocalBrief.DigestPassage] = []
    @Published private(set) var notesStatus = ""
    @Published private(set) var notesBusy = false {
        didSet { if oldValue && !notesBusy { releaseTimeIfSettled() } }
    }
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
    private typealias Catalog = [UUID:MeetingSearchIndex]
    private var catalog: Catalog = [:]
    private let backgroundReads: Bool
    private var scanID = UUID()
    private var activeRead: LibraryRead?
    private var readObserver: AnyCancellable?
    private var openID = UUID()
    private var openReader: Task<Result<Opened,Error>,Never>?
    private var changedDuringScan = Set<UUID>()
    private var preparation: Task<Void, Never>?
    var preparingTranscript: Bool { preparation != nil }
    // These belong to saved files, not the currently visible meeting. A
    // quick Back tap still needs the revised tasks to reach the library.
    private var editIndexing: [UUID:Task<Void,Never>] = [:]
    private struct PersonalUpdate {
        let prior: UUID
        let rows: [ReviewRecord.PersonalTask]?
    }
    private struct SavedChange {
        let directory: URL
        let sender: ObjectIdentifier
        let id: UUID
        let index: MeetingSearchIndex?
        let sameFile: Bool
        let personal: PersonalUpdate?
    }
    // Keep other open windows in this process current without another on-disk index.
    private static let changes = PassthroughSubject<SavedChange,Never>()
    private var catalogObserver: AnyCancellable?
    private let generate: Generator?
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
    private var lastProgress = -1

    /// Only the small live clock ticks. Never publish a synthetic audio
    /// duration or feed the UI clock back into the saved recording.
    var recordingClock: Double {
        guard phase == .recording, let began else { return seconds }
        return max(seconds, Self.clock - began)
    }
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
    #if os(iOS)
    private static let awakeOwners = NSHashTable<MeetingProduct>.weakObjects()
    #endif
    private(set) var holdsScreenAwake = false
    private func keepAwake(_ value: Bool) {
        guard holdsScreenAwake != value else { return }
        holdsScreenAwake = value
        #if os(iOS)
        // An independent history controller must not re-enable auto-lock
        // while its parent still owns the recording.
        if value { Self.awakeOwners.add(self) }
        else { Self.awakeOwners.remove(self) }
        UIApplication.shared.isIdleTimerDisabled = Self.awakeOwners.anyObject != nil
        #endif
    }

    init(storage: MeetingHistory = MeetingHistory(), engine: String = "Apple Foundation Models",
         availability: String? = nil, notesTimeout: Duration = .seconds(55),
         backgroundReads: Bool = false, sharingHistoryFrom source: MeetingProduct? = nil,
         generator: Generator? = nil) {
        self.storage = storage
        self.backgroundReads = backgroundReads
        self.notesTimeout = notesTimeout
        self.generate = generator
        self.engineName = engine
        self.notesAvailability = availability ?? "Local notes ready."
        if let source, !source.loadingHistory || backgroundReads, source.storage.localNotes == storage.localNotes,
           source.storage.directory.standardizedFileURL == storage.directory.standardizedFileURL {
            // Browsing while recording or finishing shares the immutable index.
            // A new browser can also join a scan already in progress.
            catalog = source.catalog
            incompleteHistory = source.incompleteHistory
            if let read = source.activeRead {
                changedDuringScan = source.changedDuringScan
                observe(read,token:scanID)
            }
            rebuildLists()
        } else {
            refreshHistory()
        }
        catalogObserver = Self.changes.sink { [weak self] change in
            guard let self, change.sender != ObjectIdentifier(self),
                  change.directory == self.storage.directory.standardizedFileURL else { return }
            if change.sameFile {
                guard let version = change.index?.storageVersion,
                      self.catalog[change.id]?.storageVersion == version else { return }
            }
            if change.index == nil { self.editIndexing.removeValue(forKey:change.id)?.cancel() }
            self.willChangeCatalog(change.id, sameFile:change.sameFile)
            self.catalog[change.id] = change.index
            // In another clean window adopt only the authored rows. An edit
            // based on a different version or waiting for disk must never be
            // silently replaced by a concurrent save.
            if let update = change.personal, let version = change.index?.storageVersion,
               self.phase == .done, self.deletingID == nil, !self.unsaved,
               self.record?.id == change.id, self.record?.storageVersion == update.prior {
                let restart = self.notesBusy
                if restart { self.cancelNotes() }
                self.record?.personalTasks = update.rows
                self.record?.storageVersion = version
                if restart { self.writeNotes(initial:false,debounce:true) }
            }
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
    /// Reuse the active library even when its directory is supplied by the host.
    /// The browser has no microphone connection or pending recording of its own.
    func libraryBrowser() -> MeetingProduct {
        MeetingProduct(storage:storage, backgroundReads:true, sharingHistoryFrom:self)
    }

    func actionCounts(for id: UUID) -> (confirmed: Int, pending: Int) {
        guard let index = catalog[id] else { return (0,0) }
        return ((index.group?.actions.count ?? 0) + index.personalTasks.count,index.suggestions.count)
    }

    func setAvailability(_ problem: String?) {
        canRecord = problem == nil && startCapture != nil && endCapture != nil
        readiness = problem ?? (canRecord ? notesAvailability : "Waiting for the on-device recorder.")
    }
    private struct Scan: Sendable {
        var entries: Catalog
        let unreadable: Int
        init(entries:Catalog, unreadable:Int) {
            self.entries = entries
            self.unreadable = unreadable
        }
        init(_ storage: MeetingHistory) throws {
            let result = try storage.records()
            entries = Dictionary(result.items.map { ($0.id,MeetingSearchIndex($0)) },
                                 uniquingKeysWith:{ first,_ in first })
            unreadable = result.unreadable
        }
    }

    /// One reader for the recording screen and any browsers it creates.
    /// Subscribers own the work, so dismissing the last one stops the scan.
    @MainActor private final class LibraryRead {
        enum Update: Sendable {
            case append(Catalog)
            case finished(Scan?)
        }
        let updates = PassthroughSubject<Update,Never>()
        let progressive: Bool
        private var worker: Task<Void,Never>?

        init(storage:MeetingHistory, progressive:Bool) {
            self.progressive = progressive
            let publish: @MainActor @Sendable (Update) -> Void = { [weak self] value in
                self?.updates.send(value)
            }
            worker = Task.detached(priority:.userInitiated) {
                do {
                    var entries = Catalog(), batch = Catalog()
                    var limit = 1
                    var nextUpdate = ProcessInfo.processInfo.systemUptime + 1.5
                    let unreadable = try await storage.scanIndexes { index, last in
                        try Task.checkCancellation()
                        entries[index.meeting.id] = index
                        guard progressive, !last else { return }
                        batch[index.meeting.id] = index
                        // Show the newest immediately. Amortize later list
                        // rebuilds while still making progress on long files.
                        if batch.count >= limit || ProcessInfo.processInfo.systemUptime >= nextUpdate {
                            try Task.checkCancellation()
                            await publish(.append(batch))
                            batch.removeAll(keepingCapacity:true)
                            limit = min(64,limit * 4)
                            nextUpdate = ProcessInfo.processInfo.systemUptime + 1.5
                        }
                    }
                    try Task.checkCancellation()
                    await publish(.finished(Scan(entries:entries,unreadable:unreadable)))
                } catch {
                    if !Task.isCancelled { await publish(.finished(nil)) }
                }
            }
        }
        deinit { worker?.cancel() }
    }

    private func observe(_ read:LibraryRead, token:UUID) {
        loadingHistory = true
        activeRead = read
        readObserver = read.updates.sink { [weak self] update in
            guard let self, self.scanID == token else { return }
            switch update {
            case .append(let batch):
                var added = false
                for (id,index) in batch where !self.changedDuringScan.contains(id) && !self.deleted.contains(id) {
                    self.catalog[id] = index
                    added = true
                }
                if added { self.rebuildLists(appending:true) }
            case .finished(let snapshot):
                self.applyScan(snapshot,token:token)
            }
        }
    }

    private func willChangeCatalog(_ id: UUID, sameFile: Bool = false) {
        if loadingHistory { changedDuringScan.insert(id) }
        if !sameFile && openingID == id { cancelOpen() }
    }

    private static let historyUnavailable = "Couldn’t open meeting history on this device."
    private static let historyIncomplete = "Some meetings couldn’t be read. Unlock your phone and retry."

    /// A locked device can yield an empty catalog even though meetings are
    /// present. Re-read only after an incomplete scan. Never displace an edit.
    func retryHistoryIfNeeded() {
        guard incompleteHistory, !loadingHistory, activeRead == nil else { return }
        refreshHistory()
    }

    private func refreshHistory() {
        let token = UUID()
        scanID = token
        readObserver = nil
        activeRead = nil
        changedDuringScan.removeAll()
        guard backgroundReads else {
            loadingHistory = true
            applyScan(try? Scan(storage), token:token)
            return
        }
        // An existing catalog stays intact until its replacement is ready.
        observe(LibraryRead(storage:storage,progressive:catalog.isEmpty),token:token)
    }

    private func applyScan(_ snapshot: Scan?, token: UUID) {
        guard scanID == token else { return }
        defer {
            changedDuringScan.removeAll()
            readObserver = nil
            activeRead = nil
            loadingHistory = false
        }
        guard var snapshot else {
            incompleteHistory = true
            if !unsaved { alertText = Self.historyUnavailable }
            return
        }
        // If a save or deletion raced the read, prefer the later in-process
        // change, including a nil entry. Never resurrect a removed record.
        for id in changedDuringScan { snapshot.entries[id] = catalog[id] }
        for id in deleted { snapshot.entries[id] = nil }
        catalog = snapshot.entries
        incompleteHistory = snapshot.unreadable > 0
        rebuildLists(appending:activeRead?.progressive == true)
        if !unsaved && (alertText.isEmpty || alertText == Self.historyUnavailable || alertText == Self.historyIncomplete) {
            alertText = incompleteHistory ? Self.historyIncomplete : ""
        }
    }

    private var writingElsewhere: UUID?
    func hideActiveRecording(_ id:UUID?) {
        writingElsewhere = id
        rebuildLists()
    }
    private func rebuildLists(appending:Bool = false) {
        if !appending { searchGeneration = UUID() }
        defer { libraryChange &+= 1 }
        let visible = catalog.values.filter { $0.meeting.id != writingElsewhere }
        history = visible.map(\.meeting).sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
        }
        actionGroups = visible.compactMap(\.group).sorted(by:MeetingActionGroup.precedes)
        localActionGroups = visible.contains(where: { !$0.personalTasks.isEmpty }) ?
            visible.compactMap(\.localGroup).sorted(by:MeetingActionGroup.precedes) : actionGroups
        suggestedGroups = history.compactMap { meeting in
            guard let hits = catalog[meeting.id]?.suggestions, !hits.isEmpty else { return nil }
            return MeetingActionGroup(meeting:meeting,actions:hits)
        }
        // Interleave groups on the home screen so one meeting's undated
        // actions cannot hide an earlier deadline from another meeting.
        homeActions = localActionGroups.flatMap(\.actions).enumerated().sorted {
            let left = $0.element.homeDeadline, right = $1.element.homeDeadline
            if left == right { return $0.offset < $1.offset }
            return (left ?? .distantFuture) < (right ?? .distantFuture)
        }.map(\.element)
    }
    private func updateCatalog(_ id: UUID, record: ReviewRecord?, prepared: MeetingSearchIndex? = nil,
                               sameFile: Bool = false, personal: PersonalUpdate? = nil) {
        if record == nil { editIndexing.removeValue(forKey:id)?.cancel() }
        let index = record.map { stored in
            prepared?.savedCopy(version: stored.storageVersion) ?? MeetingSearchIndex(stored)
        }
        willChangeCatalog(id,sameFile:sameFile)
        catalog[id] = index
        rebuildLists()
        Self.changes.send(SavedChange(directory:storage.directory.standardizedFileURL,
                            sender:ObjectIdentifier(self),id:id,index:index,sameFile:sameFile,personal:personal))
    }

    /// No disk or inference work occurs while typing. An exact day query
    /// ranks meetings held that day, then tasks due, then literal matches.
    /// Other queries rank titles, prefixes, phrases and all-word matches.
    func search(_ query: String, filter: MeetingSearchKind = .all,
                referenceDate: Date = Date()) -> [MeetingSearchHit] {
        Self.rank(query, filter:filter, referenceDate:referenceDate, history:history, catalog:catalog)
    }

    /// A library snapshot shares immutable buffers. Cancel superseded searches
    /// between meetings and again inside a long transcript. Never publish an old
    /// result after a rename, correction, save or deletion.
    func searchLibrary(_ query: String, filter: MeetingSearchKind, revision: Int,
                       referenceDate: Date = Date()) async -> [MeetingSearchHit]? {
        guard revision == libraryChange, !Task.isCancelled, !loadingHistory || !history.isEmpty else { return nil }
        let worker = Task.detached(priority:.userInitiated) { [history, catalog] in
            Self.rank(query, filter:filter, referenceDate:referenceDate, history:history, catalog:catalog)
        }
        let matches = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard revision == libraryChange, !Task.isCancelled else { return nil }
        return matches
    }

    private nonisolated static func rank(_ query: String, filter: MeetingSearchKind,
                                          referenceDate: Date, history: [MeetingListItem],
                                          catalog: Catalog) -> [MeetingSearchHit] {
        let literal = query.trimmingCharacters(in:.whitespacesAndNewlines)
        if literal.isEmpty && (filter == .all || filter == .meetings) {
            // Every index starts with its meeting. A whitespace-only query
            // should show recent meetings, not thousands of transcript rows.
            return history.compactMap { catalog[$0.id]?.documents.first?.hit }
        }
        let phrase = MeetingSearchIndex.normalize(literal)
        let terms = phrase.split(separator:" ").map(String.init)
        // Canonical decomposition handles equivalent spellings. An ASCII-only
        // body cannot contain a remaining non-ASCII character, even as part
        // of an all-word match. Date matches below still have priority.
        let needsUnicode = phrase.decomposedStringWithCanonicalMapping.utf8.contains { $0 >= 128 }
        let dateQuery = MeetingDateQuery(literal)
        var days = [String:DateInterval]()
        var ranked = [[MeetingSearchHit]](repeating:[],count:9)
        for item in history {
            if Task.isCancelled { return [] }
            guard let index = catalog[item.id] else { continue }
            if let dateQuery, days[item.timeZone] == nil {
                days[item.timeZone] = dateQuery.interval(reference:referenceDate,timeZone:item.timeZone)
            }
            let day = days[item.timeZone]
            for (position,doc) in index.documents.enumerated() {
                if position.isMultiple(of: 128) && Task.isCancelled { return [] }
                guard filter == .all || filter == doc.hit.kind else { continue }
                if let day, let reason = doc.hit.match(in:day) {
                    var hit = doc.hit
                    hit.dateMatch = reason
                    ranked[hit.kind == .meetings ? 8 : 7].append(hit)
                    continue
                }
                if needsUnicode && doc.ascii { continue }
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
    func recordingBegan(_ id: UUID, continuesWhenLocked: Bool = false) {
        guard id == meetingID, phase == .asking else { return }
        began = Self.clock
        phase = .recording
        subtitle = ""
        // A foreground-only take would end on automatic lock. Once the
        // user opts into background audio the display may sleep normally.
        keepAwake(!continuesWhenLocked)
    }
    func setCaptionsVisible(_ visible: Bool, for id: UUID) {
        guard id == meetingID, phase == .recording || phase == .asking else { return }
        captionsVisible = visible
        if !visible && phase == .recording {
            if !hadHiddenCaptions { hadHiddenCaptions = true }
            if meter != 0 { meter = 0 }
        }
    }

    /// Accept a replacement snapshot, never append overlapping drafts.
    func display(_ id: UUID, sequence: Int, seconds time: Double, level: Float, caption: String) {
        guard id == meetingID, phase == .recording, captionsVisible, sequence > lastSequence,
              time.isFinite, time >= seconds else { return }
        lastSequence = sequence
        seconds = time
        meter = level.isFinite ? max(0,min(1,level)) : 0
        if draft != caption { draft = caption }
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
        guard persistChanges(prepared: currentIndex) else { return }
        visibleElapsed = record?.visibleElapsed
        details.append(item)
        onScreenUpdate?(id,stage)
    }
    func stop() {
        guard phase == .recording, let id = meetingID else { return }
        processing(id, message:"Finishing the transcript…")
        endCapture?(id)
    }
    /// The host can release its file, models and reader while the product
    /// is still preparing the transcript. Keep cancellation tied to this
    /// import until publication, failure or cancellation closes processing.
    private(set) var pendingImportID: UUID?

    func cancelImport(_ id: UUID) {
        guard phase == .processing, pendingImportID == id else { return }
        cancelled(id)
    }

    /// Imported audio joins the same finishing pipeline as a microphone capture.
    @discardableResult func beginImport(_ id: UUID, recordedAt: Date) -> Bool {
        guard deletingID == nil, phase == .idle else { return false }
        clearDisplay()
        meetingID = id
        pendingImportID = id
        startedAt = recordedAt
        startedZone = TimeZone.current.identifier
        phase = .processing
        processing(id, message: "Reading recording…")
        return true
    }
    func setImportDate(_ id: UUID, recordedAt: Date) {
        guard meetingID == id, phase == .processing else { return }
        startedAt = recordedAt
    }
    /// This temporary text is never indexed, saved, sent to agents or used
    /// to make notes. Only a completed handoff can populate the library.
    func offerSection(_ id: UUID, throughMS: Int, passages: [String]) {
        guard meetingID == id, phase == .processing, !preparingTranscript, !passages.isEmpty,
              earlyReading.isEmpty || readingThroughMS > 0, throughMS > readingThroughMS else { return }
        readingThroughMS = throughMS
        earlyReading.append(contentsOf: passages)
    }

    func offerReading(_ id: UUID, passages: [String]) {
        guard meetingID == id, phase == .processing, !preparingTranscript,
              earlyReading.isEmpty || readingThroughMS > 0, !passages.isEmpty else { return }
        readingThroughMS = 0
        earlyReading = passages
    }
    func inferenceProgress(_ id: UUID, order: Int, message: String) {
        // A queued callback can arrive after cancellation or even after a
        // different meeting has started. Never reopen or roll a pass back.
        guard meetingID == id, phase == .processing, !preparingTranscript, order > lastProgress else { return }
        lastProgress = order
        if subtitle != message { subtitle = message }
    }
    func processing(_ id: UUID, message: String) {
        guard meetingID == id, phase == .recording || phase == .processing else { return }
        if stopped == nil { stopped = Self.clock }
        // Final recognition needs the foreground after microphone release.
        keepAwake(true)
        meter = 0
        phase = .processing
        subtitle = message
    }
    func fail(_ id: UUID, reason: String, retryable: Bool = false) {
        guard id == meetingID, [.asking,.recording,.processing].contains(phase) else { return }
        cancelPreparation()
        phase = .failed
        readingThroughMS = 0
        earlyReading = []
        draft = ""
        canRetry = retryable && retryCapture != nil
        subtitle = reason
        meter = 0
        keepAwake(false)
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
        keepAwake(true)
        retryCapture(id)
    }

    /// No transcript, dates or notes are fabricated for empty or interrupted capture.
    func present(_ id: UUID, rows: [ReviewLine], duration: Double, partial: Bool = false,
                 gaps: [String] = [], configuration: String, inputRevision: String,
                 measurements: [String] = [], firstDraft: Double? = nil, hostGenerating: Bool = false,
                 knownSpeakerIDs: [String] = [], reviewItems: [SpeechReview] = [],
                 suggestedNames: [String:String] = [:], nameOrigins: [String:String] = [:]) {
        guard id == meetingID, !preparingTranscript, !deleted.contains(id),
              [.processing,.recording].contains(phase) else { return }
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
            reviewItems:reviewItems.isEmpty ? nil : reviewItems,
            suggestedNames:suggestedNames.isEmpty ? nil : suggestedNames,
            nameOrigins:nameOrigins.isEmpty ? nil : nameOrigins)
        if let firstUIUpdate {
            record?.measurements.append(String(format:"First draft UI update · %.2f s",firstUIUpdate))
        }
        if isPartial {
            notesStatus = "Partial transcript. Check the gaps before using this record."
            record?.notesState = notesStatus
        }
        if backgroundReads, storage.localNotes, !hostGenerating, var source = record {
            // Once a microphone recording has returned a validated terminal
            // transcript, persist that original before generating excerpts.
            // A fresh launch can reconstruct notes from the exact saved rows.
            // Imports can still be cancelled here and retain their source file.
            if began != nil {
                do {
                    try storage.save(&source)
                } catch {
                    // A locked device may defer protected writes. The normal
                    // publication path retries, handles conflicts and shows
                    // any remaining error. Preserve even a post-write token.
                }
                record = source
            }
            let initial = source
            // The source is immutable until publication. No background worker
            // may write a file or resurrect a cancelled recording.
            phase = .processing
            subtitle = isPartial ? "Organizing transcript…" : "Finding decisions and tasks…"
            let worker = Task.detached(priority: .userInitiated) { () -> (ReviewRecord,MeetingSearchIndex,LocalBrief.Prepared?)? in
                guard !Task.isCancelled else { return nil }
                var prepared = initial
                let brief = prepared.prepareLocalBrief()
                guard !Task.isCancelled else { return nil }
                return (prepared, MeetingSearchIndex(prepared), brief)
            }
            preparation = Task { [weak self] in
                let value = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: { worker.cancel() }
                guard let (prepared,index,brief) = value else { return }
                guard let self, !Task.isCancelled, self.meetingID == id, self.phase == .processing,
                      self.deletingID == nil, !self.deleted.contains(id) else { return }
                self.preparation = nil
                self.record = prepared
                self.publishTranscript(id, hostGenerating: false, index: index, brief:brief)
            }
            return
        }
        let brief = storage.localNotes ? record?.prepareLocalBrief() : nil
        publishTranscript(id, hostGenerating: hostGenerating, brief:brief)
    }

    private func cancelPreparation() {
        guard let preparation else { return }
        preparation.cancel()
        self.preparation = nil
        #if os(iOS)
        if let meetingID { VoiceMemory.shared.discardTemp(for: meetingID) }
        #endif
    }

    private func publishTranscript(_ id: UUID, hostGenerating: Bool, index: MeetingSearchIndex? = nil,
                                   brief:LocalBrief.Prepared? = nil) {
        readingThroughMS = 0
        earlyReading = []
        guard persistChanges(prepared: index) else { return }
        redraw()
        phase = .done
        if isPartial {
            keepAwake(false)
        } else if hostGenerating {
            pendingHostRevision = 0
            notesBusy = true
            notesStatus = "Writing notes on this iPhone…"
            watchNotes(id:id,revision:0)
        } else {
            writeNotes(initial:true,brief:brief)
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
    private func redraw(waitingForNotes: Bool = false) {
        guard let record else { return }
        let snapshot = record.snapshot
        let view = snapshot.view
        lines = view.lines
        reviewItems = snapshot.pendingReviews
        aliases = view.names
        editedRows = view.edited
        canUndo = !record.changes.isEmpty
        speakerIDs = snapshot.speakerIDs
        gaps = record.gaps
        visibleElapsed = record.visibleElapsed
        voices = Set(lines.lazy.filter { !$0.voiceUnclear }.map(\.person)).count
        notesPanel = snapshot.validated
        // Index creation already scored the whole transcript. Reuse it only
        // for the same saved file, never after an unsaved review edit.
        if waitingForNotes || record.isPartial || (notesPanel?.citedRows?.isEmpty == false && notesPanel?.isTopicLead != true) {
            overviewPassages = []
        } else if !unsaved, let version = record.storageVersion, let saved = catalog[record.id],
                  saved.storageVersion == version, let passages = saved.overviewPassages {
            overviewPassages = passages
        } else {
            overviewPassages = snapshot.displayPassages ?? (notesPanel == nil ? snapshot.overviewPassages : [])
        }
        details = [record.configuration] + record.gaps + record.measurements
        if let engine = record.notesEngine { details.append("Notes · "+engine) }
        if record.revision > 0 { details.append("Review revision \(record.revision) · \(editedRows.count) edited lines") }
        if let status = record.originalStatus, record.revision > 0 { details.append("Before edits · "+status) }
    }
    /// Publish only if this controller still owns the current snapshot.
    /// Ordinary write failures preserve the unsaved transcript for retry.
    private var currentIndex: MeetingSearchIndex? {
        guard !unsaved, let record, let version = record.storageVersion, let index = catalog[record.id],
              index.storageVersion == version else { return nil }
        return index
    }

    var savingLiveTranscript: Bool { phase == .processing && began != nil && record?.storageVersion == nil }
    var hasPendingSave: Bool { phase == .done && unsaved }

    /// An old screen can outlive a replacement in another window. A task is
    /// actionable only on the exact saved revision shared by screen and index.
    var currentMeetingActions: [MeetingSearchHit] {
        guard phase == .done, deletingID == nil, let record, meetingID == record.id,
              let group = currentIndex?.group, group.id == record.id else { return [] }
        let source = record.sourceRevision
        return group.actions.filter { $0.source == source }
    }

    var currentPersonalTasks: [MeetingSearchHit] {
        guard phase == .done, deletingID == nil, let record, record.id == meetingID,
              let index = currentIndex else { return [] }
        let source = record.sourceRevision
        return index.personalTasks.filter { $0.source == source }
    }

    func personalTaskIsCurrent(_ hit:MeetingSearchHit) -> Bool {
        hit.entry?.personalID != nil && taskIsCurrent(hit)
    }

    // A destination or status callback can outlive its card in another
    // window. A personal title edit keeps both its receipt and status key.
    func taskIsCurrent(_ hit:MeetingSearchHit) -> Bool {
        guard hit.kind == .actions, deletingID != hit.meeting.id,
              let index = catalog[hit.meeting.id] else { return false }
        // A date search decorates the hit without changing the task.
        var task = hit
        task.dateMatch = nil
        return task.entry?.personalID == nil
            ? index.group?.actions.contains(task) == true
            : index.personalTasks.contains(task)
    }

    /// Search only this saved meeting. The immutable index and transcript
    /// share their storage. A search result holds only offsets and times.
    struct TranscriptSources: Identifiable, Sendable {
        enum Purpose: Sendable { case find, task }
        let purpose: Purpose
        let id: UUID
        let index: MeetingSearchIndex

        struct Match: Identifiable, Sendable {
            let id: Int
            let start: Double?
        }

        func matching(_ query:String) throws -> [Match] {
            try Task.checkCancellation()
            let phrase = MeetingSearchIndex.normalize(String(query.prefix(160)))
            let terms = phrase.split(separator:" ").map(String.init)
            if phrase.isEmpty && !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { return [] }
            var matches = [Match]()
            for (i,doc) in index.documents.enumerated() {
                if i.isMultiple(of:32) { try Task.checkCancellation() }
                guard doc.hit.kind == .transcript, !doc.hit.turnIDs.isEmpty,
                      doc.score(phrase,terms:terms) != nil else { continue }
                matches.append(Match(id:i,start:doc.transcriptStart))
            }
            return matches
        }
    }

    func transcriptSources(for purpose:TranscriptSources.Purpose) -> TranscriptSources? {
        guard phase == .done, deletingID == nil, !lines.isEmpty, let index = currentIndex,
              meetingID == index.meeting.id, let version = index.storageVersion else { return nil }
        if purpose == .task && (isPartial || !gaps.isEmpty || index.meeting.isPartial) { return nil }
        return TranscriptSources(purpose:purpose,id:version,index:index)
    }

    /// Search and navigation may outlive an edit or a meeting switch.
    func currentTranscriptRow(_ hit: MeetingSearchHit) -> Int? {
        guard phase == .done, deletingID == nil, hit.kind == .transcript,
              meetingID == hit.meeting.id, let index = currentIndex, index.contains(hit),
              let id = hit.turnIDs.first, let position = lines.firstIndex(where:{ $0.id == id })
        else { return nil }
        return position + 1
    }

    func personalDraft(turnID:String) -> PersonalTaskDraft? {
        guard let hit = currentIndex?.documents.first(where:{
            $0.hit.kind == .transcript && $0.hit.turnIDs.first == turnID
        })?.hit else { return nil }
        return personalDraft(hit)
    }

    func personalDraft(_ hit:MeetingSearchHit) -> PersonalTaskDraft? {
        let editing = hit.entry?.personalID
        guard !hit.meeting.isPartial, !hit.turnIDs.isEmpty,
              hit.kind == .transcript || (hit.kind == .notes && hit.entry?.isActionCandidate == true) ||
                (hit.kind == .actions && editing != nil),
              let index = catalog[hit.meeting.id], let version = index.storageVersion,
              reviewIsCurrent(hit,version:version,inMeeting:phase == .done), index.contains(hit)
        else { return nil }
        let selected = Set(hit.turnIDs)
        var quotes = [PersonalTaskDraft.Quote]()
        for doc in index.documents where doc.hit.kind == .transcript {
            let row = doc.hit
            guard let id = row.turnIDs.first, selected.contains(id) else { continue }
            let excerpt = row.title.prefix(420)
            quotes.append(.init(id:id, speaker:row.detail, start:doc.transcriptStart,
                                text:String(excerpt) + (excerpt.endIndex == row.title.endIndex ? "" : "…")))
            if quotes.count == min(3,selected.count) { break }
        }
        guard !quotes.isEmpty else { return nil }
        let saved = editing.flatMap { index.unresolvedPersonalClocks[$0] }
        let timed: Bool
        if case .clock = hit.duePrecision { timed = true } else { timed = saved != nil }
        return PersonalTaskDraft(id:editing ?? UUID(),title:editing == nil ? "" : hit.title,
            due:editing == nil ? nil : (hit.dueDate ?? saved),includeTime:editing != nil && timed,
            isEditing:editing != nil,quotes:quotes,
            otherTitles:index.personalTasks.filter {
                $0.entry?.personalID != editing && Set($0.turnIDs) == selected
            }.map(\.title),hit:hit,version:version,inMeeting:phase == .done)
    }

    /// Re-selecting a quote is navigation, never an instruction to save.
    /// Keep this draft's identity and require the exact same saved revision.
    func changeSource(for draft:PersonalTaskDraft) -> TranscriptSources? {
        guard !draft.isEditing, draft.inMeeting, draft.hit.kind == .transcript,
              draft.meetingID == meetingID, let source = transcriptSources(for:.task),
              source.id == draft.version, source.index.contains(draft.hit) else { return nil }
        return source
    }

    func changingSource(of draft:PersonalTaskDraft, to hit:MeetingSearchHit) -> PersonalTaskDraft? {
        guard hit.kind == .transcript, hit.meeting.id == draft.meetingID,
              let source = changeSource(for:draft), source.index.contains(hit),
              let updated = personalDraft(hit), updated.version == source.id else { return nil }
        return PersonalTaskDraft(id:draft.id, title:draft.title, due:draft.due, includeTime:draft.includeTime,
            isEditing:false,quotes:updated.quotes,otherTitles:updated.otherTitles,
            hit:hit,version:source.id,inMeeting:true)
    }

    // Personal tasks are separate from edits. They cannot confirm a speaker,
    // change a date in the transcript or validate an uncertain summary item.
    func savePersonalTask(_ draft:PersonalTaskDraft, title:String, due:Date?, includeTime:Bool = false) async -> Bool {
        guard let clean = ReviewRecord.PersonalTask.cleanTitle(title) else { return false }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = draft.zone
        let keepClock = includeTime && draft.keepsSavedClock(due)
        let chosen = keepClock ? due : due.flatMap { day in
            includeTime ? calendar.dateInterval(of:.minute,for:day)?.start : calendar.startOfDay(for:day)
        }
        guard due == nil || chosen != nil else { return false }
        let task = ReviewRecord.PersonalTask(id:draft.id,title:clean,turnIDs:draft.hit.turnIDs,
            due:chosen,includeTime:includeTime && chosen != nil)
        return await commitPersonalTask(draft,replacingWith:task,keepClock:keepClock)
    }

    func removePersonalTask(_ draft:PersonalTaskDraft) async -> Bool {
        guard draft.isEditing else { return false }
        return await commitPersonalTask(draft,replacingWith:nil)
    }

    private func commitPersonalTask(_ draft:PersonalTaskDraft, replacingWith next:ReviewRecord.PersonalTask?,
                                    keepClock:Bool = false) async -> Bool {
        let hit = draft.hit
        guard reviewIsCurrent(hit,version:draft.version,inMeeting:draft.inMeeting),
              let original = catalog[hit.meeting.id], original.contains(hit) else { return false }
        let directory = storage, open = draft.inMeeting ? record : nil
        let worker = Task.detached(priority:.userInitiated) { () -> (MeetingHistory.PendingReplacement?,MeetingSearchIndex)? in
            guard !Task.isCancelled,
                  var copy = open ?? (try? directory.load(hit.meeting.id)),
                  copy.id == hit.meeting.id, !copy.isPartial, copy.gaps.isEmpty,
                  copy.sourceRevision == hit.source, copy.storageVersion == draft.version else { return nil }
            var rows = copy.personalTasks ?? []
            let position = rows.firstIndex(where:{ $0.id == draft.id })
            guard draft.isEditing == (position != nil) else { return nil }
            // Compare the exact persisted instant before accepting a title-only edit.
            if keepClock {
                guard let position, let next, next.includeTime, rows[position].includeTime,
                      rows[position].due == next.due else { return nil }
            }
            let sourceIDs = Set(hit.turnIDs)
            if let position {
                guard rows[position].turnIDs == hit.turnIDs else { return nil }
                if rows[position] == next { return (nil,original) }
                rows.remove(at:position)
            }
            if let next {
                guard !rows.contains(where:{
                    Set($0.turnIDs) == sourceIDs && $0.title.caseInsensitiveCompare(next.title) == .orderedSame
                }) else { return nil }
                rows.insert(next,at:position ?? rows.endIndex)
            }
            copy.personalTasks = rows.isEmpty ? nil : rows
            guard !Task.isCancelled else { return nil }
            var updated = original
            updated.updatePersonalTasks(copy,lines:copy.snapshot.view.lines)
            guard updated.personalTasks.count == rows.count else { return nil }
            if !keepClock, let next, let due = next.due {
                guard let hit = updated.personalTasks.first(where:{ $0.entry?.personalID == next.id }),
                      hit.dueDate == due else { return nil }
            }
            guard !Task.isCancelled, let ready = try? directory.prepareReplacement(copy) else { return nil }
            return (ready,updated)
        }
        let result = await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
        guard !Task.isCancelled, let result,
              reviewIsCurrent(hit,version:draft.version,inMeeting:draft.inMeeting) else { return false }
        guard let prepared = result.0 else { return true }
        let saved: ReviewRecord
        do { saved = try storage.commit(prepared) }
        catch {
            refreshHistory()
            return false
        }
        // A running notes pass uses an earlier file token. Restart that pass
        // only, preserving the authored task even if the new notes fail.
        let restart = draft.inMeeting && notesBusy
        if draft.inMeeting {
            if restart { cancelNotes() }
            record = saved
        }
        updateCatalog(saved.id,record:saved,prepared:result.1,
                      personal:PersonalUpdate(prior:draft.version,rows:saved.personalTasks))
        if restart { writeNotes(initial:false,debounce:true) }
        return true
    }

    var currentMeetingSuggestions: [MeetingSearchHit] {
        guard phase == .done, deletingID == nil, let record, meetingID == record.id,
              let index = currentIndex else { return [] }
        let source = record.sourceRevision
        return index.suggestions.filter { $0.source == source }
    }

    /// Complete file protection can defer the first save until unlock.
    /// Preserve the existing conflict checks and keep the meeting open.
    func retryPendingSave() {
        guard unsaved, phase == .done, deletingID == nil else { return }
        _ = persistChanges()
    }

    private func persistChanges(prepared: MeetingSearchIndex? = nil) -> Bool {
        guard deletingID == nil, var snapshot = record, !deleted.contains(snapshot.id), snapshot.id == meetingID else { return false }
        let index = prepared.flatMap { item in
            item.meeting.id == snapshot.id && item.storageVersion == snapshot.storageVersion ? item : nil
        }
        do {
            try storage.save(&snapshot)
            record = snapshot
            if unsaved { alertText = "" }
            unsaved = false
            updateCatalog(snapshot.id,record:snapshot,prepared:index)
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

    func setMeetingTitle(_ value: String, meeting id: UUID) {
        guard phase == .done, let record, record.id == id, meetingID == id, deletingID == nil else { return }
        let title = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard title.count <= 100, title.unicodeScalars.count <= 256, title.rangeOfCharacter(from:.controlCharacters) == nil,
              (record.customTitle ?? "") != title else { return }
        change(.title(title))
    }
    /// All three naming entry points show the same issue before submitting.
    /// Never silently truncate a name or confuse two visually identical labels.
    func speakerNameIssue(_ speaker: String, _ name: String) -> String? {
        let spelling = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !spelling.isEmpty else { return nil }
        guard spelling.count <= 48 else { return "Use up to 48 characters for the name." }
        guard spelling.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil else {
            return "Use a single line for the name."
        }
        func normalized(_ label: String) -> String {
            label.lowercased().split(whereSeparator:\.isWhitespace).joined(separator:" ")
        }
        let candidate = normalized(spelling)
        if ["?", "unidentified", "speaker unconfirmed"].contains(candidate) {
            return "Choose a name that isn’t used for an uncertain speaker."
        }
        for (index,key) in speakerIDs.enumerated() {
            let label = displayName(key)
            if aliases[key] == nil && candidate == "speaker \(index+1)" {
                return "Choose a name that’s different from a speaker label."
            }
            if key != speaker && (normalized(label) == candidate ||
                (label == key && normalized("Speaker \(key)") == candidate)) {
                return "This name is already used by another speaker in this meeting."
            }
        }
        return nil
    }

    func rename(_ speaker: String, to name: String) {
        let spelling = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard phase == .done, speakerIDs.contains(speaker), !spelling.isEmpty,
              aliases[speaker] != spelling, lines.contains(where: { $0.person == speaker }) else { return }
        if let issue = speakerNameIssue(speaker, spelling) {
            alertText = issue
            return
        }
        change(.alias(speaker,spelling))
    }
    func clearSpeakerName(_ speaker: String) {
        guard phase == .done, aliases[speaker] != nil, speakerIDs.contains(speaker) else { return }
        change(.alias(speaker,""))
    }
    func relabel(_ index: Int, as speaker: String) {
        guard phase == .done, lines.indices.contains(index),
              speaker == "?" || speakerIDs.contains(speaker),
              lines[index].person != speaker || lines[index].voiceUnclear else { return }
        change(.turnVoice(lines[index].id,speaker))
    }
    /// Guard the confirmation dialog against changed meetings and newer edits.
    /// The selected destination keeps its name, even when a suggestion exists
    /// for the source. No voice samples or profiles are changed.
    @discardableResult
    func combineVoice(_ from: String, into target: String, at revision: ReviewRecord.SourceRevision) -> Bool {
        guard phase == .done, deletingID == nil, record?.sourceRevision == revision,
              from != target, speakerIDs.contains(from), speakerIDs.contains(target),
              lines.contains(where: { $0.person == from && !$0.voiceUnclear }),
              lines.contains(where: { $0.person == target && !$0.voiceUnclear }) else { return false }
        change(.combineVoice(from:from, into:target))
        return !unsaved && record?.revision == revision.revision + 1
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
        let background = backgroundReads && storage.localNotes && !isPartial
        if change.displayOnly, notesPanel != nil, !notesBusy || background {
            // A title or alias changes display and search. Keep the linked notes intact.
            let restart = notesBusy
            if restart { cancelNotes() }
            let current = record?.sourceRevision
            record?.summaryRevision = current?.revision
            record?.notesSource = current
            var index: MeetingSearchIndex?
            if background, let previous = currentIndex, let record {
                let alias: Bool
                if case .alias = change { alias = true } else { alias = false }
                index = MeetingSearchIndex(displayEdit:record,previous:previous,alias:alias)
            }
            guard persistChanges(prepared:index) else { return }
            redraw()
            if restart { writeNotes(initial:false,debounce:true) }
            return
        }
        cancelNotes()
        record?.discardCurrentNotes()
        notesStatus = isPartial ? "Partial transcript. Check the gaps before using this record." : "Changes pending review"
        record?.notesState = notesStatus
        if background, let edited = record {
            // The edit is durable before returning to the UI. Recovery in
            // MeetingHistory.checked can rebuild notes from this file alone.
            // Remove the old actions and make the new words searchable now.
            guard persistChanges(prepared:MeetingSearchIndex(pendingEdit:edited)) else { return }
            if !unsaved, let saved = record, let version = saved.storageVersion {
                redraw(waitingForNotes:true)
                indexEdit(saved,version:version)
                return
            }
            // An ordinary save failure has no committed version to index.
            // Keep the complete edited copy available for the unlock retry.
            let brief = record?.prepareLocalBrief()
            redraw()
            writeNotes(initial:false,debounce:true,brief:brief)
            return
        }
        let brief = storage.localNotes ? record?.prepareLocalBrief() : nil
        guard persistChanges() else { return }
        redraw()
        if !isPartial { writeNotes(initial:false,debounce:true,brief:brief) }
    }

    private func indexEdit(_ saved: ReviewRecord, version: UUID) {
        let id = saved.id, token = generationID
        notesBusy = true
        notesStatus = "Updating notes after your edit…"
        editIndexing[id]?.cancel()
        // Retain the controller until this short, local pass can update other
        // browsers, even if its sheet has gone away. Never write from a worker.
        editIndexing[id] = Task { [self] in
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority:.userInitiated) { () -> (ReviewRecord, MeetingSearchIndex,LocalBrief.Prepared?)? in
                guard !Task.isCancelled else { return nil }
                var copy = saved
                let brief = copy.prepareLocalBrief()
                guard !Task.isCancelled else { return nil }
                return (copy,MeetingSearchIndex(copy),brief)
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            editIndexing[id] = nil
            guard let (prepared,index,brief) = result, !deleted.contains(id),
                  catalog[id]?.storageVersion == version else {
                if generationID == token, meetingID == id, phase == .done {
                    cancelNotes()
                    notesStatus = "This meeting changed. Reopen it to see the latest notes."
                }
                return
            }
            // The file hasn't changed. A concurrent open of this revision
            // remains valid, but searches must see the new tasks and excerpts.
            updateCatalog(id,record:prepared,prepared:index,sameFile:true)
            guard phase == .done, meetingID == id, !unsaved, record?.storageVersion == version,
                  record?.sourceRevision == saved.sourceRevision, record?.summary == nil else { return }
            // A failed deletion can leave this revision on screen with its
            // generator cancelled. Keep the verified local result in that case.
            guard generationID == token || !notesBusy else { return }
            record = prepared
            redraw()
            if generationID == token, deletingID == nil {
                writeNotes(initial:false,debounce:true,brief:brief)
            } else {
                notesStatus = prepared.notesState
            }
        }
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
        keepAwake(false)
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

    private func writeNotes(initial: Bool, debounce: Bool = false, brief:LocalBrief.Prepared? = nil) {
        guard deletingID == nil, phase == .done, !isPartial, let id = meetingID, let revision = record?.revision, !lines.isEmpty else { return }
        cancelNotes()
        let token = generationID
        let input = ReviewLine.turns(lines)
        let toIndex = backgroundReads ? record : nil
        let currentLines = lines
        watchNotes(id:id, revision:revision)
        notesBusy = true
        notesStatus = debounce ? "Updating notes after your edit…" : "Writing notes on this iPhone…"
        keepAwake(true)
        let run = generate
        generation = Task { [weak self] in
            if debounce {
                do { try await Task.sleep(for:.milliseconds(320)) } catch { return }
            }
            let start = Self.clock
            let worker = Task.detached(priority: .userInitiated) { () -> (MeetingSummary?, MeetingSearchIndex?) in
                let value: MeetingSummary
                if let run {
                    // A caller-supplied generator never inherits a validation
                    // receipt. Compare every card with this exact input.
                    guard let answer = try? await run(input), !Task.isCancelled,
                          let checked = LocalBrief.validated(answer, against:input) else { return (nil,nil) }
                    value = checked
                } else {
                    guard let checked = try? await LocalBrief.checkedExtraction(input,reusing:brief)
                    else { return (nil,nil) }
                    value = checked
                }
                guard !Task.isCancelled else { return (nil,nil) }
                // Building a generated overview used to rescore and index the
                // entire recording on the UI thread just as the user opened it.
                // Only prepare an index for this exact immutable revision.
                guard var copy = toIndex, let refs = value.citedRows, !refs.isEmpty,
                      Self.attach(value, citing: refs, lines: currentLines, to: &copy),
                      !Task.isCancelled else { return (value,nil) }
                return (value,MeetingSearchIndex(copy))
            }
            let (summary, index) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, self.generationID == token,
                  self.meetingID == id, self.record?.revision == revision,
                  self.phase == .done, !self.deleted.contains(id) else { return }
            self.finishNotes(summary,initial:initial,started:start,validatedLocally:true,prepared:index)
        }
    }
    /// Keep the prepared index and saved revision tied to the same turn IDs.
    /// Untrusted host output must still pass the transcript validator first.
    @discardableResult
    private nonisolated static func attach(_ value: MeetingSummary, citing ids: [Int],
                                           lines: [ReviewLine], to copy: inout ReviewRecord) -> Bool {
        guard ids.allSatisfy({ (1...lines.count).contains($0) }),
              value.items.allSatisfy({ $0.evidence.allSatisfy { (1...lines.count).contains($0) } })
        else { return false }
        var checked = value
        for i in checked.items.indices {
            if checked.items[i].evidence.contains(where: { lines[$0-1].uncertainWords || lines[$0-1].voiceUnclear }) {
                checked.items[i].review = true
            }
        }
        copy.notesSource = copy.sourceRevision
        copy.overviewSources = ids.map { lines[$0-1].id }
        copy.summary = checked
        copy.summarySources = checked.items.map { item in item.evidence.map { lines[$0-1].id } }
        copy.summaryRevision = copy.revision
        return true
    }

    private func finishNotes(_ summary: MeetingSummary?, initial: Bool, started: Double?,
                             validatedLocally: Bool = false, prepared: MeetingSearchIndex? = nil) {
        guard deletingID == nil, phase == .done, let id = meetingID, id == record?.id, !deleted.contains(id),
              !isPartial, let source = record?.sourceRevision else { return }
        watchdog?.cancel()
        watchdog = nil
        notesBusy = false
        generation = nil
        keepAwake(false)
        // Both host and local generators pass this exact gate. Valid row
        // numbers are necessary but do not prove owner, deadline or decision.
        let result = validatedLocally ? summary : summary.flatMap { LocalBrief.validated($0, against: ReviewLine.turns(lines)) }
        guard let checked = result,
              let overviewIDs = checked.citedRows, overviewIDs.allSatisfy({ $0 <= lines.count }),
              checked.items.allSatisfy({ entry in
                  !entry.evidence.isEmpty && Set(entry.evidence).count == entry.evidence.count &&
                  entry.evidence.allSatisfy { (1...lines.count).contains($0) } &&
                  (entry.owner == nil || entry.namedOwner == nil) &&
                  (entry.dateNeedsReview != true || entry.due == nil) &&
                  (entry.category != "open" || (entry.owner == nil && entry.namedOwner == nil))
              }) else {
            // A failed refresh cannot erase previously checked output for the
            // same transcript. Edits have already invalidated the old revision.
            let existingIndex = storage.localNotes && record?.validated != nil ? currentIndex : nil
            if storage.localNotes, record?.validated != nil || record?.prepareLocalNotes() == true {
                notesStatus = "Showing saved notes"
            } else {
                record?.discardCurrentNotes()
                notesStatus = "Notes unavailable. Tap refresh to retry on this device."
            }
            record?.notesState = notesStatus
            guard persistChanges(prepared:existingIndex) else { return }
            redraw()
            return
        }
        let end = Self.clock
        let hasOverview = !overviewIDs.isEmpty
        if storage.localNotes && !hasOverview {
            let existingIndex = record?.validated != nil ? currentIndex : nil
            if record?.validated == nil { record?.prepareLocalNotes() }
            if let current = record?.summary {
                notesStatus = current.plainOverview == nil ? "Key points and actions from the transcript" : "Showing saved notes"
                record?.notesState = notesStatus
                if initial && source.revision == 0 {
                    record?.originalNotes = current
                    record?.originalStatus = notesStatus
                }
                guard persistChanges(prepared: existingIndex) else { return }
                redraw()
                return
            }
        }
        guard var copy = record, Self.attach(checked, citing: overviewIDs, lines: lines, to: &copy) else { return }
        eligibleForVisibleClock = initial && source.revision == 0 && hasOverview
        record = copy
        let revision = copy.revision
        record?.notesEngine = hasOverview ? engineName : "Local excerpts only"
        var status = hasOverview ? "Notes ready" : "Summary unavailable. Refresh to retry"
        if initial, let stopped {
            status = String(format:"%@ in %.1f s after Stop",hasOverview ? "Notes" : "Review",end-stopped)
            if !hasOverview { status += " · Summary unavailable. Refresh to retry." }
        } else if let started, hasOverview { status = String(format:"Updated in %.1f s",end-started) }
        if isPartial { status = "Partial recording · "+status }
        if initial, revision == 0 {
            record?.originalNotes = copy.summary
            record?.originalStatus = status
        }
        record?.notesState = status
        guard persistChanges(prepared: prepared) else { return }
        notesStatus = status
        redraw()
    }

    // A suggestion is still a note. Preview exactly what confirming the
    // displayed wording would yield before offering a one-step confirmation.
    struct ActionReview: Identifiable, Sendable {
        let id = UUID()
        let hit: MeetingSearchHit
        let excerpts: [ReviewLine]
        let proposed: MeetingSearchHit?
        fileprivate let version: UUID
        fileprivate let inMeeting: Bool
        fileprivate let updated: ReviewRecord?
        fileprivate let prepared: MeetingSearchIndex?
    }

    private struct ReviewSource: Sendable {
        let hit: MeetingSearchHit
        let version: UUID
        let index: MeetingSearchIndex
        let openRecord: ReviewRecord?
    }
    private var pendingReview: (id:UUID, worker:Task<ActionReview?,Never>)?

    private func reviewIsCurrent(_ hit:MeetingSearchHit, version:UUID, inMeeting:Bool) -> Bool {
        let id = hit.meeting.id
        guard deletingID == nil, openingID == nil, !deleted.contains(id), writingElsewhere != id,
              catalog[id]?.storageVersion == version else { return false }
        if !inMeeting { return phase == .idle }
        return phase == .done && meetingID == id && !unsaved &&
            record?.sourceRevision == hit.source && record?.storageVersion == version
    }

    func reviewIsCurrent(_ review: ActionReview) -> Bool {
        reviewIsCurrent(review.hit,version:review.version,inMeeting:review.inMeeting)
    }

    private func reviewSource(_ hit: MeetingSearchHit) -> ReviewSource? {
        guard hit.kind == .notes, hit.entry?.isActionCandidate == true else { return nil }
        guard let index = catalog[hit.meeting.id], let version = index.storageVersion,
              reviewIsCurrent(hit,version:version,inMeeting:phase == .done), index.contains(hit) else {
            alertText = "This task has changed. Reopen the meeting to check it."
            return nil
        }
        return ReviewSource(hit:hit,version:version,index:index,openRecord:phase == .done ? record : nil)
    }

    /// Synchronous callers and the phone's cancellable preview use the same
    /// evidence and sibling checks. Previewing never writes the meeting.
    func reviewAction(_ hit: MeetingSearchHit) -> ActionReview? {
        guard let source = reviewSource(hit) else { return nil }
        let result = Self.makeReview(source,storage:storage)
        if result == nil { alertText = "This task has changed. Reopen the meeting to check it." }
        return result
    }

    func prepareActionReview(_ hit: MeetingSearchHit) async -> ActionReview? {
        guard !Task.isCancelled, let source = reviewSource(hit) else { return nil }
        pendingReview?.worker.cancel()
        let id = UUID()
        let worker = Task.detached(priority:.userInitiated) { [storage] in
            Self.makeReview(source,storage:storage)
        }
        pendingReview = (id,worker)
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard pendingReview?.id == id else { return nil }
        pendingReview = nil
        guard !Task.isCancelled,
              reviewIsCurrent(hit,version:source.version,inMeeting:source.openRecord != nil) else { return nil }
        guard let result else {
            alertText = "Couldn’t check this task. Reopen the meeting to verify the wording."
            return nil
        }
        return result
    }

    private nonisolated static func makeReview(_ source: ReviewSource, storage: MeetingHistory) -> ActionReview? {
        let hit = source.hit
        guard !Task.isCancelled, let note = hit.entry,
              var candidate = source.openRecord ?? (try? storage.load(hit.meeting.id)),
              !Task.isCancelled, !candidate.isPartial, candidate.gaps.isEmpty,
              candidate.sourceRevision == hit.source, candidate.storageVersion == source.version else { return nil }
        let snapshot = candidate.snapshot
        let lines = snapshot.view.lines
        guard let notes = snapshot.validated, notes.items.contains(note),
              !note.evidence.isEmpty, note.evidence.allSatisfy({ $0 > 0 && $0 <= lines.count }) else {
            return nil
        }
        let before = source.index.group?.actions ?? []
        let excerpts = note.evidence.sorted().map { lines[$0-1] }
        let changes = excerpts.filter(\.uncertainWords).map(\.id)
        let inspect = ActionReview(hit:hit,excerpts:excerpts,proposed:nil,version:source.version,
            inMeeting:source.openRecord != nil,updated:nil,prepared:nil)
        guard !changes.isEmpty, !excerpts.contains(where:\.voiceUnclear),
              candidate.revision < Int.max - 1 else { return inspect }
        candidate.changes.append(.verifyWording(changes))
        candidate.revision += 1
        candidate.discardCurrentNotes()
        guard !Task.isCancelled else { return nil }
        guard candidate.prepareLocalNotes() else { return inspect }
        guard !Task.isCancelled else { return nil }
        let prepared = MeetingSearchIndex(candidate)
        let after = prepared.group?.actions ?? []
        let matches = after.filter { Set($0.turnIDs) == Set(hit.turnIDs) }
        // Multiple commitments in the same turn must never be mixed up.
        let exact = matches.filter { $0.entry?.text == note.text }
        let uniqueBefore = notes.items.filter {
            $0.isActionCandidate && Set($0.evidence) == Set(note.evidence)
        }.count == 1
        guard let proposal = exact.count == 1 ? exact.first :
                (matches.count == 1 && uniqueBefore ? matches.first : nil) else { return inspect }
        // Confirmation verifies wording at the turn level. Two independent
        // promises may share that turn, or a corrected date may affect another
        // task. Only allow the shortcut when this is the sole task change.
        var unchanged = after.filter { $0.id != proposal.id }
        guard unchanged.count == before.count else { return inspect }
        for prior in before {
            guard let i = unchanged.firstIndex(where: {
                $0.entry == prior.entry && $0.turnIDs == prior.turnIDs &&
                $0.ownerName == prior.ownerName && $0.dueDate == prior.dueDate
            }) else { return inspect }
            unchanged.remove(at: i)
        }
        return ActionReview(hit:hit,excerpts:excerpts,proposed:proposal,version:source.version,
            inMeeting:source.openRecord != nil,updated:candidate,prepared:prepared)
    }

    @discardableResult
    func confirmAction(_ review: ActionReview) -> Bool {
        guard var updated = review.updated, let prepared = review.prepared,
              review.proposed != nil, reviewIsCurrent(review)
        else { return false }
        do {
            // save() also checks the file version held at preview time.
            try storage.save(&updated)
        } catch {
            refreshHistory()
            return false
        }
        if phase == .done {
            cancelNotes()
            record = updated
            unsaved = false
            notesStatus = updated.notesState
        }
        // Install the exact verified index before redraw looks up its excerpts.
        updateCatalog(updated.id,record:updated,prepared:prepared)
        if phase == .done { redraw() }
        return true
    }

    func open(_ id: UUID) { open(id,turnIDs:[]) }
    func open(_ hit: MeetingSearchHit) { open(hit.meeting.id,turnIDs:hit.turnIDs,result:hit) }
    func open(_ id: UUID, turnIDs: [String]) { open(id,turnIDs:turnIDs,result:nil) }

    private struct Opened: Sendable {
        let record: ReviewRecord
        let index: MeetingSearchIndex
        init(_ storage:MeetingHistory, _ id:UUID) throws {
            (record,index) = try storage.loadIndexed(id)
        }
    }

    private func cancelOpen() {
        guard openingID != nil else { return }
        openReader?.cancel()
        openReader = nil
        openID = UUID()
        openingID = nil
    }

    private func open(_ id: UUID, turnIDs: [String], result: MeetingSearchHit?) {
        guard deletingID == nil, phase == .idle, !deleted.contains(id) else { return }
        // Multiple taps can target different search results in one meeting.
        // Share the immutable read, but only the latest navigation may win.
        if openingID != id { cancelOpen() }
        let token = UUID()
        openID = token
        openingID = id
        let storage = storage
        guard backgroundReads else {
            applyOpen(Result { try Opened(storage,id) },id:id,turnIDs:turnIDs,result:result,token:token)
            return
        }
        let worker = openReader ?? Task.detached(priority:.userInitiated) { Result { try Opened(storage,id) } }
        openReader = worker
        Task { [weak self] in
            let read = await worker.value
            self?.applyOpen(read,id:id,turnIDs:turnIDs,result:result,token:token)
        }
    }

    private func applyOpen(_ read:Result<Opened,Error>, id:UUID, turnIDs:[String],
                           result:MeetingSearchHit?, token:UUID) {
        guard openID == token, openingID == id else { return }
        openReader = nil
        openingID = nil
        guard deletingID == nil, phase == .idle, !deleted.contains(id) else { return }
        do {
            let opened = try read.get()
            let stored = opened.record
            let wanted = Set(turnIDs)
            let positions = stored.original.indices.filter { wanted.contains(stored.original[$0].id) }
            // A new generator pass can withdraw a card without editing a turn.
            // Verify the result itself, not just the transcript revision.
            let current = opened.index
            willChangeCatalog(id)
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
        cancelOpen()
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
            #if os(iOS)
            BetaTaskState.clear(meetingID: id)
            VoiceMemory.shared.discardTemp(for: id)
            #endif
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
        cancelOpen()
        cancelPreparation()
        cancelNotes()
        record = nil
        meetingID = nil
        stopped = nil
        began = nil
        lastProgress = -1
        firstUIUpdate = nil
        observedStages = []
        lastSequence = -1
        captionsVisible = true
        hadHiddenCaptions = false
        seconds = 0
        meter = 0
        draft = ""
        readingThroughMS = 0
        earlyReading = []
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
        overviewPassages = []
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
