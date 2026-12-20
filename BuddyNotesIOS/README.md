# Ledger for iPhone

The app is called **Ledger** from build 36 onward. Existing installations keep their meetings when updated in place with the same bundle ID and development team. The Xcode target and scheme retain the original name `VisionProbe` for existing installations.

## Build on a Mac

The device target requires iOS 27.0 or later. The build was checked with Xcode 27.3, the iPhoneOS 27.3 SDK and XcodeGen 2.46.0. Use a Mac with Xcode selected, XcodeGen, CMake or uv, curl, shasum, tar and unzip. First-time setup needs internet access and several gigabytes of free space for the native libraries, source, models and build products.

1. From the repository root, run `bash BuddyNotesIOS/setup-voice.sh`. This obtains the files listed in [voice-checksums.txt](voice-checksums.txt), verifies their SHA-256 digests, builds arm64 whisper.cpp and generates the local Xcode project. An existing file with the wrong digest stops setup.
2. Open `BuddyNotesIOS/VisionProbe.xcodeproj`. Set the development team and a unique bundle identifier in Signing & Capabilities. Keep both values consistent for in-place updates. Regenerate with `(cd BuddyNotesIOS && xcodegen generate)` after changes to [project.yml](project.yml). Signing overrides made in the generated project may need reapplying.
3. Choose the VisionProbe scheme, a paired physical iPhone and Release configuration. Install in place. Uninstalling the old app can remove locally stored meetings.
4. For command-line builds set `TEAM_ID` and `BUNDLE_ID` in your shell to the same signing values and run the following from the repository root.

```sh
xcodebuild -project BuddyNotesIOS/VisionProbe.xcodeproj \
  -scheme VisionProbe -configuration Release -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM="$TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" build
```

The generated project, signing settings and local `Inputs` are excluded from source control. The package includes five local models. Read the individual upstream licenses before distributing binaries. The native sources and release URLs are listed in [setup-voice.sh](setup-voice.sh).

## What happens on the phone

- Start recording explicitly. The input card follows the actual iOS audio route. A Bluetooth device name alone cannot establish which microphone is active. Minimize to return to the library and use the top card to reopen or stop.
- While the recording strip is visible, the app keeps the audio and pauses live captions. Return to the recording for live words. The final transcript includes the hidden interval. After Stop you can read the decoded words while speaker labels are being prepared. Keep Ledger open until the recording is saved. The app requests finite finishing time and writes the final live transcript before preparing notes. It can reconstruct missing local notes from that saved transcript after relaunch.
- **Settings → Record in background** is optional and defaults to off. When enabled before recording, the display may lock normally during capture. Ledger keeps capturing on lock or app switch, pauses hidden caption work and resumes previews on return. Interruptions and input loss can still stop a recording. The foreground app handles final notes and retries pending writes when protected storage becomes accessible.
- Use Import to choose playable audio or a movie in Files. Opening a file in Ledger also offers import. The reader checks the decoded sample count and accepts up to two hours. **Read so far** opens finished passages during long imports. Imported audio stays in the original file if you cancel. The two-hour input limit is separate from device reliability. For device validation see [Evaluation](Evaluation.md).
- Automatic language detection is the default. Use Hindi for mostly Hindi speech or Hinglish for Hindi mixed with English. Multiple speakers talking over each other, noise, names and spoken times need review. If the number of participants is known, a fixed count is available, but forcing a count can still merge different voices.
- **Speakers** shows example turns. Name a label, or choose **Same speaker as…** when two labels correspond to one person. This edit updates the meeting and its notes, while uncertain turns remain flagged. Undo restores the earlier labels. Voice memory is an independent choice on this phone. Only a clear recent sample can be explicitly remembered. You can remove a remembered voice in Settings.
- Correct words or an individual speaker from the transcript. Tapping a source opens the supporting turns, including earlier wording if the deadline changed. **Rename meeting** in the meeting menu overrides the automatic subject and can be undone.
- The action inbox keeps your filter and search when returning from a meeting. Date searches refresh at the next relevant midnight, based on the original meeting time zones.
- A short recording can open on its one original sentence, a suggested task or the transcript. **Words only** keeps fragmented speech readable without guessing speakers. Choose **Show all turns** to inspect times and change individual labels. A source link always opens the original lines.
- Choose **Find in transcript** in the meeting menu to search this recording by words or speaker. Tap a result to check a quote, then **Full transcript** for the surrounding conversation. This also works in a saved partial transcript.
- In a complete saved meeting, use **Tasks → +** and search for the words or speaker behind a follow-up. Tap the original line. Alternatively, press and hold a transcript line and choose **Make task**, or long-press a review suggestion. The editor shows the original speaker, the time when available and any wording warning. On a new task from the transcript, use **View or change line** to read the surrounding conversation and pick a different quote without losing your draft. Write a title, optionally choose a date and time, and tap **Save**. **Tasks → My tasks** shows personal follow-ups. Tap the pencil to edit or delete one. A personal task stays on this device, keeps a source link and leaves the quoted speaker’s words untouched.
- The language selected for a new recording or import appears under **Processing details**. Automatic records the mode selected at capture. It makes no claim about the detected language. Changing the setting applies to the next recording or import.
- Confirmed tasks appear on the meeting and in Actions. Review suggestions separately. Calendar and Reminders open an editor for the chosen action. Opening the editor checks that the task still matches the current record. If a new local time falls in a skipped or repeated hour, choose a different time. A checkmark records an earlier save. Edits in Ledger do not change the external copy, and changes in the other app do not update Buddy.
- Ask Ledger lives in Settings. It needs a supported cloud account and a network connection. The optional [MCP host](../BuddyConnector/README.md) is a separate integration. Keep it disabled for offline tests. A configured client may receive meeting text and task state. Voice profiles and raw audio are outside the connector payload.

## Speech and notes

Live captions use an eight-second rolling view of the recording. The app uses multilingual Whisper Base Q5_1 for ordinary live captions and Large v3 Turbo Q5_0 for selected Indic languages and final recognition. The preview interval adapts to low power and thermal state. The final pass reads the original in-memory sample timeline. Once a clean recognition pass finishes, **Read transcript** opens the words while speaker labels are prepared. Nothing in this temporary reading can create a task or enter the library. If saving fails, keep the app open and tap **Retry**. Audio is released after processing. A force quit before saving can still lose a live recording. Separate speaker models use pyannote segmentation and 3D-Speaker embeddings through sherpa-onnx. Speaker labels are local to a meeting.

For recordings longer than 30 minutes, the general recognizer makes balanced calls of at most 15 minutes, looking for quiet boundaries. Whisper carries context within a call. No previous transcript is injected into the next call. Hindi and Hinglish retain a separate, shorter silence-aware schedule. Speaker inference uses one timeline across the full recording. If a span fails, the app keeps usable words and marks the incomplete result for review. In Automatic mode an uncertain opening can trigger a check against two later samples. Explicit language choices remain in force. A repeating section is retried only when it can be located on the original sample clock. In Automatic and English, Ledger can also reread speech where the recognizer stretched a handful of words over several seconds. Recovered wording needs review. If a few words stretch over much of a minute and a second reading cannot confirm the join, the original words stay visible for review. The [extended check](Evaluation.md#short-recordings-and-longer-gaps-in-build-34) skips Low Power Mode and high heat. Ledger can still [flag stretched words](Evaluation.md#when-a-short-reread-fails-in-build-35) after the reread budget runs out. For long meetings with many labels, two voice models can check short samples to correct individual speaker assignments. This optional check skips Low Power Mode and high heat. See [speaker results](Speaker-evaluation.md).

If a repeated phrase leaves less than a second of usable audio, Ledger can check the words before and after it. **Rechecking speech** can also appear after a partial read with no reliable location for the missing speech. This extra pass uses the original recording in independent sections, checks the new words against the first reading and flags differences. If the two readings differ too much, the original partial transcript remains. A second reading can add several minutes. See [recovery tests and limits](Evaluation.md#guarding-recovery-and-editing-a-task-in-build-33).

The notes pipeline offers source-linked excerpts and reconciles explicit actions locally. When available, Apple Foundation Models selects topic phrases from the transcript. The evidence validator checks the result again before displaying it. Ambiguous wording, conflicting dates and partial recordings stay visible for review. Local notes, search and task changes work without signing into an assistant.

The summary keeps a compact list with completion, Calendar and Reminders controls. Use Tasks for full status changes. A clear, immediate correction from the same speaker can replace an earlier time. Conflicting deliveries of the same work need review. The source link retains the turns behind a change.

For faster reopening, the iPhone caches validation results and the positions of exact excerpts in checked records. The cache contains no saved prose, names or voice samples. Removing it causes a fresh scan of the original meeting files.

## Checks

The following commands run on macOS. They use fictional, temporary records and require no cloud account, microphone, pairing or phone.

```sh
swift test --jobs 2
bash MeetingProduct/tests/check-b.sh
bash MeetingProduct/tests/actions.sh
bash MeetingProduct/tests/check-handoff.sh
bash MeetingProduct/tests/voices.sh
```

Use `bash MeetingProduct/tests/check-b.sh --model` on a Mac with Foundation Models available for the additional local model worksheet. The portable checks exercise Swift logic. Use a signed iPhone build for audio routing, background execution, permissions, system editors and performance. Test an existing library in place and verify that its saved meetings still open after the update.
