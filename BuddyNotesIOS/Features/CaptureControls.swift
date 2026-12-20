import SwiftUI
import UniformTypeIdentifiers
#if canImport(SpeechEnginesIOS)
import SpeechEnginesIOS
#endif

struct CaptureOpenOffer: View {
    @AppStorage(CaptureLanguageSection.key) private var choice: WhisperLanguage = .automatic
    let file: URL
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Import recording?").font(.subheadline.weight(.semibold))
                Text(file.lastPathComponent).font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                Text("Language · \(choice.title)").font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Import", action: confirm)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
                .accessibilityHint("Transcribe this recording on your iPhone.")
                .accessibilityIdentifier("capture.openImport")
            Button(action: cancel) {
                Image(systemName: "xmark").font(.subheadline.weight(.medium))
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss import")
        }
        .padding(.leading, 16).padding(.trailing, 4).padding(.vertical, 8)
        .background(Color(white: 0.11), in: .rect(cornerRadius: 23))
        .overlay(RoundedRectangle(cornerRadius: 23).stroke(.white.opacity(0.09), lineWidth: 0.7))
        .padding(.horizontal, 18).padding(.top, 5)
    }
}

@MainActor
struct CaptureImportButton: View {
    @EnvironmentObject private var host: JoinedHost
    @AppStorage(CaptureLanguageSection.key) private var choice: WhisperLanguage = .automatic
    @State private var selecting = false
    @State private var failedToSelect = false

    var body: some View {
        Button { selecting = true } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Import recording")
        .accessibilityValue("Language · \(choice.title)")
        .accessibilityHint("Choose an audio file or a video from Files to transcribe on this iPhone.")
        .accessibilityIdentifier("meetings.import")
        .disabled(host.importID != nil)
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.audio, .movie]) { result in
            switch result {
            case .success(let url):
                host.importRecording(url)
            case .failure(let error):
                let detail = error as NSError
                if !(error is CancellationError || (detail.domain == NSCocoaErrorDomain &&
                    detail.code == NSUserCancelledError)) { failedToSelect = true }
            }
        }
        .alert("Couldn’t open this recording", isPresented: $failedToSelect) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Download the file in Files and try again.")
        }
    }
}

struct CaptureLanguageSection: View {
    nonisolated static let key = "buddy.recording.transcriptionLanguage"
    @AppStorage(CaptureLanguageSection.key) private var choice: WhisperLanguage = .automatic

    private var description: String {
        switch choice {
        case .automatic: return "For short clips, choose a language. For Hindi mixed with English, choose Hinglish."
        case .hindi: return "For mostly Hindi speech. If speakers often switch to English, try Hinglish."
        case .hinglish: return "Favors Hindi in Devanagari and English in Latin script. Check names and dates when speakers switch languages."
        default: return "Transcribes in the selected language. Check the transcript before using suggested tasks."
        }
    }

    var body: some View {
        Section {
            Picker(selection: $choice) {
                ForEach(WhisperLanguage.allCases, id: \.rawValue) { language in
                    Text(language.title).tag(language)
                }
            } label: {
                Label("Language", systemImage: "character.bubble")
            }
            .accessibilityIdentifier("capture.language")
        } header: {
            Text("Transcription")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(description)
                Text("Works offline for new recordings and imports. Existing transcripts stay as recorded.")
            }
        }
    }
}

extension WhisperLanguage {
    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .english: "English"
        case .hindi: "Hindi · हिन्दी"
        case .hinglish: "Hinglish"
        case .kannada: "Kannada · ಕನ್ನಡ"
        case .tamil: "Tamil · தமிழ்"
        case .telugu: "Telugu · తెలుగు"
        case .malayalam: "Malayalam · മലയാളം"
        case .marathi: "Marathi · मराठी"
        case .bengali: "Bengali · বাংলা"
        case .gujarati: "Gujarati · ગુજરાતી"
        case .punjabi: "Punjabi · ਪੰਜਾਬੀ"
        case .urdu: "Urdu · اردو"
        case .arabic: "Arabic"
        case .french: "French"
        case .german: "German"
        case .japanese: "Japanese"
        case .mandarin: "Mandarin"
        case .portuguese: "Portuguese"
        case .spanish: "Spanish"
        }
    }
}

extension RecordingInput {
    var label: String {
        switch self {
        case .inactive: "Connecting microphone"
        case .interrupted: "Recording paused"
        case .phone: "iPhone microphone"
        case .glasses: "Lenskart B"
        case .accessory(let name): name
        }
    }

    var symbol: String {
        switch self {
        case .glasses: "eyeglasses"
        case .interrupted: "pause.fill"
        case .inactive: "mic.slash"
        case .phone: "iphone"
        case .accessory: "mic.fill"
        }
    }

    var detail: String {
        switch self {
        case .glasses: "Listening through your glasses"
        case .interrupted: "Waiting for microphone access"
        case .inactive: "Checking the audio input"
        case .phone: "Recording switched to this iPhone"
        case .accessory: "Listening through this microphone"
        }
    }
}

/// Rendered only in the recording phase, after a real route signal. A
/// disconnected or interrupted microphone must never retain the glasses badge.
struct CaptureInputCard: View {
    let input: RecordingInput
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: input.symbol)
                .font(.system(size: 21, weight: .medium))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.075), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(input.label).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(input.detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color(white: 0.11), in: .rect(cornerRadius: 23))
        .overlay(RoundedRectangle(cornerRadius: 23).stroke(.white.opacity(0.09), lineWidth: 0.7))
        .padding(.horizontal, 18).padding(.top, 5)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recording.input")
    }
}
