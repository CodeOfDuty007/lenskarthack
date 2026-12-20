# Offline meeting review

SwiftUI screens, local notes and private meeting history for the iPhone meeting app. The host owns speech recognition and speaker identification. This module takes a labelled transcript, shows its evidence and keeps a correction separate from the original.

## Start here

Add the six Swift files from `src` to the iPhone target. For the merged app, also add `integration/HandoffAdapter.swift` and link the local `MeetingContract` product. Keep `tests` out of the app. The feature is checked with Swift language mode 5 and Xcode 27.3, targeting iOS 27. Its default generator uses Apple Foundation Models. If generation fails or the model is unavailable, the transcript remains readable, excerpt cards are flagged and the user can retry.

Run the checks from this directory on a Mac with Xcode selected.

```sh
./tests/check-b.sh
./tests/check-b.sh --model
```

The first command verifies iOS type checking, event handling, edit history, evidence validation, the optional model adapter and typed worksheet tests. Dialogue and expected results live separately in the test directory. The second command also runs the fictional mixed-language case through the local Apple model on the Mac. It requires an available on-device model. The simulator-only `ReviewHost.swift` is a separate test entry point. Never add it to the phone target.

## Review a meeting

The main screen opens in dark mode. Use the top-right control to switch between text cards and a list. Cards use reviewed facts instead of quoting the first few turns, which can contain an earlier deadline. Tap Record to request capture. Speech drafts start only when the host confirms capture. Scroll up during recording to inspect earlier words and tap Latest words to follow the draft again.

Use the bottom menu for the summary, tasks or transcript. Tap a result to see the original evidence. Numbered speakers represent distinct voices inside one meeting. Unidentified means attribution is unresolved. Use the review banner, check the words and change one line or rename a speaker throughout that meeting. Undo and reopen to confirm.

The search control finds meetings, tasks, notes, people and transcript lines on this device. The action list groups confirmed tasks by meeting. Groups with the nearest deadline come first. Tap a short task title to see the original wording. Only unambiguous local dates affect ordering. No external task or event is created. Search results are rebuilt from saved meetings and are removed when the meeting is deleted.

Up next surfaces two confirmed actions. Search a weekday, last Monday, yesterday, day and month, or a YYYY-MM-DD date. A weekday includes today if it matches. Each meeting uses its own recorded time zone. Results distinguish meeting dates, deadlines and literal mentions. The live display takes the actual microphone level and the sequence of caption snapshots. Speaker tags use the final turn data.

### Personal follow-ups on iPhone

Press and hold a saved line or an action suggestion and choose **Make task**. The editor starts with a blank title and no deadline. You can add a date and time, then edit or remove the task with the pencil under **My tasks**. Removing a task leaves its source in place. Existing Calendar and Reminders items keep their own copies.

The iPhone uses `localActionGroups` for the inbox. The separate `actionGroups` collection includes only extracted, verified meeting tasks. Personal tasks use a stable UUID and retain their source IDs across transcript edits, voice merges, undo, regeneration and app relaunch. The handoff adapter accepts the optional transcription setting as a display label for new records.

## Connect the shared speech session

The adapter uses the repository’s real `MeetingContract`. The app owns microphone access, the engines and one new session per recording. The adapter owns the transition from replacement captions to a saved transcript. Keep one adapter per product instance. Do not register the test entry point in the phone target.

1. Create `HandoffAdapter(product: product)` on the main actor. Install the one-UUID start callback, stop callback and cleanup callback via `product.connect`. Call `product.setAvailability(nil)` only after permission, local model loading and readiness checks succeed.
2. On Start, make a unique `SessionStart` using the supplied UUID’s `uuidString` as the raw meeting ID. Call `adapter.begin(id, configuration: request.configurationID)` and subscribe to the session stream before starting the session. Call `product.recordingBegan(id)` once capture is acknowledged. Handle rejected starts using `product.fail`.
3. Forward every event from that one consumer to `adapter.receive(event, id: id)` on the main actor. The stop callback asks the active session for `requestStop()`. Do not tear down at Stop. Let the single terminal event finish first. For a terminal event or abandoned session, clear the active ID, call `adapter.clear(id)`, then await `session.cleanup(request.meetingID)`. Never reuse a finished session.

The adapter preserves source turns, word references, speaker IDs, review reasons, revisions and timing bounds. An unresolved voice cannot become a named owner. Recognition or attribution failure with recovered speech yields a review-only transcript. A late caption, failed final pass or empty result cannot become a fresh set of notes.

Run these checks from this directory in the merged checkout. The second command exercises the Mac’s local Apple model with a fictional typed transcript.

```sh
./tests/check-handoff.sh
./tests/check-handoff.sh --model
```

The app needs an iPhone target and both native recognition and speaker libraries. Verify that the guarded Whisper and Sherpa implementations are present. The app must bundle all four local speech models including the segmentation model. A build and typed tests do not measure microphone quality.

## Missing words and review

With version 1.2 of the speech contract, a live caption can contain a word missing from the final pass. The product keeps those private readings separately. Open **Check wording** to compare them and navigate to the relevant turns. Edit the current words if needed. Confirm only the wording you checked. Undo restores the warning. A draft is never inserted as a final turn or attributed to a nearby speaker. Affected claims stay under review. If there is no reliable location, all claims stay under review.

Use a single consumer. If the app already owns the stream via a different bridge, integrate the adapter at that consumer or retain the existing path. Do not feed the same events through both. The structured comparison view requires the adapter or equivalent `SpeechReview` values in `present`. Pass actual interruptions as gaps. Converting a wording dispute into a recording gap would suppress otherwise supported notes.

Set `product.beforeDelete` to await the active speech cleanup task for the given UUID before deleting its history. In a measurement build, `onScreenUpdate` receives application stages. The summary and actions events require that the relevant original rows have each become at least half visible in the scroll area. Scroll through all results and verify them independently. Missing measurements stay unverified. No private text goes into these callbacks.

The handoff check now links the real `MeetingTestSupport` fixture in a temporary Mac executable. Keep this product, all fixture files and the Mac scorer out of the phone target.

## Product API for a different host

Keep a single long-lived `@StateObject` instance of `MeetingProduct` and display `MeetingScreen(model: product)`. Call the following on the main actor. These are presentation methods. Keep the app’s own event and speech types.

1. Use `connect(availability:start:stop:retry:clear:)` once. Choose the start closure that takes one meeting UUID. The speech host handles speaker count. The overload with an extra integer is reserved for a separate legacy prototype. The remaining closures receive the same UUID. Send readiness errors with `setAvailability(_:)`. Clear must release temporary speech data. Avoid reference cycles.
2. After microphone activation call `recordingBegan(id)`. Deliver each full caption snapshot with `display(id, sequence: n, seconds: elapsed, level: rms, caption: text)`. Keep the sequence strictly increasing. Old snapshots are ignored.
3. The UI starts a monotonic clock on Stop. For automatic stops and interruptions, report `processing(id, message: stage)` at the stop boundary. Send one terminal result. For cancellation use `cancelled(id)`. If there is no usable transcript call `fail(id, reason: reason)`.
4. Map ordered turns to `ReviewLine` with original stable IDs, text and known start and end in seconds, or nil. Pass the original opaque voice ID as `person` and nil for unresolved speakers. Keep known voice IDs, confirmed aliases and any named third-party assignee distinct. Supply the ordered word references when available. Mark unresolved identity, unclear words, gaps and overlap. Never invent word timing.
5. Call `present(id, rows: rows, duration: seconds, partial: partial, gaps: gaps, configuration: version, inputRevision: revision, knownSpeakerIDs: ids)`. Use a nonempty revision and stable, unique source IDs. Convert known millisecond offsets to seconds once. Leave `hostGenerating` false for local generation. A host that explicitly generates its own summary must supply the same meeting ID and revision to `takeInitialNotes(_:_:inputRevision:)`. The transcript appears first. Notes start only on the current completed revision. A partial recording remains marked for review. The original acceptance and its correction remain reachable under one task.
6. A line reassignment changes only its row. Renaming a speaker changes a meeting-local alias. Verify Undo, offline reopen, delete confirmation and a late generator reply. A deleted record cannot be recreated by a stale result.

## Local notes

`LocalBrief` treats all speech as untrusted data. It uses a local model for a short overview and evidence candidates, then checks claims against the ordered turns. Unsupported claims are withheld. A missing owner is allowed. A request alone does not establish acceptance. Long inputs use a smaller excerpt set for the overview while the task scan sees every usable turn. Validation is conservative and can miss correct paraphrases or commitments.

`GemmaNotes` is an optional adapter guarded by `canImport(LiteRTLM)`. A selected local model file and the matching runtime must be supplied separately by the host. Its parser is tested. An isolated arm64 iOS library build compiled and linked these files against LiteRTLM 0.20.2. The SDK is not part of this folder. Device model loading, speed and quality are unverified. No package, model weights, audio, user data, signing identity or network backend is included.

## First join check

With fictional inputs, ask for a quote. Have a second person accept Friday and later correct it to Monday. One task should have the accepting voice and both sources. Mark just the correction uncertain. The affected commitment should move to review. Neither date may remain settled. The other speaker’s commitment must stay unchanged. Undo and reopen. Check that an explicitly pending review did not become approval and that unassigned work has no date or owner. Test changed facts independently.

This folder is the product contribution. Its tests do not prove the shared speech interface or the live app. Validate with fresh physical-device meetings before claiming recognition accuracy, caption latency or time to complete notes. UI update counters cover application processing. An observer should time the visible results and individual spoken phrases.
