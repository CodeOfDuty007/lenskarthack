# Ownership map — assignment A (teammate A, Nikhil), interface v1

One writer per path. Nobody edits another owner's path; request changes through the orchestrator.
Teammate B's areas (MeetingUI, Notes, MeetingStore, ProductTests) are out of scope for this team and are not created here.

| Path | Sole writer | Purpose |
|---|---|---|
| Package.swift, scripts/, .gitignore, OWNERSHIP.md | C1 (orchestrator made the base commit) | Package manifest, shared test command |
| Sources/MeetingContract/, Tests/MeetingContractTests/ | C1 | Shared handoff v1 value types and speech-session protocol (the only contract B consumes) |
| Sources/MeetingSession/, Tests/MeetingSessionTests/ | C1 | Session lifecycle, audio clock, snapshot sequencing, Stop/drain, exactly-one terminal outcome, gaps, cleanup |
| Tests/MeetingTestSupport/ | C1 | Scripted speech provider, linked only by tests |
| Tests/HandoffTests/ | C1 | Phase 0 boundary checks (Replace, Attribute, Withhold, Order, Recover, Revise) at test-provider level |
| Sources/SpeechText/, Tests/SpeechTextTests/ | C2 | Draft/final reconciliation, caption snapshots without duplication, draft-vs-final disagreement flags, context-recheck spans, numeral/transliteration equivalence map |
| Sources/SpeakerAttribution/, Tests/SpeakerAttributionTests/ | C3 | Interval merging, word coverage (60% / 20-point trial), speaker-switch splitting, turn building, uncertainty and review reasons, one-to-one ID reconciliation |
| docs/ | orchestrator | Evidence and checkpoint reports |

Run tests with `scripts/test.sh` (works with Command Line Tools or Xcode).
iOS engine adapters (AVAudioEngine capture, whisper.cpp, sherpa-onnx) are pending: they must wrap the existing iPhone app's working stack, not replace it.
