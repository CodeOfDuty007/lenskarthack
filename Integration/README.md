# Connect the iPhone meeting screen

**COMPILE-UNVERIFIED on iOS.** The bridge belongs to the iPhone app. SwiftPM tests exclude it. B reports Swift language mode 5 with Xcode 27.3 and iOS 27. The speech package alone has an iOS 17 minimum. Verify the combined target with B's SDK and deployment settings.

## Target membership

1. In the existing iPhone project add the local package containing `Package.swift`. Link its `MeetingContract`, `SpeechPipeline` and `SpeechEnginesIOS` products to the app.
2. Check that **SpeechEnginesIOS itself** can import the local `whisper` and `SherpaOnnx` C modules on device. Its guarded sources also use `SpeechText` and `SpeakerAttribution`. Have C1 check those target dependencies and native linkage, including ggml and ONNX Runtime, in the integration build. An app bridging header alone cannot expose modules to a package target. Follow [native integration](../INTEGRATION.md), [Whisper](../DeviceKit/models-whisper.md) and [Sherpa](../DeviceKit/models-sherpa.md). Check the Release build log for both concrete adapters. Link each library once.
3. Add these seven files once to the **same iPhone app target** under Compile Sources. B's symbols are internal. Leave the package manifest, B's tests and the simulator-only `ReviewHost.swift` out of this step.

   ```text
   Integration/MeetingSpeechBridge.swift
   MeetingProduct/src/GemmaNotes.swift
   MeetingProduct/src/LocalBrief.swift
   MeetingProduct/src/MeetingHistory.swift
   MeetingProduct/src/MeetingProduct.swift
   MeetingProduct/src/MeetingView.swift
   MeetingProduct/src/NotesTypes.swift
   ```

4. Set the app's `NSMicrophoneUsageDescription` to explain local meeting recording and transcription. The first `prepare()` with readable files requests permission if undecided. Capture starts only from Record.

## Local model placement

Prepare the external folder `SpeechModels` before installation. Use these exact aliases, keeping the originals and their SHA-256 values in the device receipt. Verify the installed copies against those values. Keep weights outside source control.

| Local artifact | Path relative to the built app bundle |
| --- | --- |
| Multilingual `ggml-base-q5_1.bin` | `SpeechModels/live.bin` |
| Multilingual `ggml-large-v3-turbo-q5_0.bin` | `SpeechModels/final.bin` |
| `sherpa-onnx-pyannote-segmentation-3-0/model.onnx` | `SpeechModels/segmentation.onnx` |
| `3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx` | `SpeechModels/embedding.onnx` |

Add the folder as a folder reference in Copy Bundle Resources. Inspect the built app to ensure Xcode preserved the directory. For preinstalled app-container files, pass their local parent directory as `modelDirectory:` with the same four filenames. The bridge checks file readiness, opens the models off the main actor and checks session readiness. It never fetches assets. B's notes model is configured separately.

## Inject the root

Use this wrapper in the existing `WindowGroup` as `MeetingRoot()`. Replace the example configuration ID with the version identifying the installed models and settings. Keep this owner alive across screen and meeting changes.

```swift
import SwiftUI

@MainActor
struct MeetingRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var bridge = MeetingSpeechBridge(configurationID: "speech-a4-v1")

    var body: some View {
        MeetingScreen(model: bridge.product)
            .task(id: scenePhase) {
                if scenePhase == .active { await bridge.prepare() }
            }
    }
}
```

The bridge owns one long-lived `MeetingProduct` observed directly by `MeetingScreen`. The default is B's `MeetingProduct()` with Apple Foundation Models. To preserve a host-selected local generator or storage, pass the single unconnected instance as `product:` when constructing the bridge. The bridge connects it once using the UUID-only overload and automatic speaker count.

## Lifecycle and review

- The same UUID string identifies the session, events and terminal transcript. A fresh single-use session is prepared after clear. Clear invalidates the ID immediately, then waits for the event consumer's `cleanup` before enabling another recording. Deleting an older meeting leaves the active capture alone.
- The first snapshot begins recording in B and replaces the whole caption. A 1.5-second fallback after successful mic activation keeps Stop reachable during silence or slow decoding. Early progress can also acknowledge activation. `liveRecognitionFailed` updates availability while capture continues. B shows readiness in its library and switches to processing only at Stop or finalisation.
- Complete and partial results preserve turn IDs, original words and script, timing, word references and meeting-local voice IDs. Unknown speakers stay unresolved. Review reasons distinguish unclear wording from voice uncertainty. The current contract exposes turn reasons and gaps only. The TODO in the bridge covers a future unanchored review-item field.
- Partial text, including usable text from a failed pass, stays available for review with gaps and no automatic notes. Empty speech and failures without text use B's failure screen. Cancellation returns to idle. Speech retry is disabled because the session releases the recording. Return to meetings and record again with a fresh UUID. B handles local notes retry independently.

## Report from the device

Record the build, device, OS, configuration ID and pass/fail for each check. Report counts and observations only. Keep speech, personal names, audio and embeddings out of diagnostics.

| Check | Evidence to report |
| --- | --- |
| Target membership | Seven app files, three package products, both native modules present, four model copies verified and signed app launched offline. |
| B root injection | One connected product reaches `MeetingScreen`. No speaker-count picker. Denied permission and a missing model show specific local reasons. Restoring readiness enables Record. |
| Live capture | Replacement captions, increasing time, changing meter and usable Stop during silence or preview failure. |
| One terminal per accepted start | Count starts and terminal callbacks for normal Stop, interruption, silence and cancellation. Confirm no duplicate delivery, no notes on empty or partial results and a new UUID after cleanup. Check stale events and clearing old history cannot change the next meeting. |
| Review fidelity | Compare a fictional exchange with labelled voices, a short reply, overlap and uncertain words. Check correct voices or explicit unresolved rows, original script, ordered references, nil unknown timings, gap bounds and revision. Verify correction, Undo, offline reopen and delete. |
