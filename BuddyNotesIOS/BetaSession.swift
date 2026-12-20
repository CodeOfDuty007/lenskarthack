import SwiftUI
import UIKit

/// Only the host's product has a microphone connection. Collapsing the UI
/// must never restart capture, mark a caption visible or give the library a
/// second capture session.
@MainActor
struct BetaSession: View {
    @ObservedObject var recorder: MeetingProduct
    @EnvironmentObject private var host: JoinedHost
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var compactID: UUID?
    @State private var finishingID: UUID?

    var body: some View {
        ZStack {
            Color(white: 0.037).ignoresSafeArea()
            if recorder.phase == .processing || (recorder.phase == .done && finishingID != nil && recorder.meetingID == finishingID) {
                FinishingLibrary(recorder: recorder) { finishingID = nil }
                    .transition(.opacity)
            } else if let id = compactID, recorder.meetingID == id, recorder.phase == .recording {
                RecordingLibrary(recorder: recorder, restore: { setCompact(nil) })
                    .transition(.opacity)
            } else {
                MeetingScreen(model: recorder, minimize: {
                    guard recorder.phase == .recording else { return }
                    setCompact(recorder.meetingID)
                }, inputPaused: host.visibleInput == .interrupted)
                .transition(still ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if recorder.phase == .recording, compactID == nil, let input = host.visibleInput {
                CaptureInputCard(input: input)
            }
        }
        .overlay {
            if recorder.phase == .recording && host.visibleInput != .interrupted {
                RecordingGlow(level: compactID == nil ? recorder.meter : 0)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: recorder.phase) { _, phase in
            if phase != .recording { compactID = nil }
            if phase == .processing {
                finishingID = recorder.meetingID
            } else if phase != .done {
                finishingID = nil
            }
        }
    }

    private func setCompact(_ id: UUID?) {
        guard recorder.phase == .recording, let meeting = recorder.meetingID,
              (id ?? compactID) == meeting else { return }
        host.setCompactRecording(id != nil, for: meeting)
        withAnimation(still ? nil : .snappy(duration: 0.32)) { compactID = id }
    }
}

@MainActor
private struct RecordingLibrary: View {
    @ObservedObject var recorder: MeetingProduct
    let restore: () -> Void
    // Use the existing catalog change feed. Opening a saved meeting while
    // recording must never replace the active meeting or its transcript.
    @StateObject private var saved: MeetingProduct

    init(recorder: MeetingProduct, restore: @escaping () -> Void) {
        self.recorder = recorder
        self.restore = restore
        _saved = StateObject(wrappedValue:recorder.libraryBrowser())
    }

    var body: some View {
        VStack(spacing: 0) {
            RecordingBar(model: recorder, restore: restore)
            MeetingScreen(model: saved, restore: restore)
        }
        .background(Color(white: 0.037).ignoresSafeArea())
    }
}

@MainActor
private struct RecordingBar: View {
    @ObservedObject var model: MeetingProduct
    @State private var clockAnchor = Date()
    @EnvironmentObject private var host: JoinedHost
    @Environment(\.dynamicTypeSize) private var size
    let restore: () -> Void
    private var title: String {
        if host.visibleInput == .glasses { return "Listening on Lenskart B" }
        return host.visibleInput?.label ?? "Recording"
    }
    private let signal = Color(red: 1, green: 0.37, blue: 0.35)

    var body: some View {
        HStack(spacing: 8) {
            // The visual clock and VoiceOver value use one tick even when
            // compact recording has stopped feeding caption or meter changes.
            TimelineView(.periodic(from: clockAnchor, by: 1)) { _ in
                let elapsed = MeetingPresentation.clock(model.recordingClock)
                Button(action: restore) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(signal.opacity(0.13)).frame(width: 38,height: 38)
                            Image(systemName: host.visibleInput?.symbol ?? "waveform").font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(signal)
                        }.accessibilityHidden(true)
                        VStack(alignment:.leading,spacing:2) {
                            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            Text(elapsed).monospacedDigit().font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if !size.isAccessibilitySize {
                            Image(systemName: "chevron.up").font(.footnote.bold()).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth:.infinity,minHeight:48)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Show live transcript").accessibilityValue(title + ", " + elapsed)
                .accessibilityIdentifier("recording.expand")
            }
            Divider().frame(height:28)
            Button {
                guard model.phase == .recording else { return }
                model.stop()
            } label: {
                ZStack {
                    Circle().stroke(signal.opacity(0.72),lineWidth:1.6).frame(width:34,height:34)
                    RoundedRectangle(cornerRadius: 3.5).fill(signal).frame(width:14,height:14)
                }.frame(width:46,height:48).contentShape(Rectangle())
            }
            .accessibilityLabel("Stop recording").accessibilityHint("Prepare the transcript and notes.")
            .accessibilityIdentifier("recording.stop")
        }
        .padding(.leading,14).padding(.trailing,8).padding(.vertical,7)
        .buttonStyle(.plain).foregroundStyle(Color(white:0.965))
        .background(Color(white:0.111),in:.rect(cornerRadius:25))
        .overlay(RoundedRectangle(cornerRadius:25).stroke(.white.opacity(0.09),lineWidth:0.7))
        .padding(.horizontal,16).padding(.top,6).padding(.bottom,5)
        .accessibilityElement(children:.contain)
    }
}

@MainActor
private struct FinishingLibrary: View {
    @ObservedObject var recorder: MeetingProduct
    @EnvironmentObject private var host: JoinedHost
    let open: () -> Void
    @StateObject private var saved: MeetingProduct

    init(recorder: MeetingProduct, open: @escaping () -> Void) {
        self.recorder = recorder
        self.open = open
        _saved = StateObject(wrappedValue:recorder.libraryBrowser())
    }

    private struct Reading: Identifiable {
        let id: UUID
        let passages: [String]
    }
    @State private var reading: Reading?
    @State private var openAfterReading: UUID?
    @State private var stoppingImport: UUID?
    private var canRead: Bool { recorder.phase == .processing && !recorder.earlyReading.isEmpty }
    private var ready: Bool { recorder.phase == .done && (recorder.hasPendingSave || !recorder.notesBusy || recorder.notesPanel != nil) }
    private var importing: Bool {
        recorder.phase == .processing && host.importID != nil && host.importID == recorder.meetingID
    }
    private var headline: String {
        if recorder.phase == .processing {
            return recorder.subtitle.isEmpty ? "Preparing transcript…" : recorder.subtitle
        }
        if recorder.hasPendingSave { return "Meeting not saved" }
        if recorder.notesBusy && !ready { return "Preparing notes" }
        return recorder.isPartial ? "Review recording" : "Meeting ready"
    }
    private var detail: String {
        if recorder.hasPendingSave { return "Open to review. Keep Buddy open until saved." }
        if recorder.savingLiveTranscript {
            return "Keep Buddy open until it’s saved."
        }
        if canRead { return headline }
        if ready { return "View summary and transcript" }
        return saved.history.isEmpty ? "Your notes will appear here." : "You can browse your other meetings."
    }
    private var status: some View {
        HStack(spacing: 12) {
            Group {
                if ready { Image(systemName: "doc.text").font(.title3) }
                else { ProgressView().controlSize(.regular) }
            }
            .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(canRead ? (recorder.readingThroughMS > 0 ? "Read so far" : "Read transcript") : headline)
                    .font(.subheadline.weight(.semibold))
                if recorder.savingLiveTranscript && canRead {
                    ViewThatFits(in: .horizontal) {
                        Text(headline + " · Keep Buddy open").fixedSize()
                        Text(headline + " · Keep open").fixedSize()
                        Text(headline + "\n" + detail).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityLabel(headline + ". Keep Buddy open until the transcript is saved.")
                } else {
                    Text(detail)
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if ready || canRead {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
            }
        }
        .padding(.vertical, 10).contentShape(Rectangle())
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Group {
                    if ready { Button(action: open) { status } }
                    else if canRead {
                        Button {
                            guard canRead, let id = recorder.meetingID else { return }
                            reading = Reading(id: id, passages: recorder.earlyReading)
                        } label: { status }
                        .accessibilityHint(recorder.readingThroughMS > 0
                            ? "Open the transcript. New paragraphs appear as the file is processed."
                            : "Read the words while speaker labels are being prepared.")
                    } else { status.accessibilityElement(children:.combine) }
                }
                .accessibilityIdentifier("meeting.processing")
                if recorder.hasPendingSave {
                    Button("Retry") { recorder.retryPendingSave() }
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 52, minHeight: 44)
                        .accessibilityLabel("Retry saving this meeting")
                } else if importing {
                    Divider().frame(height: 24).padding(.horizontal, 3)
                        .accessibilityHidden(true)
                    Button {
                        guard importing else { return }
                        if canRead { stoppingImport = recorder.meetingID }
                        else { host.cancelImport() }
                    } label: {
                        Text("Cancel")
                            .font(.subheadline.weight(.medium))
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 48, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Cancel import")
                    .accessibilityHint("Your original file will stay in Files.")
                    .accessibilityIdentifier("capture.cancelImport")
                    .confirmationDialog("Cancel this import?", isPresented: Binding(
                        get: { stoppingImport != nil && stoppingImport == recorder.meetingID && importing },
                        set: { if !$0 { stoppingImport = nil } }
                    ), titleVisibility: .visible) {
                        // Capture the selection when the dialog is presented. The
                        // file may have finished or changed before the second tap.
                        let selection = stoppingImport
                        Button("Cancel import", role: .destructive) {
                            guard let selection, selection == recorder.meetingID, importing else { return }
                            host.cancelImport()
                        }
                        Button("Keep importing", role: .cancel) { }
                    } message: {
                        Text("The unfinished transcript will be lost. Your original recording stays in Files.")
                    }
                } else if ready {
                    Button { recorder.ready() } label: {
                        Image(systemName: "xmark").font(.subheadline.weight(.medium))
                            .frame(width:44,height:44).contentShape(Rectangle())
                    }.accessibilityLabel("Dismiss completed meeting")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(white:0.95))
            .padding(.leading,12).padding(.trailing,ready ? 2 : 14)
            .background(Color(white:0.108), in:.rect(cornerRadius:23))
            .overlay(RoundedRectangle(cornerRadius:23).stroke(.white.opacity(0.09),lineWidth:0.7))
            .padding(.horizontal,16).padding(.top,5)
            MeetingScreen(model:saved, restore:open, finishing: true, finished: ready)
        }
        .onAppear { saved.hideActiveRecording(recorder.meetingID) }
        .sheet(item: $reading, onDismiss: {
            defer { openAfterReading = nil }
            if ready, let id = openAfterReading, id == recorder.meetingID { open() }
        }) { selection in
            EarlyReadingView(recorder: recorder, passages: selection.passages) {
                openAfterReading = selection.id
                reading = nil
            }
        }
        .background(Color(white:0.037).ignoresSafeArea())
    }
}


/// Retain the selected text while the reader scrolls, even if the completed
/// meeting arrives. Opening the result is always a deliberate navigation.
@MainActor
struct EarlyReadingView: View {
    @ObservedObject var recorder: MeetingProduct
    @State var passages: [String]
    let open: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var ready: Bool { recorder.phase == .done && (recorder.hasPendingSave || !recorder.notesBusy || recorder.notesPanel != nil) }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(passages.indices, id: \.self) { index in
                        Text(verbatim: passages[index])
                            .font(.body)
                            .lineSpacing(5)
                            .foregroundStyle(Color(white: 0.91))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
            }
            .background(Color(white: 0.06))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Group {
                    if ready {
                        Button(action: open) {
                            Label(recorder.hasPendingSave ? "Open unsaved meeting" :
                                  (recorder.isPartial ? "Review recording" : "Open meeting"), systemImage: "doc.text")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.black)
                        .background(.white, in: Capsule())
                        .accessibilityIdentifier("meeting.reader.open")
                    } else {
                        HStack(spacing: 12) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text(recorder.readingThroughMS > 0
                                ? "Transcribed through \(MeetingPresentation.clock(Double(recorder.readingThroughMS) / 1_000)). More text will appear here."
                                : (recorder.savingLiveTranscript ? "Checking speakers. Keep Buddy open until it’s saved." :
                                   "You can read along while Buddy checks the speakers and notes."))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .onReceive(recorder.$earlyReading) { next in
                // Retain the last scroll position through the handoff to notes.
                if !next.isEmpty { passages = next }
            }
            .onChange(of: recorder.isPartial) { _, partial in
                if partial { dismiss() }
            }
            .navigationTitle("Transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(.primary)
        .preferredColorScheme(.dark)
    }
}
