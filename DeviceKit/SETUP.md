# Xcode and device setup

## Register the package and the native engines

1. Select full Xcode in Settings → Locations → Command Line Tools. Open the existing app workspace, or its project if it has no workspace. Confirm the iPhone scheme, test target, B's agreed root initializer, existing signing and iOS 17+ deployment target. Run `scripts/test.sh --disable-sandbox` in the package checkout. A owns registration and wiring.
2. File → Add Package Dependencies → Add Local → choose the folder containing Package.swift. In the app target's General → Frameworks, Libraries, and Embedded Content, add MeetingContract, SpeechPipeline and SpeechEnginesIOS. Link MeetingContract to any separate B target importing it. Keep package sources out of the app Compile Sources phase. Leave the existing entry point in place. The Mac scorer, scripted provider and fixtures stay out of the app.
3. Use [Whisper](models-whisper.md) and [Sherpa](models-sherpa.md) for the exact pinned modules, compile conditions, adapter initializers, language and clustering options. Inspect local XCFramework module maps and confirm device arm64 slices. If the app already wraps both modules, use its implementations of LiveRecognizer, FinalRecognizer and SpeakerDiarizer at the composition point. For adapters built in SpeechEnginesIOS the package target itself needs module visibility. Have C1 apply the local `.binaryTarget` declarations and conditional dependencies in [INTEGRATION §2](../INTEGRATION.md#2-provide-native-modules-offline) in the Xcode integration checkout. Replace example names with the module maps' actual names. Register any required ggml and ONNX Runtime binaries too. Preserve the known C++ and platform linker flags. Link each binary once, embed and sign dynamic frameworks only. An app bridging header alone cannot satisfy package imports. Check the device build log for both concrete adapters. Stop on a missing module or excluded compile guard.
4. Reuse installed local files or add one folder reference called `SpeechModels` to the app target. Verify Copy Bundle Resources preserves the directory and check the built app for each file. Map the actual four files to `SpeechAsset.liveRecognition`, `.finalRecognition`, `.segmentation`, `.embedding`. [INTEGRATION §3–4](../INTEGRATION.md#3-prepare-the-phone) provides `speechAssets()` using local aliases `live.bin`, `final.bin`, `segmentation.onnx`, `embedding.onnx`. If names differ change the mapping once. Keep weights outside git. Record `shasum -a 256 SpeechModels/*` on the Mac before install and verify packaged files against those digests. Check B's existing local Gemma load separately. No runtime downloads, telemetry, external lookups or fallback.
5. Target → Info → Privacy – Microphone Usage Description (`NSMicrophoneUsageDescription`) → “Record meeting audio for on-device transcription and speaker separation.” Request `AVAudioApplication.requestRecordPermission` in setup. Denied access requires Settings → Privacy & Security → Microphone. Disconnect accessories. Verify built-in route, hardware rate/channels and converted 16 kHz mono before the run.

## Instrument one meeting

Debug enables file export automatically. For the frozen on-device test use Release optimization in a **dedicated internal test build**. Compile both the package's SpeechPipeline target and the app's test wiring with `-DDEVICE_KIT`. A can set `swiftSettings: [.define("DEVICE_KIT", .when(platforms: [.iOS]))]` on SpeechPipeline in the local test manifest and add `DEVICE_KIT` to the app test configuration's Swift Active Compilation Conditions. Record this exact test revision and settings. Verify both compiler invocations. Exclude these settings and export wiring from distribution builds. The standard Release package has no trace file writer.

In A's composition code import Foundation, MeetingContract, SpeechPipeline and SpeechEnginesIOS. Use a new recorder before loading speech models. For example, with the actual numeric build and hex revision supplied by your build configuration:

```swift
let trace = RunTrace(build: buildNumber, revision: gitRevision)
let assets = speechAssets()
```

Around each real local load call `trace.beginModel(role, url: localURL, sha256: verifiedHex)` and call `trace.endModel(role, loaded: true)` on success or `trace.endModel(role, loaded: false)` before propagating a loader failure. Use neutral model basenames. Leave the digest nil if unknown. Never mark file preflight as a load. For already warm models record that in the report and leave load times absent.

```swift
let session = LocalSpeechSession.make(
    capture: MicrophoneCaptureSource(), assets: assets,
    live: base, final: turbo, diarizer: sherpa, trace: trace,
    mode: .automatic, windowMS: 8_000, stepMS: 1_000
)
```

Pass that instance as `any SpeechSession` into B's confirmed root parameter from the existing App/WindowGroup. Retain it outside body recomputation. B creates a unique UUID via `MeetingID()`, local start, zone and configuration ID. Check `await session.readiness()`, then subscribe to `session.events` once and call `try await session.start(request)`. B replaces increasing snapshots for the active ID, accepts one terminal and preserves revision 1. Allocate new meeting-scoped state next time. Do not add a second mic or event consumer.

Agree these test callbacks with B. The recorder supplies one monotonic clock and keeps the first occurrence of each mark.

| When | Call |
|---|---|
| First nonempty live text actually painted | `trace.mark(.firstVisibleDraft)` |
| Stop button handler, before scheduling async work | `trace.mark(.stopTap)` then `await session.requestStop()` |
| First usable final text and first labelled revision painted | `trace.mark(.finalText)` and `trace.mark(.labelledTranscript)` respectively, together if simultaneous |
| Validated summary and decisions visible | `trace.mark(.summaryAndDecisions)` |
| Complete validated actions and open items visible | `trace.mark(.actionsAndOpenItems)` |

Leave missing marks absent. A placeholder, failed notes or a callback before drawing earns no visible mark. The trace records emission and delivery separately. Trace offsets start at recorder creation, OriginalTranscript offsets at capture start. First audible is the first sample reaching the documented peak threshold. Model readiness and clock evidence are distinct.

## Save evidence and go offline

After all visible results (or a recorded failure), export under the app's local, backup-excluded test directory with data protection. Use a new directory per run and never use cloud storage. In test-only wiring:

```swift
#if DEBUG || DEVICE_KIT
try trace.export(to: directory.appendingPathComponent("trace.json"))
if let original {
    try JSONEncoder().encode(original).write(
        to: directory.appendingPathComponent("original.json"),
        options: [.atomic, .completeFileProtection])
}
#endif
```

Here `original` is the untouched terminal OriginalTranscript if present. A failure without one gets a trace and blocker report only. For specifically consented fictional test material, after timing finishes retrieve the test directory locally via Xcode → Window → Devices and Simulators → device → Installed Apps → app → Download Container. Keep the container private. Score only on the designated offline Mac. Delete private copies and the container after qualification. If consent forbids local transfer, keep everything on the phone and leave Mac-only metrics unverified.

Product → Clean Build Folder, select the physical device and install the frozen test scheme. Before **each** scored meeting unplug, enable Airplane Mode, turn Wi-Fi and Bluetooth off explicitly in Settings, force-close the app and relaunch from the Home Screen. Verify assets, permission and route offline. Keep the app foregrounded. Separately inspect network activity including non-HTTP traffic, diagnostics, local files and backup exclusions during launch, recording, Stop, notes and history. Disconnected success alone cannot certify privacy.
