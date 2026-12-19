# Offline speaker models and iPhone checks

**COMPILE-UNVERIFIED on iOS.** The adapter targets [sherpa-onnx v2.0.4](https://github.com/k2-fsa/sherpa-onnx/releases/tag/v2.0.4) and its [C header](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/sherpa-onnx/c-api/c-api.h). This is a proposed reproducible pin. The phone's existing version, binaries, model hashes and scores are unknown. Preserve the working app as a control. Check compatibility in a separate integration build.

## Stage the files before the demo

Use a connected provisioning Mac before installation. The app only reads local files. Obtain the following pair from the [upstream model guide](https://k2-fsa.github.io/sherpa/onnx/speaker-diarization/models.html) and [C example](https://github.com/k2-fsa/sherpa-onnx/blob/master/c-api-examples/offline-speaker-diarization-c-api.c). Retain the model notices and review distribution terms. The spelling of the embedding release tag is upstream's.

| Role | Source file | Installed bundle path |
|---|---|---|
| `.segmentation` | [pyannote 3.0 archive](https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2) → `sherpa-onnx-pyannote-segmentation-3-0/model.onnx` | `SpeechModels/segmentation.onnx` |
| `.embedding` | [3D-Speaker ERes2Net Base](https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx) | `SpeechModels/embedding.onnx` |

Place both downloads in an empty staging directory outside the repository. Use these commands there to prepare the bundle files and hash manifest.

```sh
tar -xjf sherpa-onnx-pyannote-segmentation-3-0.tar.bz2
mkdir -p SpeechModels
cp sherpa-onnx-pyannote-segmentation-3-0/model.onnx SpeechModels/segmentation.onnx
cp 3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx SpeechModels/embedding.onnx
shasum -a 256 SpeechModels/segmentation.onnx SpeechModels/embedding.onnx > sherpa-models.sha256
shasum -a 256 -c sherpa-models.sha256
```

Compare to trusted release hashes when available. The locally generated manifest establishes repeatability only. Record original filenames, source URLs, byte sizes, SHA-256 values and model variants in the private build receipt. Use the full segmentation model above. A quantized variant or existing alternative needs its own receipt and calibration. Do not commit weights.

Combine these files with C1's existing recognition assets in one folder reference, preserving the directory in Copy Bundle Resources. Check the built app by running `shasum -a 256 -c /absolute/path/to/sherpa-models.sha256` from the built `.app` directory. Bind both URLs through the same `LocalModelAssets` as in [the integration guide](../INTEGRATION.md). Check catalog readiness, then actually open the models during setup off the main thread. Missing, unreadable, empty or nonlocal assets must stop setup. Verify airplane-mode cold launch and missing-file recovery without downloading anything.

## Native build and Swift import

1. On a full Xcode Mac, use the [iOS build guide](https://k2-fsa.github.io/sherpa/onnx/ios/build-sherpa-onnx-swift.html) and inspect the [build script](https://github.com/k2-fsa/sherpa-onnx/blob/master/build-ios.sh) at the selected tag. Prepare CMake, wget, unzip and the iOS SDK. The script may fetch ONNX Runtime and other build inputs during provisioning. Record Xcode, SDK, CMake, compilation flags, tag, commit, ONNX Runtime version and SHA-256 of the device libraries and header.

   ```sh
   git clone --branch v2.0.4 --depth 1 https://github.com/k2-fsa/sherpa-onnx.git
   cd sherpa-onnx
   git rev-parse HEAD
   ./build-ios.sh
   find build-ios -name '*.xcframework' -print
   ```

2. Locate the static `build-ios/sherpa-onnx.xcframework` and matching `build-ios/ios-onnxruntime/onnxruntime.xcframework` (resolve the version symlink when copying). Inspect each Info.plist for device arm64 and required simulator slices. Check `sherpa-onnx/c-api/c-api.h` and exported symbols, especially `SherpaOnnxOfflineSpeakerDiarizationProcessStream`. Older copies may lack stream options or `window_shift_ratio`. Mixing headers and libraries can break struct layout.
3. Upstream's [Swift bridging header](https://github.com/k2-fsa/sherpa-onnx/blob/master/swift-api-examples/SherpaOnnx-Bridging-Header.h) imports `sherpa-onnx/c-api/c-api.h` into the app target. A SwiftPM target needs its own importable C module. This adapter expects a **Clang module named SherpaOnnx exposing the C declarations**. Upstream packages can instead expose a Swift wrapper or `SherpaOnnxC`. Check the actual module map. For local static archives place this module map in the staging include root alongside the `sherpa-onnx/` directory before packaging both slices with `xcodebuild -create-xcframework` as in the script. Use an isolated copy and avoid duplicate modules.

   ```text
   module SherpaOnnx [system] {
       header "sherpa-onnx/c-api/c-api.h"
       export *
   }
   ```

4. C1 registers the local binary targets in the Xcode integration copy only. Give `SpeechEnginesIOS` direct dependencies on `SpeakerAttribution`, the local `SherpaOnnx` module and its matching ONNX Runtime, alongside `SpeechPipeline` and `MeetingContract`. Link the static libraries and libc++ once, carrying over the runtime's system frameworks. Use no remote package dependency. Alternatively compile this guarded source once in the app target with the same module map and local products. A bridging header by itself will leave `canImport(SherpaOnnx)` false.
5. Build for iOS 17+ arm64 in Release. Explicitly reference `SherpaSpeakerDiarizer` from composition to catch a silently excluded guard. Check the version in the trace against the pin. Run real PCM through both models and check duration and labels before accepting the build. A successful Mac build skips this branch.

## Configuration and evidence

Prepare one actor per engine lifetime. It loads both models once, serializes access and makes a fresh stream per recording. Each mode change updates only clustering. The optional `SherpaVoiceEmbedder` loads a separate extractor once if requested. Budget that additional memory. No embeddings cross to notes or history. Cancellation is checked around synchronous inference. The C call can still run to completion before cleanup.

```swift
let settings = SherpaDiarizationSettings(clusteringThreshold: 0.5,
    minDurationOnSeconds: 0.05, minDurationOffSeconds: 0.01,
    windowShiftRatio: 0.10, minActiveRatio: 0.20)
let diarizer = try SherpaSpeakerDiarizer(assets: assets, settings: settings)
// Inject diarizer into LocalSpeechSession with mode .automatic.
// Collect evidence after finalization and before reusing the actor.
let evidence = await diarizer.lastTrace
```

Keep the trace with A's anonymous case ID and frozen configuration ID. It records the runtime version, settings, mode, input sample count, accepted, invalid and clipped counts and completion flag. It holds only the last invocation. C1's stage timings separately measure wall time. A missing trace means the pass may never have started. Never export paths, voices, names, transcript, audio or embedding vectors.

| Setting | Starting point and device check |
|---|---|
| Capture | 16,000 Hz mono Float32 in [-1, 1], full original clock including gaps. Compare sample count divided by 16, rounded down, to the accepted audio duration in ms. |
| Count | Automatic sets `num_clusters = -1` and uses the distance threshold. `.knownDiagnostic(n)` requires a positive Int32 and bypasses the threshold. Record the disclosed count. Switch back to automatic and verify results on the same input. |
| Segmentation | Trial minimum on 0.05 s, off 0.01 s. Compare with the installed settings. Longer minimum on can remove short denials. Longer minimum off can bridge interruptions. Check false fragments as well as missed speech. |
| Window | The model fixes window size. Read its metadata and pass the verified sample count as `modelWindowSamples` for the trace, otherwise leave it unknown. Shift 0.10 is a fraction of the window. Compare 0.20 on identical development audio. Measure lost switches and end-to-end latency. Keep the faster setting only if critical attribution holds. |
| Embedding activity | `minActiveRatio = 0.20` controls which windows contribute directly to clustering. Check sparse and quiet speech. This is separate from the word lead rule. Both networks use CPU, one thread each. |
| Conversion | Round each endpoint to nearest ms, halfway away from zero. Clip to the capture range. Drop invalid indices, nonfinite bounds, reversed, empty or collapsed intervals. Preserve ties and overlap. Investigate every nonzero invalid count before scoring. All-invalid native output fails attribution. |

The [C stream options](https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.4/sherpa-onnx/c-api/c-api.h#L4298-L4321) set the duration and window controls on each call, including explicit zero durations. Output labels are decimal local indices. Only the attributor can assign meeting IDs.

## Calibrate on development recordings only

Use consented fictional recordings on the intended phone. Freeze reference turns and opening identities independently. Include short negations, overlapping corrections, a returning speaker and a later joiner. Replay identical samples with the same capture gaps. Establish the installed pipeline as control. In automatic mode start at 0.50 and compare 0.40 and 0.60, varying only the distance threshold. Inspect splits and merges by voice. Rank critical wrong-speaker errors first, then weakest-speaker recall, whole-turn accuracy and finalization time. Unknown and missing turns count as misses. Keep the control on a tie. Freeze model hashes, runtime, settings and measured minimum before unseen input. Never tune on an unseen or scored meeting.

### Measure the voice-check minimum

1. Select multiple independently verified, continuous solo runs from every development voice, including the quietest one. Exclude gaps, overlap and clipped speech. Prepare independent long reference spans and deliberately mismatched comparisons. Keep all samples and vectors temporary on the phone.
2. For the calibration probe only, initialize the optional extractor with `CoverageThresholds(voiceCheckMinimumMS: 1)` so the fallback cannot censor short trials. Call `embedding(samples:spanMS:localSpeaker:segments:)` with the full indexed audio and complete segmentation. Sweep contained spans from short to long, for example 50 ms increments through 2 s, then narrow around the transition. Vary offsets, repeat each trial, and never pad a short sample. Record only duration, trial counts, readiness failures, invalid vectors and correct or incorrect comparisons.
3. Establish a repeatable lower bound across voices. Require ready, finite, nonzero vectors and reliable same-voice separation from impostors on independent development spans using the app's frozen comparison rule. Readiness alone cannot confirm identity. If no stable minimum emerges, leave calibration unknown and withhold unsupported matches. Remeasure after model, preprocessing or runtime changes.
4. Supply the verified positive integer to both consumers. The measured value replaces the 400 ms fallback in either direction. A clean short reply can retain interval attribution even when a second check is unavailable. A short switch with conflicting voices stays unresolved.

```swift
guard let thresholds = CoverageThresholds().withMeasuredVoiceMinimum(ms: measuredMS)
else { throw SpeechFailure.attributionFailed }
let attributor = TranscriptAttributor(thresholds: thresholds)
let embedder = try SherpaVoiceEmbedder(assets: assets, thresholds: thresholds)
```

`DefaultTranscriptStage` constructs `TranscriptAttributor()` directly. C1 must inject the configured attributor there or supply a custom `TranscriptStage` through the session initializer. The factory alone retains the trial fallback. The optional extractor produces evidence only. The caller must decide whether a comparison is supported and discard vectors after use.

For both windows and reruns, count only continuous intersections where each pass reports exactly one active voice. Each contributing intersection must independently meet the voice minimum. Silence or simultaneous speech breaks a run. The former 20 ms floor and 20% relative-duration rule are retired. Use `reconcile(_:with:confirmedNewLocalLabels:)` only with independently established joiner labels from the current pass. The two-argument call assumes no confirmed joiners. Without a supported match or confirmation, keep the words and withhold the ID.

### Challenge each assumption before freezing

| Trial rule | Observation supporting retention | Observation requiring review |
|---|---|---|
| 60% word coverage | Independently labelled boundary words at or above the cutoff stay with the right speaker. | Quiet corrections attach to a neighbour, or reliable clean words just below it repeatedly go missing. |
| 20 percentage point lead | Close splits remain uncertain and wider leads track the reference. | A wide lead often picks the wrong speaker or clean changes are withheld unnecessarily. |
| Continuous shared minimum | A single clean match at the measured minimum can transfer. Disconnected shorter matches cannot add up to qualify. | A sliver or mixed span transfers a name, or a well-supported return loses its identity. |
| Independent joiner evidence | A confirmed new voice gets a fresh ID. A separate run after a gap stays unresolved without confirmation or matching evidence. | A long silence creates an identity or transfers the previous speaker's alias. |
| 20% global margin | A match persists after discounting its weight. Near ties are withheld. | A fragile permutation transfers a name or robust opening matches are frequently rejected. |
| 100 ms boundary tolerance | A short discrepancy adjoins a supported run within one continuous solo span, and the other voice is independently accounted for. | An isolated rejection across silence is treated as jitter, or merged speakers share one old identity. |
| 400 ms fallback | The measured minimum is similar and the short-switch safeguard protects corrections. | Shorter spans reliably separate voices or longer spans are needed for reliable checks. Replace with measured data. |
| Automatic versus disclosed known count | Automatic recovers established voices and joiners without swaps. | A diagnostic count masks merges or splits, or automatic misses the quietest voice. Keep automatic for joiner and unseen runs. |

Run `scripts/test.sh --disable-sandbox` for the normal package. Run `scripts/test.sh --disable-sandbox -Xswiftc -DSHERPA_HELPER_TESTS --filter DiarizationConversionTests` for the opt-in Swift Testing fixtures under the round 3 source-only write scope. Neither command qualifies iOS inference.
