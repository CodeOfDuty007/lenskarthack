# Team A status: offline meeting speech core

**State: NOT RELEASE-READY. Pushed for device integration and testing.**
This build has unit tests on macOS only. Nothing here has run on an iPhone yet. All ten release checks in the worksheet are **UNVERIFIED**.

Start here: `DeviceKit/README.md`. To connect the speech session to B's screen, read `Integration/README.md`. It covers `MeetingSpeechBridge.swift`, an app-target file that drives B's `MeetingProduct`. It is compile-unverified. It covers setup, models, acceptance tests, the report to send back, and `DeviceKit/LOGIC-TO-QUESTION.md`.

## ActionSync (new feature): offline action checklist with sync to AWS, Notion and Reminders
Start with `ACTIONSYNC.md`, which is the full test guide for the phone machine. The core is unit-tested on macOS; the iOS connectors are **COMPILE-UNVERIFIED**; the AWS stack in `backend/` has not been deployed yet. Only item text, owner, due date, done state and meeting title/date leave the phone, and items still marked "Needs review" are never sent.

## What is in this push

| Area | Module | State |
|---|---|---|
| Shared contract consumed by teammate B | `MeetingContract` | Done, unit-tested |
| Session lifecycle: one terminal outcome, no duplicate Start or Stop, stale and cross-meeting events dropped | `MeetingSession` | Done, unit-tested |
| Live captions, draft vs final disputes, word-error and caption-delay scoring | `SpeechText` | Unit-tested, open issues below |
| Speaker coverage, turns, stable IDs, per-speaker scoring | `SpeakerAttribution` | Unit-tested, open issues below |
| Pipeline (`LocalSpeechSession`), default stages, run-trace timing | `SpeechPipeline` | Unit-tested with fake engines |
| iPhone microphone, whisper.cpp Base/Turbo, sherpa-onnx pyannote/3D-Speaker | `SpeechEnginesIOS` | **COMPILE-UNVERIFIED.** Not built on this Mac (no Xcode) |
| Bridge to teammate B's `MeetingProduct` (connect, display, present with `ReviewLine`, review items flagged) | `Integration/` (app target) | **COMPILE-UNVERIFIED**, type-checked with stand-ins only |
| Mac scoring tool for device runs | `meeting-score` | Unit-tested with fictional samples |

Run the tests with `scripts/test.sh` (Command Line Tools or Xcode).

## Known open issues in this build

Update: the second fix round has landed for captions (C2) and speaker attribution (C3), so the items marked FIXED below are in this push. Pipeline items (C1) are fixed too. Report anything you hit on the device.

**Captions (C2, `SpeechText`)**
- FIXED: caption assembly now commits words only when two consecutive windows agree, and uses edit-distance alignment instead of time heuristics, so re-timed, clipped or punctuation-split copies no longer drop or duplicate words, including untimed negations. Still to check on device: how sequence agreement behaves with real Whisper windows (see LOGIC-TO-QUESTION).
- FIXED: a trailing currency symbol and leading decimals or signs are now flagged and scored.
- FIXED: D2-v3 makes "pachaas hazaar rupaye" equal to "₹50,000" (0 edits). A currency the speaker never said costs exactly 1 edit.

**Speaker attribution (C3, `SpeakerAttribution`)**
- FIXED: an identity now transfers between runs only with at least the voice-check minimum of continuous clean speech; otherwise the speaker is withheld (unresolved). Isolated replies and short slivers no longer move identities. Check on device: the real voice-check minimum (400 ms fallback).
- FIXED: turn text is joined with single spaces, with no space before punctuation.

**Pipeline and lifecycle (C1, `SpeechPipeline`, `MeetingSession`): all FIXED in this push**
- Contract v1.2 (additive): `OriginalTranscript.reviewItems` carries draft-vs-final warnings that have no surviving word, such as a quiet "nahi" reply the final decode dropped. It defaults to empty, so B's existing code keeps working. B should display these items for review.
- Warnings survive diarizer failure. An empty final after a non-empty preview no longer reports "complete empty". Untimed words keep their slot. Whitespace-only output gives an explicit empty result with no voices.
- Outcomes are normalised on usable text. `cleanup` waits until temporary audio is released. Transcripts are validated before delivery. The microphone rebuilds its converter on a route change (compile-unverified). `MeetingTestSupport` is exposed as a test-only product.

**Integration with teammate B**
- Nothing in this build creates or edits B's areas, and the contract has no breaking changes.
- Injecting the session into B's real meeting root, plus target registration and configuration, can only be verified in Xcode. Please report it using `DeviceKit/REPORT-TEMPLATE.md`.

## Logic to question on the device

Every tuning value is listed with its file, current value, reasoning, and the observation that would confirm or refute it in `DeviceKit/LOGIC-TO-QUESTION.md`. The main ones: the 60% coverage / 20-point lead rule for assigning a word to a speaker, the clean-evidence floors for identity transfer, the 400 ms fallback voice-check minimum, the 8 s / 1 s caption window, and automatic vs known speaker count.

## Send back

Fill in `DeviceKit/REPORT-TEMPLATE.md` (schema: `DeviceKit/report.schema.json`) and attach the anonymous `RunTrace` JSON exports plus the `meeting-score` output. Do not include recordings, transcripts of real people, or voice embeddings.
