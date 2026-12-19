# Whisper models for offline iPhone capture

**COMPILE-UNVERIFIED.** The package checkout has no native whisper module, iOS SDK, model bytes or device receipt. The tag below is a proposed build baseline. Confirm it against the working app before replacing any existing build. Record actual inputs in a copy of the release worksheet. Leave the original blank.

## Stage the two multilingual models before the demo

Use the project's verified local copies when available. Otherwise use the [whisper.cpp ggml model repository](https://huggingface.co/ggerganov/whisper.cpp/tree/main) on a provisioning machine before installation. Choose one repository commit containing both files, record the full commit ID, and open each file at that revision. Save the binary payload and the trusted expected byte count and SHA-256 from the file metadata or its Git LFS pointer. The LFS fields are `size` and `oid sha256`. A Git blob ID or the checksum of a pointer file cannot verify the weights.

| Role | Upstream file | App resource alias | Expected model |
|---|---|---|---|
| Live | [ggml-base-q5_1.bin](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-base-q5_1.bin) | `SpeechModels/live.bin` | multilingual Base, Q5_1 |
| Final | [ggml-large-v3-turbo-q5_0.bin](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-large-v3-turbo-q5_0.bin) | `SpeechModels/final.bin` | multilingual Large v3 Turbo, Q5_0 |

The links are discovery locations. Freeze the selected revision before scoring. Exclude English-only `.en` weights. If using a project-specific conversion, record the source revision, conversion and quantizer commands, actual filenames and trusted manifest for that build. Confirm the same model family and quantization. No installation, download, lookup, retry service or remote fallback belongs in the app.

### Verify the payloads and installed copies

On the provisioning Mac, work in the external directory containing the two binary files. For each file compare exact bytes and the full 64-hex SHA-256 with the independently recorded values. The following example reads the expected values from a local Git checkout of the model repository at the frozen revision. Set `MODEL_REPO` and `MODEL_REV` to that checkout and commit first. If using the file metadata directly, compare the same two values manually with `stat -f '%z' FILE` and `shasum -a 256 FILE`.

```sh
set -eu
verify_whisper_weight() {
    pointer=$(git -C "$MODEL_REPO" show "$MODEL_REV:$1")
    bytes=$(printf '%s\n' "$pointer" | awk '$1 == "size" {print $2}')
    hash=$(printf '%s\n' "$pointer" | awk '$1 == "oid" {sub(/^sha256:/,"",$2); print $2}')
    test "${#hash}" -eq 64
    test "$(stat -f '%z' "$2")" = "$bytes"
    printf '%s  %s\n' "$hash" "$2" | shasum -a 256 -c -
    printf '%s  %s bytes  SHA-256 %s\n' "$1" "$bytes" "$hash"
}
verify_whisper_weight ggml-base-q5_1.bin ggml-base-q5_1.bin
verify_whisper_weight ggml-large-v3-turbo-q5_0.bin ggml-large-v3-turbo-q5_0.bin
```

Stop on any mismatch. Record both actual byte counts, both digests, the model commit and role-to-alias mapping under **Local model files, versions and checksums**. These values are unverified here.

1. Copy the two verified payloads to the aliases above outside source control. Use the existing shared `SpeechModels` folder reference in the app's Copy Bundle Resources phase, preserving the subdirectory and the two diarization files. Avoid a second copy or flattening the folder.
2. Repeat the verification for the signed build, for example `verify_whisper_weight ggml-base-q5_1.bin "$APP_BUNDLE/SpeechModels/live.bin"` and `verify_whisper_weight ggml-large-v3-turbo-q5_0.bin "$APP_BUNDLE/SpeechModels/final.bin"`. For pre-provisioned container storage, use the app's `Library/Application Support/SpeechModels/` instead, exclude it from backups, and verify the local copies before enabling Record.
3. Pass the local file URLs under `.liveRecognition` and `.finalRecognition` in the same `LocalModelAssets` used for readiness. Resolve the bundle root with `Bundle.main.bundleURL.appendingPathComponent("SpeechModels")`. See [C1's catalog and session factory](../INTEGRATION.md). Keep absolute sandbox paths out of diagnostics.

## Build and link whisper.cpp on the Xcode Mac

Prefer the already qualified artifact if present. Otherwise start from [whisper.cpp v1.7.6](https://github.com/ggml-org/whisper.cpp/tree/v1.7.6) with full Xcode, the iPhone SDK and CMake installed. Use a clean local source checkout at the tag. Confirm the [C header](https://github.com/ggml-org/whisper.cpp/blob/v1.7.6/include/whisper.h) and [Apple build script](https://github.com/ggml-org/whisper.cpp/blob/v1.7.6/build-xcframework.sh) in that checkout. Check the tag and available options again for a different project pin.

```sh
git describe --tags --exact-match HEAD
git rev-parse HEAD
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
cmake --version
grep -nE 'GGML_METAL|WHISPER_COREML|xcframework' build-xcframework.sh
bash ./build-xcframework.sh
find . -name whisper.xcframework -print
```

* For the initial device build use Metal enabled (`GGML_METAL=ON`, embed the Metal library with `GGML_METAL_EMBED_LIBRARY=ON` where supported), Core ML off (`WHISPER_COREML=OFF`). Inspect the script's actual CMake arguments **before** building. If options are hard-coded, adjust those arguments in the external build checkout and record the diff. Check the generated CMake caches for each slice. Passing an unused shell variable does not change a CMake flag.
* Metal allows GPU execution for supported ggml work. The adapter requests GPU on device and disables it on simulator. Include the matching shaders if the build uses a separate Metal library. A CPU comparison needs a separate recorded configuration. Measure latency, peak memory and thermal state on the same audio.
* Optional Core ML (`WHISPER_COREML=ON`) moves supported encoder work to Core ML and may use the Neural Engine. It requires matching compiled encoder assets in addition to ggml weights. Follow the pinned project's Core ML conversion instructions for the exact model. Check Turbo support before enabling. Use the loader's expected sibling names for the chosen basenames, typically `live-encoder.mlmodelc` and `final-encoder.mlmodelc` for these aliases. Verify encoder selection, startup cost and any fallback separately. Keep it off if the matching encoder or support is unverified.
* Inspect the resulting XCFramework's `Info.plist` with `plutil -p`, its device binary with `xcrun lipo -info`, and the slice's `Modules/module.modulemap`. Require iOS arm64, the module name `whisper`, and visibility of the matching ggml declarations. Record the build flags, tag, commit, Xcode/SDK versions and binary checksum. Confirm the C API exposes token data, model metadata, non-speech suppression, logging and the abort callback used by the adapter.
* C1 should register the local `Vendor/whisper.xcframework` binary target in the integration copy as described in INTEGRATION.md. **Add `SpeechText` directly to the `SpeechEnginesIOS` dependencies** alongside `MeetingContract`, `SpeechPipeline` and the conditional iOS binary. Link the pinned build's required ggml libraries, C++ runtime and Apple frameworks once. Embed and sign dynamic frameworks only. Verify a Release device build that actually references both recognizers. The guard excludes the implementation on a host without the module.
* **Bridging-header alternative.** If the app already uses raw archives, compile the adapter once in A's app target with the matching header search paths and `#include "whisper.h"` in that target's Objective-C bridging header. In that integration copy replace the module guard with `#if os(iOS)`, omit `import whisper`, and link the three Swift products above directly. The app's bridging header cannot expose declarations inside SwiftPM. Do not compile a second copy in the package.

## Prepare the session

After catalog preflight, construct both recognizers off the UI thread during setup. The initializers synchronously load and validate one context each. Retain the pair through the meeting. Use fresh meeting state for the next recording. The catalog must include C3's assets too.

```swift
let live = try WhisperLiveRecognizer(assets: assets, threads: 4)
let final = try WhisperFinalRecognizer(assets: assets, threads: 4)
let session = LocalSpeechSession.make(
    capture: MicrophoneCaptureSource(), assets: assets, live: live, final: final,
    diarizer: diarizer, mode: .automatic, windowMS: 8_000, stepMS: 1_000
)
```

Surface `SpeechFailure.missingAsset` or `.invalidAsset` by role and repair locally before starting. The native check covers multilingual support, dimensions and quantization. Checksum verification remains a provisioning step. An invalid thread count or decode fault raises `.recognitionFailed`. The native log callback is process-wide and silenced once before load. Coordinate this with other uses of whisper.cpp. Keep token text, paths and names out of exported diagnostics.

### Freeze the setup

Copy the actual values into the matching worksheet rows, including any deviation from these proposed defaults.

| Worksheet field | Record |
|---|---|
| Source revision and build configuration | Merged A and app commits, Release scheme, Xcode, SDK, whisper.cpp pin, local build changes, checksums, Metal and Core ML flags |
| App build, dependency lock revision, sherpa-onnx version | App build and lock identifiers, native versions and linked slices, C3's speaker configuration |
| Phone model, iOS build, storage available | Actual device, OS build, free space, installed assets and cold-start readiness |
| Live ASR, final ASR, quantisation and decoding settings | Both filenames and quantizations, live 8 s window and 1 s step, one full final pass, four threads per context, greedy best-of-one, temperature 0, temperature increment 0, no prior context, non-speech suppression on |
| Sample rate, channel count, audio route, language, translation | 16,000 Hz mono Float32, actual route, automatic language (`"auto"`, detection-only mode off), translation off |
| Short-segment policy, extra check and alignment version | Token timestamps enabled, absolute milliseconds from the supplied origin once, 10 ms ticks, segment fallback, unknown if neither usable, D2-v3 WER, C3 alignment version and thresholds |
| Other worksheet rows | Record actual segmentation and embedding assets, count mode, notes settings, room and seat geometry, battery, charging and thermal state, date, time zone, anonymous case and observer IDs |

Greedy decoding with one candidate and no temperature fallback avoids stochastic retries and bounds the number of searches per window. It does not guarantee identical outputs across devices or backends. Both contexts use zero decoder offset. Only the merger adds the original window or recording offset. The adapter retains the actual byte stream across subword boundaries and does no language or script rewriting.

## Questions to answer on the device

1. Does the 8 s / 1 s schedule meet the ten-phrase live gate, including the last minute, while C1 skips superseded windows? Inspect repetitions, a clipped first word and the last partial buffer at Stop.
2. Does automatic language detection on short Hinglish windows retain both scripts and prohibitives? Check changed amounts, currency and percent markers with non-speech suppression enabled. Compare the same speech in the full final pass.
3. Do token boundaries for short words such as “nahi” match the audio and speaker switches? Count unavailable, zero-width and segment-only estimates. Review overlapping speakers and missed denials separately from WER.
4. Can both models coexist with diarization and notes within the phone's memory and thermal budgets? Measure cold load, live work, Stop to labelled text and Stop to last visible result. Check cancellation during Metal work, rapid Stop and a fresh meeting. The abort callback is cooperative.
5. With local weights missing, swapped or damaged, is Record blocked with the correct role? Test in Airplane Mode after a cold launch and inspect logging and networking separately. Replay the same fictional fixture twice before the two fresh scored runs.

All model identity, native compilation, device performance and release results remain unverified until those checks run.

## Freeze D2-v3 for the WER sample

Scoring keys never replace transcript text or hide draft/final disputes. Freeze the protected names and object words before viewing either hypothesis. Keep the number of spoken reference words as the denominator, even when multiple words match one written amount.

| Input in the sample | D2-v3 comparison |
|---|---|
| `rupaye`, `rupees`, `rupaiya`, `rupay`, `rs`, `Rs.`, `रुपये`, `रुपए`, `₹`, `INR` | One rupee unit before or after an amount. Match case-insensitively and ignore incidental punctuation. Protected words cannot use these aliases. |
| Hindi cardinal or 1–99 in ASCII or Devanagari digits followed by a listed scale | Match the product as a single numeric value. A following spoken rupee unit can match a leading symbol. |
| Missing or changed currency on an otherwise equal amount | One edit, including for a spoken compound. Keep distinct currency symbols distinct. |
| Leading decimal point, sign, trailing currency or percent | Preserve the marker. Changing it changes the amount. |

Record the version returned by `WordErrorScorer.version` with the sample. The complete cardinal, scale and spelling tables live in [WordError.swift](../Sources/SpeechText/WordError.swift).
