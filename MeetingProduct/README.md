# Offline meeting review

SwiftUI screens, local notes and private meeting history for the iPhone meeting app. The host owns speech recognition and speaker identification. This module takes a labelled transcript, shows its evidence and keeps a correction separate from the original.

## Start here

Add only the six Swift files from `src` to the iPhone target. Keep `tests` out of the app. The feature is checked with Swift language mode 5 and Xcode 27.3, targeting iOS 27. Its default generator uses Apple Foundation Models. If generation fails or the model is unavailable, the transcript remains readable, excerpt cards are flagged and the user can retry.

Run the checks from this directory on a Mac with Xcode selected.

```sh
./tests/check-b.sh
./tests/check-b.sh --model
```

The first command verifies iOS type checking, edit history, identity and stale-event handling, evidence validation and the optional model adapter. The second adds local Apple model checks with fictional inputs. It requires an available on-device model. The simulator-only `ReviewHost.swift` is a separate test entry point. Never add it to the phone target.

## Connect the speech session

Keep a `@StateObject` instance of `MeetingProduct` and display `MeetingScreen(model: product)`. Call the following on the main actor. These are presentation methods. Keep the app’s own event and speech types.

1. Use `connect(availability:start:stop:retry:clear:)` once. The start closure receives a new meeting UUID and the selected number of voices. Remaining closures receive that UUID. Send readiness errors with `setAvailability(_:)`. Clear must release temporary speech data. Avoid reference cycles.
2. After microphone activation call `recordingBegan(id)`. Deliver each full caption snapshot with `display(id, sequence: n, seconds: elapsed, level: rms, caption: text)`. Keep the sequence strictly increasing. Old snapshots are ignored.
3. The UI starts a monotonic clock on Stop. For automatic stops and interruptions, report `processing(id, message: stage)` at the stop boundary. Send one terminal result. If there is no usable transcript call `fail(id, reason: reason)`.
4. Map ordered turns to `ReviewLine` with original stable IDs, text and known start and end in seconds, or nil. Keep source voice IDs separate from meeting-local A/B/C display letters. Mark unresolved identity, unclear words, gaps and overlap. Include word references where available. Never invent word timing.
5. Call `present(id, rows: rows, duration: seconds, partial: partial, gaps: gaps, configuration: version, inputRevision: revision)`. The transcript appears first. Notes start only on the current completed revision. A partial recording remains marked for review. The original acceptance and its correction remain reachable under one task.
6. A line reassignment changes only its row. Renaming a speaker changes a meeting-local alias. Verify Undo, offline reopen, delete confirmation and a late generator reply. A deleted record cannot be recreated by a stale result.

## Local notes

`LocalBrief` treats all speech as untrusted data. It uses a local model for a short overview and evidence candidates, then checks claims against the ordered turns. Unsupported claims are withheld. A missing owner is allowed. A request alone does not establish acceptance. Long inputs use a smaller excerpt set for the overview while the task scan sees every usable turn. Validation is conservative and can miss correct paraphrases or commitments.

`GemmaNotes` is an optional adapter guarded by `canImport(LiteRTLM)`. A selected local model file and the matching runtime must be supplied separately by the host. Its parser is tested. Model loading, speed and quality with the actual linked SDK are unverified. No package, model weights, audio, user data, signing identity or network backend is included.

## First join check

With fictional inputs, ask for a quote. Have a second person accept Friday and later correct it to Monday. One task should have the accepting voice and both sources. Mark just the correction uncertain. The owner should require review. Undo and reopen. Check that an explicitly pending review did not become approval and that unassigned work has no date or owner. Test changed facts independently.

A passing product test is not a speech benchmark. Validate with fresh physical-device meetings before claiming recognition accuracy, caption latency or time to complete notes. UI update counters cover application processing. An observer should time the visible results and individual spoken phrases.
