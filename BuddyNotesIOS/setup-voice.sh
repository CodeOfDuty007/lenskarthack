#!/bin/bash
# Prepare the local iPhone target. All large files stay in Inputs.
set -euo pipefail
cd "$(dirname "$0")"
root="$PWD"
for tool in xcodegen xcrun shasum unzip tar curl; do
  command -v "$tool" >/dev/null || { echo "Missing $tool. See README.md." >&2; exit 1; }
done
xcrun --sdk iphoneos --show-sdk-path >/dev/null
if command -v cmake >/dev/null; then
  cmake_cmd=(cmake)
elif command -v uvx >/dev/null; then
  cmake_cmd=(uvx --from cmake==4.5.1 cmake)
else
  echo "Install CMake or uv first. See README.md." >&2
  exit 1
fi
mkdir -p Inputs
cd Inputs
fetch() {
  local dest="$1" url="$2" sha
  sha=$(awk -v key="$dest" '$2 == key {print $1}' "$root/voice-checksums.txt")
  [[ "$sha" =~ ^[a-f0-9]{64}$ ]] || { echo "Missing checksum for $dest." >&2; exit 1; }
  if [[ -f "$dest" ]]; then
    printf '%s  %s\n' "$sha" "$dest" | shasum -a 256 -c -
  else
    curl --fail --location --show-error --retry 1 --proto '=https' --proto-redir '=https' -o "$dest.part" "$url"
    printf '%s  %s\n' "$sha" "$dest.part" | shasum -a 256 -c -
    mv "$dest.part" "$dest"
  fi
}
sherpa=https://github.com/k2-fsa/sherpa-onnx/releases/download
weights=https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1
fetch voice-segments.tar.bz2 "$sherpa/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2"
# The release tag is spelled "recongition" upstream.
fetch speaker-campplus.onnx "$sherpa/speaker-recongition-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx"
fetch speaker-vector.onnx "$sherpa/speaker-recongition-models/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx"
fetch whisper-ios.tar.gz https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v1.9.5
fetch ggml-base-q5_1.bin "$weights/ggml-base-q5_1.bin"
fetch ggml-large-v3-turbo-q5_0.bin "$weights/ggml-large-v3-turbo-q5_0.bin"
fetch speech-ios.zip "$sherpa/xcframework/sherpa-onnx-v2.0.4-ios-static.xcframework.zip"
fetch ort-ios.zip https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip
tar -xjf voice-segments.tar.bz2 sherpa-onnx-pyannote-segmentation-3-0/model.onnx
unzip -oq speech-ios.zip '*/ios-arm64/*'
unzip -oq ort-ios.zip '*/ios-arm64/*'
tar -xzf whisper-ios.tar.gz
"${cmake_cmd[@]}" -S whisper.cpp-1.9.5 -B build-ios \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
  -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
  -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BLAS=ON -DGGML_METAL=ON \
  -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
  -DGGML_METAL_USE_BF16=ON
"${cmake_cmd[@]}" --build build-ios --target whisper --parallel 6
cd "$root"
xcodegen generate --spec project.yml
echo "VisionProbe.xcodeproj is ready. See README.md for signing and test steps."
