# Device run kit

Run this from the package root on the Xcode Mac. All phone results start **UNVERIFIED**. Use only consenting participants and fictional content. The app, Xcode scheme, signed device build, local native modules and model weights are separate prerequisites.

1. In a clean checkout, run the commands below while preparing the Mac. Record the exact hash. Keep the same checkout, linked binaries, model files and app build for both runs.
2. Follow [SETUP](SETUP.md) and the engine owners' guides [Whisper](models-whisper.md) and [Sherpa](models-sherpa.md) from the merged revision. If a guide, native type or local binary is absent, record the missing component as the first blocker. Never substitute a fake in the candidate.
3. Use [ACCEPTANCE](ACCEPTANCE.md) with a copy of the shared Meeting-Release-Worksheet.md. Rehearse D, then freeze settings. Cold-launch offline before each fresh five-minute run. Keep the separate replay and controls.
4. Score the unedited fictional evidence locally. Use `meeting-score --prepare` as shown in ACCEPTANCE to prefill the two-run JSON, then complete [REPORT-TEMPLATE](REPORT-TEMPLATE.md). Return the completed report, anonymous per-run score files and reviewed trace JSON only. Keep speech, reference text, transcripts, names, prompts, embeddings and device identifiers out of the return package.
5. Use [LOGIC-TO-QUESTION](LOGIC-TO-QUESTION.md) to identify the earliest failing assumption. After tuning, assign a new build and two fresh cases.

```sh
git switch main
git pull --ff-only
git rev-parse HEAD
scripts/test.sh --disable-sandbox
swift run -c release meeting-score DeviceKit/Samples/original.json DeviceKit/Samples/trace.json DeviceKit/Samples/reference.json evidence-private/smoke
```

The fictional smoke test should give 8 edits in 129 words, 19/21 turns, weakest B (tied with C), 9/10 captions and 45,000 ms to the last visible result. Checks 05 and 06 deliberately fail. Use a fresh output directory each time. Never add DeviceKit or its samples to app resources.
