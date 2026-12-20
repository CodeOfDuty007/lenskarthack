import MeetingContract

/// Called when an active capture has no visible live captions. An ongoing
/// inference holds its own reference until native cancellation returns.
protocol PreviewReleasing: Sendable {
    func releasePreview() async
}

/// One meeting, one pass through each stage. The library holds only factories.
/// Keep a rolling decoder between preview windows. An import skips it entirely.
/// Release the final decoder before loading speaker models. Never retain PCM.
public actor SessionInference: LiveRecognizer, FinalRecognizer, VoiceAnalyzingDiarizer, PreviewReleasing {
    public typealias LiveFactory = @Sendable () throws -> any LiveRecognizer
    public typealias FinalFactory = @Sendable () throws -> any FinalRecognizer
    public typealias SpeakerFactory = @Sendable () throws -> any SpeakerDiarizer
    /// Local, read-only text while speaker inference is running. This callback
    /// is intentionally separate from progress, diagnostics and persistence.
    public typealias Reading = @Sendable (MeetingID, [String]) -> Void
    /// Append the next verified part of an imported file, with its end on
    /// the source clock. The final Reading above replaces this preview.
    public typealias Section = @Sendable (Int, [String]) async -> Void
    private nonisolated let reading: Reading?
    private let progress: InferenceProgress?
    private let makePreview: LiveFactory?
    private let makeFinal: FinalFactory
    private let makeSpeaker: SpeakerFactory
    private var preview: (any LiveRecognizer)?
    private var sharedDecoder: (any FinalRecognizer)?
    private var activePreviews = 0
    private var previewReleasePending = false
    private var analyzer: (any VoiceAnalyzingDiarizer)?
    private var finalStarted = false
    private var previewLoadFailed = false

    /// Pass nil for preview when the final decoder also implements live
    /// recognition. This keeps only one copy of the multilingual model.
    public init(preview: LiveFactory?, final: @escaping FinalFactory, speaker: @escaping SpeakerFactory,
                progress: InferenceProgress? = nil, reading: Reading? = nil) {
        self.reading = reading
        self.progress = progress
        makePreview = preview
        makeFinal = final
        makeSpeaker = speaker
    }

    /// Break long passages at a pause or a complete sentence. Never imply
    /// that a paragraph break identifies a different voice.
    nonisolated func offerReading(_ id: MeetingID, words: [Word]) {
        guard let reading, !words.isEmpty, !Task.isCancelled else { return }
        let passages = Self.paragraphs(words:words)
        guard !Task.isCancelled, !passages.isEmpty else { return }
        reading(id, passages)
    }

    public nonisolated static func paragraphs(words: [Word]) -> [String] {
        var passages = [String]()
        var phrase = [String]()
        var previousEnd: Int?
        for word in words {
            if phrase.count >= 48 ||
                (phrase.count >= 12 && phrase.last?.last.map({ ".?!।॥。！？".contains($0) }) == true) ||
                (!phrase.isEmpty && Self.pause(after: previousEnd, before: word.startMS)) {
                passages.append(phrase.joined(separator: " "))
                phrase.removeAll(keepingCapacity: true)
            }
            phrase.append(word.text)
            previousEnd = word.endMS
        }
        if !phrase.isEmpty { passages.append(phrase.joined(separator: " ")) }
        return passages
    }

    private static func pause(after end: Int?, before start: Int?) -> Bool {
        guard let end, let start, end >= 0, start >= end else { return false }
        return start - end >= 1_200
    }

    public func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        guard !finalStarted else { throw CancellationError() }
        try Task.checkCancellation()
        // Avoid loading a model for an all-zero muted microphone. Do not
        // impose an amplitude gate on quiet voices.
        guard samples.contains(where: { $0 != 0 }) else { return [] }
        guard !previewLoadFailed else { throw SpeechFailure.recognitionFailed }
        if preview == nil {
            do {
                if let makePreview {
                    preview = try makePreview()
                } else {
                    let shared = try makeFinal()
                    guard let live = shared as? any LiveRecognizer else { throw SpeechFailure.recognitionFailed }
                    sharedDecoder = shared
                    preview = live
                }
            } catch {
                // Cancellation while the app is leaving the foreground
                // must not make the next visible preview look like a bad model.
                try Task.checkCancellation()
                // Don't reload a broken asset at every caption interval.
                previewLoadFailed = true
                throw error
            }
        }
        try Task.checkCancellation()
        guard let preview else { throw SpeechFailure.recognitionFailed }
        // A visible request can reclaim a decoder while an older, cancelled
        // call is returning. Only the last caller may release a hidden model.
        previewReleasePending = false
        activePreviews += 1
        defer {
            activePreviews -= 1
            if activePreviews == 0 && previewReleasePending { releasePreview() }
        }
        let result = try await preview.recognize(samples: samples, windowStartMS: windowStartMS)
        guard !finalStarted else { throw CancellationError() }
        return result
    }

    func releasePreview() {
        guard !finalStarted else { return }
        // An in-flight preview still owns its native model. Preserve the
        // shared handle so Stop can reuse it without loading a second copy.
        previewReleasePending = activePreviews > 0
        guard !previewReleasePending else { return }
        preview = nil
        sharedDecoder = nil
    }

    public func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        guard !finalStarted else { throw SpeechFailure.duplicateStart }
        finalStarted = true
        previewReleasePending = false
        preview = nil
        defer { sharedDecoder = nil }
        try Task.checkCancellation()
        guard samples.contains(where: { $0 != 0 }) else { return [] }
        progress?.report(.transcribing)
        let decoder = try sharedDecoder ?? makeFinal()
        try Task.checkCancellation()
        return try await decoder.recognize(samples: samples, startMS: startMS)
    }

    public func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        try Task.checkCancellation()
        progress?.report(.separating)
        let decoder = try makeSpeaker()
        try Task.checkCancellation()
        let segments = try await decoder.diarize(samples: samples, mode: mode)
        try Task.checkCancellation()
        analyzer = decoder as? any VoiceAnalyzingDiarizer
        return segments
    }

    public func analyzeVoices(meetingID: MeetingID, samples: [Float], turns: [Turn],
                              segments: [DiarizationSegment]) async {
        defer { analyzer = nil }
        guard !Task.isCancelled else { return }
        if analyzer != nil { progress?.report(.matching) }
        await analyzer?.analyzeVoices(meetingID: meetingID, samples: samples, turns: turns, segments: segments)
    }
}
