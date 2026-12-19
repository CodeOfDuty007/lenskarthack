# Ownership map — assignment A (teammate A, Nikhil), interface v1.2

One writer per path. Nobody edits another owner's path; request changes through the orchestrator.
Teammate B's areas (MeetingUI, Notes, MeetingStore, ProductTests) are out of scope for this team and are not created here.

| Path | Sole writer | Purpose |
|---|---|---|
| Package.swift, scripts/, .gitignore, OWNERSHIP.md | C1 (orchestrator made the base commit) | Package manifest, shared test command |
| Sources/MeetingContract/, Tests/MeetingContractTests/ | C1 | Shared handoff v1.2 with additive transcript review evidence and A-internal v1.1 engine value types and speech-session protocol (the only contract B consumes) |
| Sources/MeetingSession/, Tests/MeetingSessionTests/ | C1 | Session lifecycle, audio clock, snapshot sequencing, Stop/drain, exactly-one terminal outcome, gaps, cleanup |
| Tests/MeetingTestSupport/ | C1 | MeetingTestSupport library product, linked only by tests |
| Tests/HandoffTests/ | C1 | Phase 0 boundary checks (Replace, Attribute, Withhold, Order, Recover, Revise) at test-provider level |
| Sources/SpeechText/, Tests/SpeechTextTests/ | C2 | Draft/final reconciliation, caption snapshots without duplication, draft-vs-final disagreement flags, context-recheck spans, numeral/transliteration equivalence map |
| Sources/SpeakerAttribution/, Tests/SpeakerAttributionTests/ | C3 | Interval merging, word coverage (60% / 20-point trial), speaker-switch splitting, turn building, uncertainty and review reasons, one-to-one ID reconciliation |
| Sources/SpeechPipeline/, Tests/SpeechPipelineTests/ | C1 | Engine protocols, session composition, fake integration tests |
| Sources/SpeechEnginesIOS/Capture/ | C1 | iPhone microphone adapter |
| Sources/SpeechEnginesIOS/Whisper/ | C2 | Live and final whisper.cpp adapters (placeholder seeded by C1) |
| Sources/SpeechEnginesIOS/Sherpa/ | C3 | sherpa-onnx adapter (placeholder seeded by C1) |
| Sources/meeting-score/, Tests/MeetingScoreTests/ | C1 | Offline Mac worksheet scorer and executable tests |
| DeviceKit/ except the two model guides below | C1 | Device setup, acceptance, samples and return report |
| DeviceKit/models-whisper.md | C2 | Whisper modules and models |
| DeviceKit/models-sherpa.md | C3 | Sherpa modules and models |
| INTEGRATION.md | C1 | Xcode integration and release runbook |
| docs/ | orchestrator | Evidence and checkpoint reports |

Run tests with `scripts/test.sh --disable-sandbox` (works with Command Line Tools or Xcode).
Keep iOS engine adapters guarded by `#if os(iOS)`. See INTEGRATION.md for native dependencies and unverified steps.

## ActionSync feature (offline checklist + sync)
| Path | Sole writer | Purpose |
|---|---|---|
| Sources/ActionSync/Core.swift | orchestrator (contract) | Shared ActionItem, OutboxEntry, ActionDestination |
| Sources/ActionSync/ChecklistImporter.swift, DuePolicy.swift, ChecklistStore.swift; Sources/ActionSyncIOS/ChecklistView.swift | C2 | Import B's saved summaries, due parsing, local item store, checklist UI |
| Sources/ActionSync/Outbox.swift, OutboxWorker.swift; Sources/ActionSyncIOS/ConnectivityMonitor.swift, BackgroundFlush.swift, AWSDestination.swift; backend/ | C1 | Outbox, flush worker, connectivity, background, AWS connector and stack |
| Sources/ActionSync/Payloads.swift; Sources/ActionSyncIOS/EventKitDestination.swift, NotionDestination.swift, KeychainStore.swift | C3 | Payload mappers (privacy), EventKit and Notion connectors, Keychain |
| Tests/ActionSyncTests/ | each owner writes only files prefixed with their ID (C1*, C2*, C3*) | Tests |
