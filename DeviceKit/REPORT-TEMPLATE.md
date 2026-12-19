# Device return • one frozen build

Copy this form and [return-template.json](return-template.json) per candidate. The combined JSON follows [report.schema.json](report.schema.json) (Draft 2020-12). Per-run `meeting-score` output is an input to this form. Use null for unavailable measurements, never substitute zero. Keep evidence anonymous and attach only reviewed local files. No original/reference JSON, quotes, names, prompts, audio, model data, credentials, device IDs, logs or containers.

**Candidate** ______  **Build** ______  **Date / time zone** ______  **Decision** UNVERIFIED / HOLD / ten verified passes

- Record full revision, app and B revisions, scheme/configuration, dependency lock, Swift/Xcode, device model and OS, free storage, room and route, time source and operator code.
- For each of live, final, segmentation, embedding and notes record neutral filename, SHA-256, model/runtime version, quantization, decode/language and translation options, clustering shift/count, voice minimum, prompt and sampling configuration. Identify warm models. Compare against trace settings.
- For each run record noise, orientation, distances, quiet voice letter, joiner time, battery before/after, charging, thermal and memory observations. Note UI timing method. Record replay, interruption and deletion under controls.
- In `runs.run1` and `runs.run2` enter trace and score **basenames** (e.g. `run1-trace.json`, `run1-score.json`). Fill `measurements` with the matching keys from each scorer report as specified by the schema, including per-voice counts/rates, weakest letter, ten delays and visible times. Exclude computed checks, captionPass and equivalenceMap from that object. A missing numeric result is null. Enter independent counts in `review`. A blocked run can leave measurements null. List reviewed control trace filenames in `controlTraceAttachments`.

| Measurement | Run 1 | Run 2 |
|---|---|---|
| Duration, gaps, complete start and last word | | |
| First audible / first visible draft, ten caption delays and misses | | |
| WER map version, N, S/D/I, sample WER, script or translation errors | | |
| Detected / expected voices, each letter correct / total and lowest | | |
| Missing / unresolved / wrong turns, overlap fragments | | |
| Turns with draftFinalDisagreement / unanchored review items by category / unconfirmedSpeech | | |
| Missing critical clauses / invalid review links / disputed claims withheld | | |
| Critical spans correct / expected, critical turns with speaker errors | | |
| Decisions correct / expected, false decisions | | |
| Actions correct / expected, inventions, open correct / expected, bad links | | |
| Stop to drain / final ASR end / diarization end / attribution end / delivery | | |
| Stop to visible text / labels / summary and decisions / actions and open items / last | | |

All times in ms. Subtract `marks.stopTap` from absolute stage ends, never from durations. Preserve raw trace JSON for the orchestrator. If Stop or a presentation mark is absent, state which one.

## Review controls and CB01

- For each run record counts for negation, weekday, time, number and objectWord separately. A single omission can have multiple categories. Record unknown windows, independently confirmed omissions, items shown on reopen, withheld claims and deletion results. Use anonymous counts in check 06 evidence and control results under 01, 02 and 10. Never attach draft or final readings. Count missed words and turns even when flagged.
- Record route formats before/after, gap and resumption ___, meter during live failure ___, early terminal and retry ___, no-final-words status ___, reader return vs cleanup order ___.
- Attach the [CB01 checklist](LOGIC-TO-QUESTION.md#cb01--open-blocker--unverified) as a redacted Markdown receipt. Root signature ___, configuration ID match ___, product membership and release exclusions ___, build and test counts ___, device outcome ___, first blocker ___. Link the receipt by anonymous ID in JSON evidence. Keep the existing JSON schema.

## Evidence and decision

Prefer the [two-run preparation command](ACCEPTANCE.md#mac-scorer) to copying numbers by hand. Review its output, fill the remaining fields and update the observer decisions. The helper writes only the local JSON form. It does not copy or send attachments.

Use PASS, FAIL or UNVERIFIED in each column. In JSON, leave inapplicable run/control cells UNVERIFIED and explain applicability in evidence. For each combined status include evidence IDs, observer judgement and earliest failing stage. Carry any observed numeric failure forward. A numeric pass never covers a separate control.

| ID | Owner | Run 1 | Run 2 | Control | Combined | Evidence / stage |
|---|---|---|---|---|---|---|
| 01 Offline and privacy | A+B | | | | | |
| 02 Capture and recovery | A | | | | | |
| 03 Captions | A | | | | | |
| 04 Languages and WER | A | | | | | |
| 05 Speaker attribution | A | | | | | |
| 06 Critical facts | A | | | | | |
| 07 Summary and decisions | B | | | | | |
| 08 Actions and follow-ups | B | | | | | |
| 09 Visible completion | A+B | | | | | |
| 10 Replay and control | A+B | | | | | |

Verified __ / 10 · Failed __ · Unverified __. Control evidence IDs ______. Remaining unseen case ______.

## Triage

Record `firstBlocker` and each `weakPoints` entry with check, stage, anonymous case ID, capture-relative offset if known, observed mismatch and smallest next test. A null first blocker means none established. Use the earliest supported stage.

| Stage | Evidence to compare |
|---|---|
| capture | Mic permission/route, first audible, gap bounds, drain and missing tail |
| recognition | Live/final asset load, first emit, draft disagreement categories, WER and wrong critical words |
| attribution | Segmentation/embedding loads, diarization and alignment intervals, coverage, overlap and speaker counts |
| lifecycle | Stop request, duplicate/stale event, terminal status, cancellation, cleanup or wrong meeting |
| B-side | Emit-to-display delay, correct source but wrong notes, validation, edits, persistence or deletion |
| unknown | Missing observation, conflicting clocks or unconfirmed cause |

Example observation: `Run2, 06, attribution, 173200 ms, one disputed correction unresolved, compare solo coverage on consented replay`. Do not include the disputed words.
