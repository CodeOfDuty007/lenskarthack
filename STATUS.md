# Team A status: offline meeting speech core

**State: NOT RELEASE-READY. Pushed for device integration and testing.**
This build has unit tests on macOS only. Nothing here has run on an iPhone yet. All ten release checks in the worksheet are **UNVERIFIED**.

Start here: `DeviceKit/README.md`. It covers setup, models, acceptance tests, the report to send back, and `DeviceKit/LOGIC-TO-QUESTION.md`.

## What is in this push

| Area | Module | State |
|---|---|---|
| Shared contract consumed by teammate B | `MeetingContract` | Done, unit-tested |
| Session lifecycle: one terminal outcome, no duplicate Start or Stop, stale and cross-meeting events dropped | `MeetingSession` | Done, unit-tested |
| Live captions, draft vs final disputes, word-error and caption-delay scoring | `SpeechText` | Unit-tested, open issues below |
| Speaker coverage, turns, stable IDs, per-speaker scoring | `SpeakerAttribution` | Unit-tested, open issues below |
| Pipeline (`LocalSpeechSession`), default stages, run-trace timing | `SpeechPipeline` | Unit-tested with fake engines |
| iPhone microphone, whisper.cpp Base/Turbo, sherpa-onnx pyannote/3D-Speaker | `SpeechEnginesIOS` | **COMPILE-UNVERIFIED.** Not built on this Mac (no Xcode) |
| Mac scoring tool for device runs | `meeting-score` | Unit-tested with fictional samples |

Run the tests with `scripts/test.sh` (Command Line Tools or Xcode).

## Known open issues in this build

Update: the second fix round has landed for captions (C2) and speaker attribution (C3), so the items marked FIXED below are in this push. Pipeline items (C1) are still being fixed. Report anything you hit on the device.

**Captions (C2, `SpeechText`)**
- FIXED: caption assembly now commits words only when two consecutive windows agree, and uses edit-distance alignment instead of time heuristics, so re-timed, clipped or punctuation-split copies no longer drop or duplicate words, including untimed negations. Still to check on device: how sequence agreement behaves with real Whisper windows (see LOGIC-TO-QUESTION).
- FIXED: a trailing currency symbol and leading decimals or signs are now flagged and scored.
- FIXED: D2-v3 makes "pachaas hazaar rupaye" equal to "₹50,000" (0 edits). A currency the speaker never said costs exactly 1 edit.

**Speaker attribution (C3, `SpeakerAttribution`)**
- FIXED: an identity now transfers between runs only with at least the voice-check minimum of continuous clean speech; otherwise the speaker is withheld (unresolved). Isolated replies and short slivers no longer move identities. Check on device: the real voice-check minimum (400 ms fallback).
- FIXED: turn text is joined with single spaces, with no space before punctuation.

**Pipeline and lifecycle (C1, `SpeechPipeline`, `MeetingSession`)**
- If the final decode drops a whole clause, such as a quiet standalone "nahi" reply, or the diarizer fails, the draft-vs-final warning is lost and the result can still say complete.
- An empty final decode after a non-empty live preview yields an empty "complete" result.
- Untimed recovered words can be ordered after later turns. Whitespace-only output can produce a "complete" transcript with a voice.
- `cleanup` can return while a recognition task still holds temporary audio.
- The microphone stops instead of recovering when an audio route change alters the input format.

**Integration with teammate B**
- Nothing in this build creates or edits B's areas, and the contract has no breaking changes.
- Injecting the session into B's real meeting root, plus target registration and configuration, can only be verified in Xcode. Please report it using `DeviceKit/REPORT-TEMPLATE.md`.

## Logic to question on the device

Every tuning value is listed with its file, current value, reasoning, and the observation that would confirm or refute it in `DeviceKit/LOGIC-TO-QUESTION.md`. The main ones: the 60% coverage / 20-point lead rule for assigning a word to a speaker, the clean-evidence floors for identity transfer, the 400 ms fallback voice-check minimum, the 8 s / 1 s caption window, and automatic vs known speaker count.

## Send back

Fill in `DeviceKit/REPORT-TEMPLATE.md` (schema: `DeviceKit/report.schema.json`) and attach the anonymous `RunTrace` JSON exports plus the `meeting-score` output. Do not include recordings, transcripts of real people, or voice embeddings.
