# Acceptance and scoring

Use a new copy of Meeting-Release-Worksheet.md per frozen revision. Keep the original blank. Only consenting participants and fictional content. Label people A, B, C, optionally D. Build the reference independently, resolve disputed critical lines with a second listener before seeing the output and save first results before any edits. Unknown evidence stays UNVERIFIED.

## Run order

1. Development only, worksheet §2. B runs typed case D through local notes. Repeat it with three live voices, including T05's question, T06's quiet denial and revised date. Verify the earlier promise remains linked, review does not become approval, the withdrawn proposal stays dropped and the unowned follow-up stays open. Vary a deadline, genuine object wording and negation. Keep all answer keys outside the app. Record the first failing stage. Fix and freeze before starting fresh runs.
2. Freeze app, speech and B revisions, dependency locks, model hashes, decode/count/shift settings, extra check, thresholds, notes prompt/settings, device and room. Follow [SETUP](SETUP.md) before each take. Select two phrases per minute in advance, including the last minute. Choose the fixed WER sample before viewing app output. Capture independent reference boundaries, overlap, critical intervals and corrections with anonymous IDs.
3. Run 1 controlled, five minutes. Follow worksheet §3 minute by minute. Use three people and at least 20 reference turns, aiming for five per person. Place one closer and one quieter/further away. Include Hindi, English and Hinglish, a Hindi budget, separate commitments, brief silence, a quiet change under interruption, a dropped idea, an open task and a meaningful last word immediately before Stop.
4. Run 2 unseen, five minutes. Repeat cold launch, change seats and topic. The observer privately changes names, amount and deadline. Include a question by another person, review without approval, reversal and final unowned follow-up. If possible add a fourth person for three turns. Record any untested joiner scenario. Keep automatic count. Never reuse an unseen case after tuning.
5. Controls, worksheet §6. Interrupt a short take and inspect gap bounds, valid prefix and mic release. Simulate a notes failure with B and reopen the transcript. Replay one separate consented fictional input twice via the test-only indexed capture provider with identical settings, ordered frames and tail. Map identities once per pass. Compare critical decisions, owners, dates and links. B performs one-turn reassignment, meeting-only alias, undo, stale-response rejection and offline reopen. Before deletion invalidate the active ID, cancel pending work and call `await session.cleanup(id)`. B confirms deletion, relaunches and checks local history, corrections, notes and derived files. A checks temporary audio and deletes the replay fixture and private exports.

## Review and recovery controls

Before freezing, complete the [CB01 receipt](LOGIC-TO-QUESTION.md#cb01--open-blocker--unverified) on the Xcode machine. Exercise the following separately with fictional speech, then inspect both scored runs without edits.

- **02 and 03** — Change route or input rate while speaking. Record old/new hardware format, last and next sample index, gap interval, resumed mono rate, tail and mic release. Force a live job failure. Check the level and elapsed time continue while text holds. Verify a rejected start can be retried, and early input loss delivers one terminal even without Stop.
- **04 through 08** — Include a quiet standalone denial. Compare the accepted preview with the untouched final decode locally. For a changed word inspect the affected turn's `draftFinalDisagreement`. For a completely omitted clause inspect `reviewItems` for stable IDs, categories, both readings, bounded recheck windows when timed and valid nearby turn IDs. A nearby speaker never owns an omission. Repeat with failed diarization and a partial final decode. Confirm B shows the warning, withholds affected claims and never inserts draft words. Record counts only. Score the omission as missing even if flagged. A missing critical fact fails 06.
- **02 and 06** — With preview speech and an empty final decode require recognition failure, unknown-bounds gap, unconfirmedSpeech and no words or speakers. A quiet no-speech control should be empty. Textless input loss must preserve the gap on failure. Verify identical nonempty gap arrays for partials.
- **01 and 10** — Compare evidence after offline reopen and replay. Delete during live and final decoding. Confirm both cleanup calls return only after the readers exit, the mic releases and B removes readings with the meeting. Check traces, reports and logs contain no readings. Report an unobserved control as UNVERIFIED.

## Mac scorer

Use the three [sample inputs](Samples/) as format examples. Keep real inputs under ignored `evidence-private/` outside shared folders. Use exactly one original revision per invocation. No network or model is needed.

```sh
swift build -c release --product meeting-score
BIN="$(swift build -c release --show-bin-path)/meeting-score"
for run in run1 run2; do
  dir="evidence-private/$run"
  "$BIN" "$dir/original.json" "$dir/trace.json" "$dir/reference.json" "$dir/score" || exit 1
done
"$BIN" --prepare DeviceKit/return-template.json evidence-private/run1 evidence-private/run2 evidence-private/return.json
```

Each new score directory receives `report.json` and `report.md`. Keep outputs immutable. The program returns a nonzero exit for invalid input or write failure. A valid report can contain failed checks.

The final command reads the two traces and score JSON files. It uses the adjacent schema to prefill a new combined return, rejects a repeated meeting or mismatched recorded builds, model identities or pipeline settings, and carries failures forward. It leaves combined passes open for the observer. Check all settings independently, especially absent digests. If either run is blocked, use the blank template and record the blocker. Complete [REPORT-TEMPLATE](REPORT-TEMPLATE.md). Attach reviewed files separately as `run1-trace.json`, `run1-score.json`, `run2-trace.json` and `run2-score.json`. Nothing is transmitted automatically.

### Observer reference JSON

- `meetingUUID` must match the app-generated UUID in both files. Use the original, unmodified Swift Codable encodings. Timestamps below are integer capture-relative milliseconds, start inclusive and end exclusive. For absolute trace marks subtract `marks.micStart` first.
- `turns` is the independent human segmentation in source order. Each row has `speaker` (single uppercase ASCII letter), `text` (actual words), `sample` (Boolean), `consequential` (array of critical `startMS` and `endMS` objects, empty if none) and `fragmentIDs`. After freezing the reference align **every** visible app fragment to the human contribution using its original Turn.id. Keep several fragments for one human turn. Use [] for missing. A short interruption gets its own row and the resumed contribution another. Include a merged app fragment on each affected row. Never omit an uncertain fragment.
- `labelMap` maps app SpeakerID raw values to letters one-to-one using clear opening evidence. Freeze once. Leave unmatched split labels unmapped. A missing person remains in the denominator. Unresolved includes overlap in human-turn scoring. Raw app unresolved and overlap fragment counts in the trace are separate.
- Set `sample` on at least 100 reference words spanning opening, middle and end across all speakers and language modes. Freeze C2 D2-v2 and optional `protectedWords` for homographs before inspection. Hypothesis uses all original words if all turns are sampled, otherwise corresponding fragment words in transcript order. Supply optional `sampleWordIDs` as the **complete** corresponding hypothesis selection when boundaries split a fragment or include extra insertions. Include every insertion within sampled spans. Never remove difficult words. A missing sample row contributes deletions.
- `captions` contains exactly ten objects with `phraseEndMS` and nullable `firstCorrectMS` observed on screen. Use null for missed. Already correct at phrase end gives zero delay. Time after Stop cannot pass. Missing observations and missing Stop marks cannot certify the check.
- WER is (S + D + I) / original sample words. Rates in JSON are fractions. Compare unrounded values. The first alphabetic weakest speaker is reported for ties. The scorer flags critical turns with attribution errors. The observer must still compare actual wording, timing, omissions and meaning for every consequential span.

## Sign-off by check

| ID | Lead | Required evidence for PASS |
|---|---|---|
| 01 | A consolidates with B | Both offline cold launches and separate privacy inspection show no network attempt, unsafe logs, sync or backup leak. |
| 02 | A | Both starts and tails complete, no duplication or unexplained gaps. Separate interruption preserves partial speech and visible interval or demonstrably continuous capture. |
| 03 | A | Per run at least 9/10 correct within 3,000 ms, including a success in the last minute. Include ten delays and missed count. |
| 04 | A | Each fixed 100+ word sample at most 15% WER, all three language modes and no translation. Record S/D/I and denominator. |
| 05 | A | Each run at least 95% of human turns overall and 90% per person, correct voice count and no swaps. Include lowest recall, missing and unresolved turns. |
| 06 | A | Every critical name, object, amount, date, denial and correction correct under the correct speaker. Missing or unclear critical evidence fails. |
| 07 | B | All main points and final decisions have valid source links. No withdrawn proposal, false approval or invention. |
| 08 | B | Exact owners, actions, deadlines, revisions, unassigned items and evidence. No false commitment. |
| 09 | A consolidates with B | Both complete runs strictly below 60,000 ms from tap through validation and rendering. Record each visible time. Maximum wins, never sum stages. |
| 10 | A consolidates with B | Both identical-input passes agree after mapping. Scoped edits, rename, undo, offline reopen and deletion pass separately. |

A per-run numeric PASS is provisional. Record independent judgement in the return report. Keep observed failures even if later edits resolve them. A failure in either run or control fails the row. Missing evidence elsewhere leaves it UNVERIFIED. Count only ten fully supported passes as 10/10. A privacy breach, recording loss, false commitment, wrong decision, owner or deadline blocks readiness regardless of score.
