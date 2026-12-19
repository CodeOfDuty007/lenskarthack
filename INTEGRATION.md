# Integrating MeetingSpeechCore on the Xcode Mac

Start with [DeviceKit](DeviceKit/README.md) for the phone run, instrumentation, offline scoring and return report. [Setup](DeviceKit/SETUP.md) extends the native registration steps below.

**Provisional.** This checkout contains a local Swift package. The existing app project, scheme, B's root signature, native binaries and models are external inputs. Capture is COMPILE-UNVERIFIED. The guarded Whisper and Sherpa adapters require matching native modules and remain COMPILE-UNVERIFIED. Record the actual names and revisions in the integration receipt before the rehearsal. All ten worksheet checks are UNVERIFIED here.

## 1. Match revisions and add the package

1. In a disposable integration checkout, record the exact merged A revision and B's accepted base and product revision with `git rev-parse HEAD` in each checkout. Compare the common base hashes. Include C2 and C3's implementations. Keep the current entry point until the wiring step. Only A edits project settings and package registration.
2. Select full Xcode in Xcode Settings → Locations → Command Line Tools. From the package root run `scripts/test.sh --disable-sandbox`. Open the existing app workspace (or project if there is no workspace). Use Product → Scheme → Manage Schemes to identify the existing iPhone scheme, app and test targets. Confirm iOS 17 or later and keep existing signing.
3. File → Add Package Dependencies → Add Local. Choose the directory containing this Package.swift. Add MeetingContract, SpeechPipeline and SpeechEnginesIOS to the app under General → Frameworks, Libraries, and Embedded Content. Add SpeechText or SpeakerAttribution if the app composition file directly imports those modules. Link MeetingContract to any separate B feature/test target importing it. Leave package source files out of the app's Compile Sources. Keep MeetingTestSupport and scripted inputs test-only.
4. Confirm the existing B feature and test files have membership in their intended targets. Run the app test scheme against B's test-only provider and the same MeetingContract. Check snapshot replacement, withholding on disputed speakers, duplicate Stop and stale IDs. Record any signature mismatch before connecting production.

### B-root tests without a microphone

Add the **MeetingTestSupport** library product to B's unit or integration **test target only** alongside MeetingContract. Import both there. Create a fictional SessionStart, use the same ID and configuration for the scripted events and pass `ScriptedSpeechSession(snapshots: replacements, afterStop: [.terminal(meetingID: id, outcome: outcome)])` through B's speech dependency. The provider emits increasing snapshots during start, then scripted progress and the first matching terminal on Stop. Test each outcome and stale IDs. Verify the shipping app's target dependencies, link phase and Release link map exclude MeetingTestSupport and all fixtures. No live pipeline is required by this product.

## 2. Provide native modules offline

Use the existing pinned whisper.cpp and sherpa-onnx builds. Record their versions, checksums, local headers and dependent libraries. Confirm iOS device arm64 slices. A simulator build also needs matching simulator slices. Inspect each framework's Modules/module.modulemap for the exact Swift import name and umbrella header. Match the C2/C3 imports and any compile guards. A bridging header in the app alone cannot expose C declarations to a SwiftPM target.

* If the existing app already imports both modules, keep those libraries linked once. In A's app composition area, bind the app's existing native implementations to the public SpeechPipeline protocols. If C2/C3 supply guarded adapters there, compile each implementation once. Leave the package dependency-free. Check that no `canImport` guard silently excluded the chosen concrete type.
* For adapters compiled **inside SpeechEnginesIOS**, expose the local binaries to that target as well. In the Xcode integration copy only, have C1 register the existing local XCFrameworks. Put them under `Vendor/` relative to Package.swift, outside version control. Use the real artifact paths and module names in place of the examples below. Insert the binary targets in `targets` and replace the single SpeechEnginesIOS target declaration. Do not register the same binary a second time in the app.

```swift
.binaryTarget(name: "whisper", path: "Vendor/whisper.xcframework"),
.binaryTarget(name: "SherpaOnnx", path: "Vendor/SherpaOnnx.xcframework"),
.target(name: "SpeechEnginesIOS", dependencies: [
    "MeetingContract", "SpeechPipeline", "SpeechText", "SpeakerAttribution",
    .target(name: "whisper", condition: .when(platforms: [.iOS])),
    .target(name: "SherpaOnnx", condition: .when(platforms: [.iOS]))
]),
```

Register any separately shipped ONNX Runtime and ggml binaries the same way. Carry over the working app's system framework and C++ linker requirements from its build settings. Verify Link Binary With Libraries, embed and sign dynamic frameworks only, and check the Release build log for both native imports and successful linkage. If only raw archives exist, use the existing app binding path or obtain matching local modular XCFrameworks from their builder. Never resolve a remote package or fetch a model during use.

## 3. Prepare the phone

1. In the app target's Info tab set Privacy – Microphone Usage Description (`NSMicrophoneUsageDescription`) to “Record meeting audio for on-device transcription and speaker separation.” Request access during setup with `AVAudioApplication.requestRecordPermission`. On denial direct the user to Settings → Privacy & Security → Microphone. Disconnect external audio routes, confirm the built-in input and check the actual input rate and channels. The adapter converts to mono Float32 at 16,000 Hz.
2. Reuse verified local model paths if installed. For a bundled setup, prepare an external folder named `SpeechModels` with these exact local aliases. Add it as a folder reference preserving the directory, select the app target and verify one entry in Copy Bundle Resources. Inspect the built app for the four files under `SpeechModels/`. Keep weights out of source control and avoid duplicate copies.

| File | SpeechAsset | Starting assumption to verify |
|---|---|---|
| live.bin | liveRecognition | multilingual Whisper Base Q5_1 |
| final.bin | finalRecognition | multilingual Whisper Large v3 Turbo Q5_0 |
| segmentation.onnx | segmentation | pyannote 3.0 segmentation |
| embedding.onnx | embedding | 3D-Speaker |

3. Resolve the URLs from the app bundle. Pass the same files to the actual loaders. LocalModelAssets checks file presence, readability and size. Verify checksums and open each model with its runtime before enabling Record. Surface missing or invalid asset by role, permit local repair and retry. Confirm automatic language, translation disabled, original script preserved and automatic speaker count. Keep B's existing local Gemma assets, generation and storage setup intact. Disable remote fallback, telemetry and model lookup.

## 4. Wire the existing entry point

Use the package factory below in A's existing app composition code. Construct C2's live and final recognizers and C3's diarizer from the verified asset URLs. Both recognizers return absolute capture offsets. Apply the window origin once.

Each LocalSpeechSession.make call pairs a fresh DefaultCaptionStage with DefaultTranscriptStage. Stop freezes LiveCaptionBuilder before draining. FinalTextBuilder compares the final decode to the complete accepted draft, including its stable prefix. TranscriptAttributor receives the final words, activity intervals and disputed word IDs. Review word disagreements independently of speaker uncertainty. An uncovered word gets its own unresolved turn. A failure with gap evidence but no surviving words remains failed. The capture timing ends at measured Stop even when accepted audio extends beyond that boundary.

```swift
import Foundation
import MeetingContract
import SpeechPipeline
import SpeechEnginesIOS

func speechAssets() -> LocalModelAssets {
    let root = Bundle.main.bundleURL.appendingPathComponent("SpeechModels")
    return LocalModelAssets(files: [
        .liveRecognition: root.appendingPathComponent("live.bin"),
        .finalRecognition: root.appendingPathComponent("final.bin"),
        .segmentation: root.appendingPathComponent("segmentation.onnx"),
        .embedding: root.appendingPathComponent("embedding.onnx")
    ])
}

func makeSpeech(assets: any ModelAssetCatalog, live: any LiveRecognizer,
                final: any FinalRecognizer, diarizer: any SpeakerDiarizer) -> any SpeechSession {
    LocalSpeechSession.make(capture: MicrophoneCaptureSource(), assets: assets,
                            live: live, final: final, diarizer: diarizer,
                            mode: .automatic, windowMS: 8_000, stepMS: 1_000)
}
```

1. In the existing App / WindowGroup composition, replace the old speech dependency with the factory result at B's confirmed initializer parameter, e.g. `MeetingRoot(speechSession: session)` **only if B confirms that signature**. Keep B's other dependencies unchanged. Retain the instance for a meeting in the app's flow owner, outside SwiftUI body recomputation. Allocate a fresh session and fresh meeting-scoped engines on the next Record. Keep a single app entry point and a single mic owner.
2. Check `await session.readiness()` and B's notes readiness. Subscribe once to `session.events`. B creates SessionStart with a unique MeetingID, local date, time zone and frozen configuration ID. Call `try await session.start(request)` once. Handle rejected starts directly. Replace the entire current caption on increasing sequence for the active ID.
3. On tap B records system uptime in milliseconds, freezes previews and calls `await session.requestStop()`. Await the sole terminal event in the consumer. StageTiming offsets are relative to session start. The start of captureEnd marks the engine's Stop boundary. Delivery measures assembly for handoff. Measure actual visible times separately from the tap on the same monotonic clock. Never sum overlapping intervals.
4. Gate notes on a usable complete revision. Handle empty, partial, failed and cancelled explicitly. Keep gaps, unresolved turns and private review evidence visible. No audio or embeddings go to B.

### Event order, retry and deletion

- Subscribe once before start. A thrown start has no terminal for that attempt. Correct readiness and retry with the same idle session and subscription, or discard both and create a fresh pair. A duplicate start leaves the first meeting active.
- Accept zero or more replacement snapshots and progress events. A failed live job emits `liveRecognitionFailed` once per failure streak and refreshes elapsed time and mic level with the prior caption intact. Freeze at Stop. A lost input can initiate drain before a tap. Progress is optional. The first event may already be terminal.
- Handle the sole terminal for the active ID immediately, even before Stop returns. The stream then ends. A new attempt after any terminal needs a new session, stages, stream, trace and ID.
- Invalidate the active ID, cancel dependent work and await `session.cleanup(id)` before confirming deletion or disposal. Repeat calls join the same outstanding readers. Cancellation can close the stream after mic release while recognition is still returning. A decoder ignoring cancellation will delay cleanup. Native code must release audio before returning and leave no detached reader.

### v1.2 review evidence

Original revision remains 1. Older payloads decode with an empty reviewItems array. Anchored disputes flag wordReviewReasons on the affected turns. An omitted clause can leave a complete decode with speakerless TranscriptReviewItem entries, one per affected category. IDs are stable within the revision. Recheck ranges use capture milliseconds. Adjacent turns provide navigation only. Keep readings private, show them separately and withhold disputed facts pending review. Never add a draft reading to final words, ordinary notes or logs.

Only surviving final words support a partial. Its nonempty gap list matches the payload, with unknown bounds when necessary. Lost input without usable words fails with capture evidence. A silent or punctuation-only success without speech evidence is empty. Speech in the preview with no usable final decode fails recognition, carrying an unknown-bounds gap and unconfirmedSpeech evidence. A recovered final prefix remains unclear. Failed labelling retains final words unresolved.

## 5. Build and qualify

1. Product → Clean Build Folder. Select the existing scheme and physical iPhone. Build and run the app tests and the development case D, first typed then spoken. Check the final partial buffer, quiet correction, two consecutive meetings, interruption, route loss, revoked permission, missing models and unavailable notes. Verify converter flush and microphone release with real hardware. Keep all fixtures out of Release.
2. Freeze the reviewed wiring and feature revisions, signing configuration, package locks, model hashes, decoding and speaker settings, device and room setup. Edit Scheme → Run → Build Configuration → Release. Build and install on the phone. Copy Meeting-Release-Worksheet.md separately for this build, leaving the original blank. In a separate fictional development run inspect networking, logs, local storage and backups. Export only anonymous counts, timings and failure categories.
3. Follow worksheet sections 1–7. Unplug, enable Airplane Mode, turn off Wi-Fi and Bluetooth in Settings and cold-launch before **each** five-minute meeting. Use Run 1 controlled and Run 2 unseen with fresh material, independent reference, quiet speaker and privately chosen changed facts. Use automatic count. Capture first outputs before edits. Time ten phrases per run including the last minute, score at least 100 sample words and 20 reference turns per run with one fixed voice mapping. Record per-person recall, critical misses and the last visible validated result from Stop.
4. Replay the same separate consented fictional recording twice via a test-only AudioCaptureSource with identical indexed samples. Check label mapping and facts. Exercise one-turn edit, meeting-only rename, undo, stale results, offline reopen, interruption, notes failure and confirmed deletion. Verify removal after relaunch and remove the replay fixture separately.
5. Score every worksheet row Pass, Fail or Unverified on that frozen revision. A owns 02–06 and consolidates 01, 09 and 10 with B. B owns 07–08. Require both runs under 60 seconds through rendering. Retire any tuned unseen case and repeat with fresh material. A privacy breach, lost recording, false commitment, wrong owner, decision or deadline blocks readiness.
