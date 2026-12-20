# How well do speaker labels hold up?

In 36 scripted recordings, 3,118 of 3,526 matched words landed on the right voice after the speaker pass. That still leaves 408 matched words on the wrong or an unresolved voice, and 403 reference words that never aligned. Task ownership deserves a separate check against the source.

## Synthetic replay

The comparison uses the same frozen recognition tokens and native speaker intervals on both sides. It measures speaker assignment and acoustic refinement in isolation. Neither side received names, profiles, participant counts, expected turns or script text. Each arrow runs from the original automatic assignment to the revised pass.

| Set | Script words | Correct speaker on matched words | Turns with all matches correct | Correct acoustic midpoint |
|---|---:|---:|---:|---:|
| 16 original recordings | 2,208 | 1,623 → 1,842 / 1,927 | 129 → 167 / 199 | 170 → 185 / 199 |
| 12 additional stress recordings | 1,045 | 697 → 785 / 949 | 66 → 75 / 98 | 70 → 82 / 98 |
| 8 confirmation recordings | 676 | 450 → 491 / 650 | 40 → 46 / 63 | 44 → 47 / 63 |
| **Total** | **3,929** | **2,770 → 3,118 / 3,526** | **235 → 288 / 360** | **284 → 314 / 360** |

Aggregate matched-word accuracy rose from 78.6% to 88.4%. Twelve previously correct assignments regressed. The expected acoustic speaker count was recovered in 27 of 36 recordings, up from 24. The number of voices with text matched the script in 24 recordings, up from 23. Ten transcripts split speakers and two merged them.

The initial set includes an especially clear five-minute three-voice recording. A fresh pass through the full pipeline recovered all 937 words with their correct anonymous speakers. Other recordings have quiet speech, similar voices, interruptions, short replies or multilingual passages. Some synthetic voices and scripts recur. The confirmation group was held back during initial development and has since been used for regression tests.

## Scoring

- The word score counts correct anonymous speaker assignments among **aligned words**. Normalize both texts with Unicode NFKC and case folding, remove internal apostrophes and thousands separators, keep letters, marks and numbers, then match the longest ordered sequence of exact words. Break ties by text order alone. No translation, transliteration or number expansion is used.
- For each recording and version, map acoustic or transcript labels to reference voices one-to-one to maximize matches. Unresolved and excess labels receive no credit. Repeated phrases can align ambiguously. Missed and mistranscribed words are excluded from the speaker denominator, so the reference word count is shown too.
- Count a reference turn when at least one word aligns and all its aligned words are assigned correctly. A turn with no matched words gets no credit.
- For a separate acoustic check, sample the midpoint of every scripted turn. Require exactly one active voice and fit a separate one-to-one mapping. A midpoint can miss a boundary error. Neither test measures continuous diarization error rate.
- Compare the complete word records, including text, IDs, times and ordering. Check that each word occurs in exactly one turn, that turn IDs derive from their first word, and that overlap review flags are consistent.

## Continuous speech on public data

For the long-meeting decision, freeze the policy before running the following ten clips. The eight [Indic DiarBench recordings by Sarvam AI](https://huggingface.co/datasets/sarvamai/indic-diarbench/tree/92877bad8aab6e598167d91c6ee02aa8ca6ede09) were kannada_059, telugu_039, bengali_039, tamil_037, marathi_038, bengali_036, kannada_039 and kannada_044. The other two were [AMI](https://groups.inf.ed.ac.uk/ami/corpus/) IS1006a and ES2013a, using [headset mixes](https://huggingface.co/datasets/ggfox00000/dia-AMICorpus-all/tree/a249db53de253a3a0a864c93a51d613159dfec7c/amicorpus) with [1.6.2 manual annotations](https://groups.inf.ed.ac.uk/ami/AMICorpusAnnotations/ami_public_manual_1.6.2.zip). Credits and terms are in the [evaluation notes](Evaluation.md).

Use mono 16 kHz audio with no supplied speaker count. Map labels one-to-one to maximize credited reference time. Count simultaneous talkers individually, with zero collar around speaker changes. Use the annotated segment region for AMI. Diarization error rate (DER) is the sum of missed speech, false speech and confusion divided by reference speaker time. Pool durations before dividing. An independent one-millisecond scorer checked the interval calculation.

| Across 81 min 32 s of recordings | Earlier policy | Revised |
|---|---:|---:|
| DER, lower is better | 25.208% | 24.556% |
| Extra labels across recordings | 26 | 24 |
| Missing labels across recordings | 1 | 1 |
| Native speaker passes | 18 | 13 |
| Total CPU seconds | 772.71 | 598.83 |
| Total elapsed seconds | 856.30 | 643.87 |

Nine clips had identical labeled time spans. ES2013a improved from nine labels to seven for four speakers. IS1006a still produced twelve labels for four people. On three Indic clips a participant received no credited time, including one person who spoke for 36 seconds. The Telugu clip took an extra pass with no quality improvement. These cases are reasons to keep review tools and avoid automatically assigning every uncertain sentence to its neighbor.

## What the app does

- The automatic path uses a separate short-speech policy. For recordings of at least five minutes, try the 0.72 clustering threshold first. Check a lower threshold for small counts. Only attempt a stronger merge when the number of labels greatly exceeds the effective count derived from speaking time. Require enough surviving labels. Fixed-count runs use their own path.
- Timing, pauses, local voice comparisons and competing labels constrain boundary repairs. Acoustic comparisons use short windows and give up on weak or overlapping evidence. Remembering a voice requires a separate explicit action.
- If speech is missing, known damaged spans remain marked. Unknown gaps cannot support confident task ownership. Users can change individual turns or merge duplicate labels and undo the change.

## Long recordings with extra labels in build 32

A second opinion on selected voice samples can move individual solo intervals back to a stronger label. The app uses the original full-length timeline. Automatic recordings at least five minutes long with 7–64 labels are eligible. Up to six isolated 2.4–5 second clips per label may be checked. More than 96 proposed clips skips the entire check. CAMPPlus and ERes2Net must each find the same mutual best match, with a margin over alternatives and multiple supporting clips. The two models hear the same samples and can make correlated mistakes. The check uses no remembered names or expected headcount.

Speech boundaries and overlaps are preserved. A change that would erase a label is blocked. Fixed counts, insufficient evidence, Low Power Mode and serious or critical heat skip the optional correction. The second model is unnecessary when the first finds no pair. Rechecking between clips limits extra work if conditions change. A call already running can still finish.

| Replay set | Before | After |
|---|---:|---:|
| Five initial controls | 41.973% | 39.328% |
| Eight further controls | 30.355% | 29.427% |
| All 13, pooled by reference speaker time | 38.060% | 35.993% |

The controls were ES2003b, ES2014d, ES2013a, IS1006a and the one-hour Hindi 051 recording, then ES2006a, ES2010a, IS1001d, TS3012a, IS1009a, Bengali 036, Kannada 039 and Hindi ff 009. The test excludes TS3006d used in development, an overlapping excerpt of Hindi 051 and two joins. Some controls were used in other experiments. The rule stayed fixed for the second set. Scoring used a single mapping per recording with no boundary allowance. Overlaps count each reference voice. AMI uses the first through last annotated segment. Indic uses the whole input.

Four recordings improved and nine were unchanged. ES2014d and TS3012a accounted for most of the improvement. Of 353.825 voiced seconds reassigned, 6.168 went to a speaker absent at that time. None of the 62 participant slots lost credited duration in aggregate. This does not solve excess labels. The 63-minute join still has 26 labels, and the two-hour audio was not freshly diarized for this test.

On TS3012a the extra check took 2.55 and 9.74 seconds in two native Mac runs under different load. This excludes initial segmentation. In one word-alignment check, correct assignments rose from 1,195 to 1,325 of 1,569 exactly matched words. Injected thermal and power states bypassed the work. This verifies the policy only. A second full pass at a different analysis stride cost an extra 57.7% CPU in a separate experiment and was discarded.

## Reproducing the checks

Run the deterministic package checks from the repository root on macOS.

```sh
swift test --filter 'SpeakerAttributionTests|SpeechPipelineTests|HandoffTests'
```

The measurements used optimized Swift on Apple silicon, whisper.cpp 1.9.5 with Large v3 Turbo Q5_0, sherpa-onnx 2.0.4 and the models listed in [the setup script](setup-voice.sh). The numeric replay also requires the local audio, reference timelines, native libraries and frozen traces. This repository contains no personal recordings. Word attribution, continuous DER and remembered-name precision answer different questions. None establishes a person's identity.
