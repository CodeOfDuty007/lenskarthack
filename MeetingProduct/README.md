# Offline meeting review

SwiftUI screens, local notes and private meeting history for the iPhone meeting app. The host owns speech recognition and speaker identification. This module takes a labelled transcript, shows its evidence and keeps a correction separate from the original.

## Start here

Add only the six Swift files from `src` to the iPhone target. Keep `tests` out of the app. The feature is checked with Swift language mode 5 and Xcode 27.3, targeting iOS 27. Its default generator uses Apple Foundation Models. If generation fails or the model is unavailable, the transcript remains readable, excerpt cards are flagged and the user can retry.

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

## Connect the speech session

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
