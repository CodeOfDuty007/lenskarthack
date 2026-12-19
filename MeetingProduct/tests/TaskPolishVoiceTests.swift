import Foundation

// Native Mac fixture. Uses synthetic numeric vectors, no audio or existing profiles.
// nice -n 16 xcrun --sdk macosx swiftc -j 1 -whole-module-optimization -swift-version 5 \
//   -parse-as-library BuddyNotesIOS/Features/{VoicePeople,VoiceMemory}.swift \
//   MeetingProduct/tests/TaskPolishVoiceTests.swift -o "$TMPDIR/TaskPolishVoice"
// nice -n 16 "$TMPDIR/TaskPolishVoice"
@main @MainActor enum TaskPolishVoiceTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "voice-ux-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = VoiceMemory(directory: directory)
        let meeting = UUID(), speaker = "voice-a"
        let turns: Set<String> = ["one", "two"]
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        let sample = VoiceSample(vectors: [vector, vector], turnIDs: turns)!
        var draft = VoiceNameDraft(text: "  मीरा \n")

        precondition(draft.name == "मीरा" && draft.canSave && !draft.includesVoice(.eligible))
        precondition(!VoiceNameDraft(text: "   ").canSave)
        precondition(!VoiceNameDraft(text: "Two\nlines").canSave)
        precondition(VoiceNameDraft(text: String(repeating: "a", count: 48)).canSave)
        precondition(!VoiceNameDraft(text: String(repeating: "a", count: 49)).canSave)
        print("PASS · local names, whitespace, controls and the 48-character limit")

        memory.begin(meeting)
        memory.receive([speaker: sample], for: meeting)
        precondition(memory.canRemember(speaker, meeting: meeting, verifiedTurns: turns))
        precondition(!memory.canRemember(speaker, meeting: meeting, verifiedTurns: ["one"]))
        draft.remember = true
        precondition(draft.includesVoice(.eligible))
        // A lock, timeout or another recording invalidates the temporary sample.
        memory.discardTemp(for: meeting)
        precondition(!memory.canRemember(speaker, meeting: meeting, verifiedTurns: turns))
        for state: VoiceNameDraft.Availability in [.noSample, .existing, .unavailable] {
            draft.remember = true
            precondition(!draft.includesVoice(state))
            draft.update(state)
            precondition(!draft.remember && draft.canSave && draft.name == "मीरा")
            draft.update(.eligible)
            precondition(!draft.includesVoice(.eligible))
        }
        precondition(!FileManager.default.fileExists(atPath: directory.path))
        print("PASS · expired samples clear consent and preserve meeting-only naming")

        let newMeeting = UUID()
        memory.begin(newMeeting)
        memory.receive([speaker: sample], for: newMeeting)
        precondition(!memory.canRemember(speaker, meeting: meeting, verifiedTurns: turns))
        draft.remember = true
        if draft.includesVoice(.eligible) {
            try memory.remember(speaker, meeting: newMeeting, verifiedTurns: turns, name: draft.name)
        }
        precondition(!memory.canRemember(speaker, meeting: newMeeting, verifiedTurns: turns))
        let refreshed = VoiceMemory(directory: directory)
        refreshed.refresh()
        precondition(!refreshed.unavailable && refreshed.people.map(\.name) == [draft.name])
        print("PASS · meeting isolation, explicit enrollment and profile refresh")

        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        precondition(files.count == 1)
        let damaged = Data("invalid synthetic profile".utf8)
        try damaged.write(to: files[0])
        refreshed.refresh()
        draft.update(.unavailable)
        let untouched = try Data(contentsOf: files[0])
        precondition(refreshed.unavailable && refreshed.people.isEmpty && untouched == damaged)
        precondition(!draft.remember && draft.canSave)
        print("PASS · unreadable profiles stay intact while meeting-only naming remains available")
    }
}
