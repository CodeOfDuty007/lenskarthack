# Buddy Notes evaluation

These are development measurements on an Apple silicon Mac with 16 GiB of memory. The native adapters were compiled for the host. The iPhone target is built separately for physical devices. None of these timings or memory readings is a phone battery or thermal measurement. Benchmarks use different earlier revisions to isolate changes. Only the two columns of each row form a comparison.

## Recognition

| Test | Earlier | Revised |
|---|---:|---:|
| Speaker assignment on exact matches in 36 synthetic recordings | 2,770 / 3,526 | 3,118 / 3,526 |
| Speaker error by duration on ten fresh public recordings | 25.21% | 24.56% |
| Recognition edits on five English meetings with known failure patterns | 7,022 / 9,922 | 3,069 / 9,922 |
| Edits on 18 Hindi and Hinglish passes including repeated material | 2,053 / 2,889 | 1,359 / 2,889 |

[Speaker scoring](Speaker-evaluation.md) describes the reference labels, exclusions and counterexamples. A word edit is an insertion, deletion or substitution in normalized chronological text. Simultaneous speech can be ordered differently in a transcript and its reference. A correctly transcribed word may still have the wrong owner.

- The English stress set uses AMI IS1009a, ES2006a, ES2010a, TS3012a and IS1001d. The first two informed development. This set was selected to expose decoder loops, so the gain should not be extrapolated to arbitrary meetings. Recovery re-decodes suspicious spans using original samples. Unrecoverable audio produces an incomplete transcript or failure.
- Hindi and Hinglish runs include quiet, interrupted, synthetic and public speech. The language modes share some audio. Repeated-word loops fell from four to zero. A valid timing field may still be a coarse segment estimate. In a separate three-clip mixed-language check, Hinglish had 208 edits in 861 words and only 43 of 180 Devanagari words matched exactly. Script choice, names and dates are still challenging.
- Two instrumental controls yielded no words or speakers after filtering. This small check does not establish music detection in general.
- A partial transcript remains available for correction. Missing or uncertain words should never become a confirmed commitment solely because a fluent summary can be produced.

## Long recordings

A separate continuous 35 min 10 s meeting (AMI ES2003b) compared the same recognizer in automatic mode, once with a single full-length call and once with 15-minute maximum calls. The second pass produced 1,289 edits in 5,781 reference words (22.30%), down from 1,439 (24.89%). Peak process footprint declined from 1,178 to 1,035 MiB. Both passes completed. These numbers include recognition and its temporary buffers, before speaker separation.

Shorter recordings gave mixed results. A joined 27 min 56 s pair (AMI IS1006a and ES2013a) went from 1,023 to 1,045 edits in 3,470 words. A 30-minute repeated synthetic script went from 69 to 128 edits in 5,622 words. The app keeps one continuous first pass through 30 minutes for this route. Above that duration it balances calls up to 15 minutes, prefers quieter boundaries and never uses decoded words as an explicit prompt across calls. Errors at boundaries remain possible. The speaker pass uses the original timeline. Hindi and Hinglish use a different scheduler.

### Reading before speakers are ready

I joined three four-person AMI meetings (ES2003b, IS1006a and ES2013a) in that order. A 63 min 6 s import reached the read-only transcript at 321.7 s. The full Mac run took 635.9 s including 313.1 s of speaker separation, with a peak process footprint of 1,247.5 MiB. All 7,937 decoded word IDs appeared in the final turns once, in order. Of those, 7,438 had word times, 414 shared segment bounds and 85 lacked a usable time. The recognizer made 2,436 edits on 9,251 normalized reference words.

This deliberately difficult join has 12 true participants. The 0.76 second speaker pass produced 26 labels. Under a one-to-one mapping per recording it assigned 6,184 of 7,064 exactly aligned words to the reference person. Speaker error by duration was 27.87%. Overlap contributed 421 of 526 missed speaker-seconds. A matching-word percentage excludes transcription mistakes. A smaller label count alone does not establish a better result.

### Reading during import

On the same 63-minute file the revised reader made the first 12 minutes 45 seconds available after 53.2 seconds on the Mac. The older reader waited 321.7 seconds for all the words. The new run preserved all 7,937 final words and their IDs in 204 turns. Twelve words changed timing by at most 1.21 seconds. A 125.5-second mixed Hindi and English file exposed 52.5 seconds after 3.84 seconds and completed transcription in 13.12 seconds.

This measures time to first text. The 63-minute run under concurrent load took 1,315 seconds in total. Speaker separation accounted for 983 seconds. It provides no evidence of faster end-to-end processing. The reader withholds uncertain excerpts, stops at a gap and cannot publish tasks. When another passage becomes available the user can keep reading from the same place.

### Two hours of continuous input

For a length and failure-recovery check, I joined these AMI files in order and stopped at exactly 7,200 seconds. The files were ES2003b, IS1009a, ES2010a, IS1001d, TS3012a, ES2013a, IS1006a and part of ES2006a. This reuses development speech. It does not represent a single room or a new set of speakers for testing accuracy.

An earlier revision repeated 213 tokens inside a passage near 18 min 23 s. It returned partial text and no speaker labels. The new recognizer can reread the corresponding region of audio inside the current section. The repair must fit between unambiguous word anchors. A failure in one section no longer discards every section's speaker evidence.

| On the same joined recording | Earlier | Revised |
|---|---:|---:|
| Normalized recognition edits / 16,926 reference words | 5,015 (29.63%) | 4,574 (27.02%) |
| Decoded word records | 14,509 | 14,633 |
| Speaker labels | 0 | 58 |
| Time until first readable section | — | 75.6 s |
| Wall time including speaker work | 782 s, incomplete | 1,759.9 s, complete |
| Peak process footprint | 1.37 GiB | 2.41 GiB |

The final run took 793.2 seconds to recognize the speech and 964.8 seconds to separate voices. Maximum resident memory was 1.76 GiB. All 14,633 decoded word IDs occurred exactly once in order across 465 turns. There were no reported gaps. 374 words had no usable timestamp. Normalization splits some word records, giving 14,663 tokens for scoring. A separate replay passed through the native notes and save path, with three source-linked excerpts. The deterministic extraction also proposed 12 tasks, many of them narration during an exercise. This exposed false positives that short task scripts missed. The 58 anonymous labels show substantial fragmentation. A completion flag cannot establish the correct number of people, task ownership or transcription accuracy. A phone under memory pressure may still terminate the process.

### Why long meetings keep a single speaker timeline

I tried two equal parts with 120 seconds of shared audio and matched labels between them using time and independent voice samples. The table shows raw error by speaker time using the [same scoring convention](Speaker-evaluation.md), before any adjustment of word boundaries.

| AMI recording | Whole | Split, time only | Split, time and voice |
|---|---:|---:|---:|
| ES2003b | 17.128% | 32.739% | 17.159% |
| TS3006d | 49.052% | 67.134% | 67.134% |
| ES2014d | 45.299% | 59.502% | 59.502% |

Independent clustering can split a person's speech within each part, before the join even starts. The app retains the single timeline. The sectioned reader only changes how soon text can be read.

### Language at the opening of a recording

An AMI IS1001d introduction included French before the English conversation. Automatic recognition produced 630 edits on 1,626 normalized reference words. Checking later language evidence and splitting near a quiet point reduced that to 495. A 15-minute window starting roughly seven seconds later and continuing into TS3012a improved from 937 to 550 edits on 2,029 words. These windows share speech and informed the change. They are not independent accuracy estimates. The first 45 seconds of the second window still had 44 edits on 50 words.

In automatic mode only, a section of at least five minutes can trigger an extra check. A confident first choice ends the check. A change needs agreement in two later windows and either a different language or a near tie at the start. This does not identify every language switch. Replaying the explicit Hindi and Hinglish controls retained all 295 and 297 words respectively after trimming decoder whitespace.

### Code switching and quiet speech

A four-turn Hindi–English script changed two deadlines. Eight overlapping microphone mixes lost the quiet final weekday in both Automatic and Hinglish across two script variants and two ending days. They nevertheless returned a normal recognition status. Treat overlapping deadlines as unverified even if a plausible date appears. Replaying an already labelled script tests the note logic separately and cannot certify the speaker model.

### Opening an existing library

A synthetic library contains 60 meetings, 196,145 words and 607 active tasks. With the new validation and excerpt cache, the Mac test compared the original full reconstruction with three scans. All 13,289 searchable entries, actions, suggestions, excerpts, evidence IDs, titles and ordering matched on each pass. The cache used 19,034 bytes. The full document check took 12.00 seconds on its first pass. On two repeat scans it took 0.42 and 0.37 seconds, including comparison with the original results. These are isolated index measurements.

A separate fresh-process app test with an older rules version took 20.30 seconds on the first full migration. The first meeting appeared after 1.03 seconds. Three subsequent fresh processes took 1.08, 1.38 and 1.04 seconds for all 60 meetings and showed the first meeting in 0.18–0.33 seconds. The earlier library numbers below used a different revision of the rules. A first migration and opening an already checked library measure different work.

The cache keeps a digest of the exact saved bytes and numeric positions in those bytes. Complete, unchanged records are eligible only after an independent semantic check. A change to the file, system, locale, build or extraction rules forces fresh validation. The reader rechecks the record structure, sources and review flags on every load. Protected storage may discard the cache. A missing, malformed or inconsistent cache must never lose a meeting. Tests cover cache corruption, cancellation, deletion, changed evidence of the same byte length and unavailable cache storage.

### Recording and actions

A 7,200-update synthetic replay of the paragraph renderer preserved the same output. Comparing settled UTF-8 bytes directly reduced English CPU time from 1.54 to 0.10 seconds and mixed Hindi and English from 3.86 to 0.14 seconds on the test Mac. This narrowly measures layout preparation. It excludes microphone, inference and display costs. Energy use on a device is unmeasured.

Native tests cover time corrections, equivalent clock forms, timezone conflicts, cancellation, negation, repeated work, unassigned questions and evidence after reopening. The action script runs on fictional tasks and temporary stores. It cannot demonstrate a real calendar save or third-party account connection.

## Computation

| Workload | Earlier | Revised |
|---|---:|---:|
| Two hours of accelerated 16 kHz audio capture, peak resident MiB | 989.6 | 456.2 |
| One hour of accelerated capture, peak resident MiB | 501.4 | 236.0 |
| One hour of caption assembly, CPU seconds | 24.1 | 0.50 |
| Speech with pauses, preview inference calls | 21 | 16 |
| Speaker pass, 81 min 32 s of public audio, CPU seconds | 772.7 | 598.8 |
| Library with 60 generated meetings, complete load seconds | 23.85 | 15.44 |
| Same library, first progressive batch seconds | 1.18 | 0.91 |
| Edit or undo in a 480-turn meeting, median main-thread ms | 134.9 | 13.5 |
| Rename in a 480-turn meeting, median main-thread ms | 78.3 | 11.3 |
| 18,000-word draft comparison, process footprint MiB | 318.49 | 11.05 |
| Same comparison, CPU seconds | 2.977 | 0.917 |

The edit timings use eight samples per category per revision on synthetic meetings. Source edits are written before returning. The notes and tasks finish separately. In the paired long text test, all 3,358 disputes kept their word IDs, readings, classifications and review windows. This isolates reconciliation from voice models and audio. The production aligner also passed 37,020 differential cases against an independent reference, including deliberately restricted working space.

Two accelerated host tests sent 62 seconds of audio each, with one minute spent browsing the library. The decoder ran once before minimizing and once after restoration. Each final pass received exactly 992,000 frames. The Swift tests also check that dates heard only in the hidden period do not generate false disagreements and that actual corrections on either side still appear for review.

Capture tests feed samples in memory. They exclude real-time microphone work, the recognizer and the speaker models. A two-hour limit on decoded samples does not guarantee that a two-hour meeting will finish on every phone. The library comparison alternates run order on the same 196,145 words. It measures loading and presentation preparation, excluding UI drawing.

Some improvements cost memory. The ten-recording speaker pass had a higher maximum resident set (about 360 to 455 MiB) and a lower maximum macOS footprint (460 to 435 MiB). Complete library loading increased mean resident memory by around 1 MiB. Two-thread trials sometimes shortened elapsed time but consistently increased retired instructions. The native speaker stages keep one thread each. Neither CPU time nor instructions directly measure battery drain.

## Notes and tasks in build 29

### Summary selection

I used AMI’s manual transcripts, speaker turns and links from human abstracts to source turns. The development set had 102 meetings. A separate set had 35 meetings in nine other series, with 16,034 turns. I froze the excerpt ranking before opening the separate set. Each meeting contributed its first three excerpts. A match means the excerpt cited a turn linked to at least one human abstract sentence. It can still highlight the wrong words within that turn.

| Selection check | Build 28 | Build 29 |
|---|---:|---:|
| Development excerpts with a matched source | 170 / 306 | 217 / 306 |
| Development abstract sentences reached | 160 / 834 | 210 / 834 |
| Reserved excerpts with a matched source | 62 / 105 | 73 / 105 |
| Reserved abstract sentences reached | 59 / 313 | 77 / 313 |

This measures source selection using manual transcripts. Real speech adds recognition and speaker errors. The score does not establish that a summary is complete or that its wording is correct.

On the 35 meetings, active task candidates fell from 176 to 96. Six candidates in each version overlapped turns linked to 10 of 71 human action references. The first revision lost one of those six. I adjusted the condition check after seeing that error, so the task result is a follow-up test. Many human action references describe work assigned to roles or groups. A loose acceptance rule recovered one assignment on the development set and created wrong owners in controlled tests. It remains out. The app offers a personal follow-up on any saved line instead.

Hindi and Hinglish checks used 621 written examples. They included 445 development cases (444 unique), another 156 cases combining languages and phrasing, and 20 targeted controls. The new rules matched the intended task, owner, date handling and source in 119 of 119 development positives, up from 77. They left all 21 ambiguous dates for review. False confirmations in the 271 negative examples fell from 118 to zero. The additional set kept all 12 intended tasks and confirmed none of its 144 negatives. These examples informed rule development. Spoken recognition, especially overlapping corrections, can produce very different results.

### Interrupted recording

I fed the native session engine 16 kHz synthetic audio on an accelerated two-hour timeline. The finalizer checked each sample and gap against a known sequence and returned a scripted response. Each row shows medians across three runs per version. The interruption tests included a second gap of one sample. The normal and interrupted runs each covered 115,200,000 frames.

| Input | Previous peak RSS | New peak RSS | Previous Stop | New Stop |
|---|---:|---:|---:|---:|
| About 65 seconds missing near the start | 914.06 MiB | 450.22 MiB | 156.15 ms | 46.62 ms |
| About 62 seconds missing near the end | 882.48 MiB | 450.20 MiB | 69.88 ms | 0.87 ms |
| No interruption | 450.22 MiB | 450.20 MiB | 0.15 ms | 0.13 ms |
| 25-minute file import handoff | 97.59 MiB | 97.58 MiB | 0.07 ms | 0.07 ms |

After a long interruption, the app keeps real frames together in its existing reservation. At Stop it restores the silent spans backwards in the same storage. A denied reservation still uses a higher-memory fallback. Stop measures the handoff inside the engine. The table excludes the microphone driver, recognition, speaker models, notes and the interface. The full two-hour test above still reached 2.41 GiB.

A separate synthetic hour of quiet meter activity produced zero animation changes after the initial value, down from 3,599. Speech-only changes stayed at 3,599. Mixing 20 seconds of speech with 10 seconds of quiet reduced changes to 2,519. Measured amplitude and the spoken value stayed available. These counts cannot predict iPhone battery life.

### Personal follow-ups and responsiveness

The user can write a task while reviewing a transcript or suggestion. A personal task gets its own stable identity. Local search, completion and system editor receipts use it. Changing an owner or regenerating notes cannot turn it into a spoken assignment. It stays outside the shared meeting action list.

In a native Mac replay with a 1,250-turn synthetic transcript, a 4 ms timer measured the longest extra wait on the main thread during eight saves per implementation. The worst wait fell from 22.5 to 2.2 ms after moving file checks and encoding to a worker. The total time per save stayed around 20 ms. An intervening edit or deletion invalidates a pending write. The tests cover two windows, status isolation, search, calendar dates, partial meetings, regenerated notes, failed writes and relaunch. The live Calendar and Reminders editors still need hardware verification.

### A faster speaker experiment

I tested a wider analysis stride on three additional AMI meetings totaling about 37 minutes. Pooled speaker error fell from 29.10% to 24.51% and CPU time from 482 to 278 seconds. On IS1000b, however, error rose from 20.94% to 29.57% and one participant’s recall fell from 85.2% to 55.6%. The released setting keeps the 0.25 window shift. The 0.40 experimental setting could make quiet participants disappear.

## Capture and review in build 30

| Mac test | Earlier | Revised |
|---|---:|---:|
| Stop while a shared preview is still returning, median peak footprint | 1,396 MiB | 772 MiB |
| Live caption edits on 12 reserved clips, 1,062 reference words | 345 | 287 |
| Map 18,000 words to 1,440 speaker intervals, median | 63 ms | 26 ms |
| Prepare and verify local notes for 1,250 fictional turns, median | 1,817 ms | 332 ms |
| Reopen and index the same size meeting after a scan, median | 254 ms | 30 ms |
| Longest main thread delay during local question preparation, 60 fictional meetings | 2,177 ms | 4.3 ms |

### What the measurements include

- **Stopping a recording.** For three runs per version I suspended a real Turbo preview just after decoding, hid the preview, then finalized the same 18-second clip. This forces an overlap in a mode that shares the preview and final model. The older path loaded two instances. The revised path loaded one. All six final outputs matched across 47 timed word records. The result describes this race. It does not predict typical recording memory.
- **Live captions.** The comparison replays identical rolling Base recognition results. It scores the last preview before Stop. Four AMI excerpts and eight scripted clips were held aside while changing the alignment. Substitutions went from 96 to 92, insertions from 212 to 153 and deletions from 37 to 42. Eleven clips improved on total edits and one tied. Across all 30 clips, edits fell from 845 to 679 over 2,523 reference words. The revised preview may wait one refresh before displaying an unusually dense repetition. The full recording still goes to the final recognizer.
- **Speaker labels.** A cursor skips intervals that end before the next word. Unsorted data keeps the general path. Six timings per version cover word assignment only, after voice analysis. A separate 20,000-case comparison matched the prior turns, including ties, gaps and overlapping voices.
- **Local notes and search.** Four runs per input used a deterministic transcript with no generated prose. Results matched on 18, 120, 480 and 1,250 turns. Reopening used four alternating pairs with and without the validated excerpt positions. Exact file bytes and extraction version still gate reuse. Tests cover same-length speaker edits, corrupt receipts, interrupted reads and deletion.
- **Questions.** Two runs per version ranked 3,840 rows and selected the same 44,999 bytes of evidence. Mean wall time went from 2.12 to 1.60 seconds. A main-thread timer measured the largest added wait while the work ran. These runs used in-memory meetings and deterministic statuses, excluding disk, sign-in, network, cloud inference and rendering. Separate tests cover cancellation and stale task or transcript edits.

A clock with an explicit time zone or an alternative time now needs review, including a short qualifier split into the next turn. A date in a title like “Friday’s report” does not override an actual deadline. None of the Mac measurements establishes phone battery life or thermal performance.

## Finding a quote, timing and recovery in build 31

**The last line of a mixed-language recording.** A decoder segment on a short Hinglish recording could extend well beyond the actual audio. On two clear scripted clips, the original retry returned a partial result of 38 words and lost the speaker labels. For this error the retry can now split around a measured quiet interval, retaining at least four seconds of audio on each side. There is no extra retry per sample. Cancellation and setup failures still propagate.

Of 22 paired native recognition checks, 20 gave identical words, timings and completion status. Both affected clips completed with 43 word records. A separate full run with two synthetic voices produced four alternating turns in each of eight clips. The last weekday was heard in the two repaired clips, with imperfect spelling. **All four overlapping examples still lost the last weekday.** Alternating labels and completion do not establish word accuracy. A proposed extra reduction in quiet-room caption calls also dropped a day-change warning at Stop and was discarded.

**What the app can miss.** In a separate experiment on the AMI development material, 102 transcripts contained 44,785 turns and 185 human action references with source links. Confirmed candidates overlapped the sources of 20 references, and the review list reached four more. This is a source overlap check, not a semantic or ownership score. It uses a different partition from the 71-reference test above. Two proposed rules for indirect requests found extra examples in the first 70 meetings, none in the 32 reserved meetings. Even the narrower rule proposed work on 12 of 18 hypothetical or withdrawn examples. Neither rule ships. A user can now search for the original quote and write a linked personal follow-up from Tasks.

**Time and stale edits.** Native Foundation checks sampled 444 zone identifiers over 2020–2033. The updated resolver rejected 5,988 repeated local minutes, including 113 previously accepted, and 1,999 missing minutes. It accepted all 8,434 ordinary and adjacent controls, recovering 31 missed cases. Renaming preserved all 18 previously stored exact deadlines in an edit test. A second test replayed 24 old system-editor callbacks across six stale states. Previously 18 could proceed. Now all are blocked, with current tasks and date search still usable. These checks used controlled fixtures. The system editors and actual calendar writes require a physical device.

**Resuming captions.** A returning preview consults the current power and thermal setting immediately. A native replay matched 276 snapshots and all 248 decoding calls while retaining the complete audio. This checks scheduling, not energy consumption.

## Hearing a missing passage and finding its source in build 32

**When speech gets stretched.** A final read can spread a few tokens over many seconds of active speech without repeating a phrase. In Automatic and English, Buddy can reread a 12–30 second stretch with at least four consecutive words lasting 1.2 seconds each. It checks for sustained, varying energy and includes up to 5.4 seconds of surrounding audio per side. Each processing section allows one retry per full five minutes, with a minimum budget of one. A read that finds no match still uses its budget.

A replacement requires a unique four-word match on both sides, aligned times, strong decoding evidence and no new loop. At least four fifths of the restored words need individual timings. Words recovered this way are flagged for review. They cannot by themselves support a confirmed task. An inconclusive read preserves the original. This is a local repair to the final transcript. It does not change the live decoder.

| Controlled test on Mac | Earlier | With the check |
|---|---:|---:|
| Whole-call trace of the repeated 30-minute script, 5,622 reference words | 69 edits | 7 edits |
| Divided trace of the same script | 128 edits | 4 edits |
| 20 deliberately damaged examples, 2,846 reference words | 1,035 edits | 777 edits |
| 14 further deliberately damaged examples, 1,103 reference words | 665 edits | 360 edits |

The first two rows reuse the same audio and the earlier captured first reads. The local model decoded one and two short windows respectively. The last two rows replace about 14 seconds of recognized words with four artificially stretched fillers while keeping the original audio. Seven of the first 20 and eight of the other 14 improved. All other examples and all 34 intact controls stayed unchanged. These are recovery tests on selected material. Clips can share phrases. They cannot establish the prevalence of gaps, or general word error rates. In a separate replay six original AMI traces were unchanged and a proposed retry on a joined two-hour trace made no replacement.

**Choosing the title.** The title can skip greetings, introductions and weak opening lines to reach a later subject. In 240 scripted lookups, the title itself matched 139 queries, up from 93. There were 48 new matches and two lost ones. The transcript remains searchable. Two of 204 AMI titles changed. A source label can now show the original speaker, a time if present and a wording warning in the personal task editor. Searching 1,250 turns for 12 terms returned the same row identities and times after indexing the source second once per turn. The median total CPU time changed from 49.60 to 48.14 ms over three runs. This small difference can vary with load.

**Canceling an import.** A file can finish decoding just as the user cancels. A controlled native replay suspended two points between decoding and publication. The canceled file now returns to the library without publishing its transcript or saving a new meeting. A successful import still requires the matching meeting identity.

The [speaker checks](Speaker-evaluation.md) give the separate results for reassignment on long recordings.

## Guarding recovery and editing a task in build 33

**A short loop with no usable gap.** Some decoder failures contain dozens of repeated words between two correctly timed phrases less than 600 ms apart. Automatic and English can now check up to eight seconds of context on either side. The original loop must already have failed the repetition tests. A fresh read must put two unique four-word phrases next to each other with compatible word times. A duplicate boundary word can be removed only if both sides still match. The words at the join need review. The local budget allows one check per full five minutes in each processing section, with a minimum of one. An inconclusive check leaves the failure unresolved.

On one native Mac trace, 114 repeated tokens appeared between anchors 330 ms apart. A 16.33-second reread took 1.08 seconds. It removed the loop and a duplicated boundary word, leaving 1,466 of 1,581 words in the affected section. This tests an isolated defect. It does not establish the accuracy of the other words.

**When the first read fails without a location.** A partial transcript without reliable gap boundaries cannot safely use the speaker timeline. For a 1–30 minute Automatic or English recording with at least 24 timed words, the app can try one independent reading in two or three sections of at most ten minutes. It uses the original audio and stops on the first unrecoverable section. The check skips serious thermal pressure. A clean first pass avoids this additional work.

Each matched word needs the same two neighbors, a compatible start time within three seconds and an unused occurrence in the first read. At least 70% of the longer word count must match. Each 30-second interval with at least ten usable original words needs some support. Disagreements and the edges of deletions stay marked for review. Failure to corroborate the new reading preserves the initial partial result. These checks can still miss an omission or an error common to both decodes.

A 23-minute recording intermittently produced 4,197 words, no speaker attribution and no notes. A later full import also triggered recovery. Its cause is unconfirmed. In a controlled replay with the same incomplete result as input, the three fresh sections produced 4,248 words. The comparison marked 533 words for wording review. Speaker processing yielded six anonymous labels across 100 turns. The combined recovery pass added 183 seconds on the Mac, including 115 seconds for speaker separation. Neither the number of real participants nor the transcript accuracy was independently labeled. The device cost is unknown.

**Stopping work.** Whisper now checks cancellation before entering the next encoder call. In four paired native Mac runs with a cancellation at the first progress callback, median time to return fell from 634 ms to 0.041 ms. This result covers one particular cancellation point. Speaker separation can still finish an in-flight native call.

**Task evidence.** A draft started from a transcript can show the surrounding conversation and change its source without discarding the entered title or date. The picker requires the same meeting and revision. Saved tasks and suggestions keep their own edit rules.

Two proposals were rejected. Ranking up to three extra quotes per meeting selected 42 lines across 35 AMI transcripts. Five lines intersected the sources of ten of 71 human action references. The rule also highlighted a withdrawn plan in a separate multilingual exercise. A second proposal would have cleared overlap warnings on apparently isolated sentences. Alternate AMI decodes exposed incorrect speaker assignments. In scripted examples, separating a quote from its setup promoted a practice sentence to an assigned task. Both failures are reasons to keep the surrounding conversation available.

## Short recordings and longer gaps in build 34

**Opening a short recording.** The first screen favors substantive notes, a linked excerpt or an actionable review suggestion. If a task suggestion is the entire recording, the sentence appears once, alongside a link to its source. A recording without enough material for notes opens directly to its transcript. The app can display 6–32 very short, mostly unassigned turns as continuous text, keeping each word in order. **Show all turns** restores the timeline. Overlap, gaps, edits, named voices and selected sources keep the normal timeline. The reading never changes a stored speaker, evidence link or task.

A native Mac check opened 12 copies of older records twice. Eleven were complete and one was partial. Seven older records with unavailable summaries displayed either linked excerpts (five) or a single verbatim task suggestion requiring review (two). One other recording with 14 fragments opened on the continuous transcript. All 12 input files stayed identical. This exercise measured presentation of saved evidence. No newly generated summaries were counted here.

**Sparse speech.** Automatic and English can check a suspicious run of four to nine timed words spanning more than 30 and at most 45 seconds. One untimed word may also separate two clusters of two or three stretched words over 18–45 seconds. A check requires varying energy in the audio and enough context on each side. Each reread stays within its processing section and lasts at most 59 seconds including context. It shares the existing budget of one attempt per full five minutes in that section, with a minimum of one. The additional read skips Low Power Mode and serious thermal pressure on iPhone.

Replacing speech still requires unique matching four-word phrases on both sides, compatible clocks and strong word confidence. A failed or skipped extended read marks the suspect words for review and keeps the original text and timestamps. A successful read marks the new words for review as well. No automatic action should depend on unresolved wording.

For a controlled comparison I kept the same audio and removed words in four places per AMI transcript. The artificial errors are larger than usual so that a short sequence of words would span much of a decoder window. The earlier and revised readers saw exactly the same damaged transcript. The second set was held back until the revised rule was fixed.

| AMI inputs | Reference words | Word edits with previous check | Word edits with extended check | Change in word count |
| --- | ---: | ---: | ---: | ---: |
| ES2003b, ES2006a, IS1009a | 10,605 | 3,686 | 3,476 | +207 |
| ES2010a, IS1001d, TS3012a | 5,098 | 2,224 | 2,168 | +53 |

ES2003b and IS1001d improved. The other four kept their wording. In the intact controls all six retained the same words and 4,508 total word edits. This is a recovery test on specific timing failures. It cannot establish a reduction of 266 errors in ordinary use.

On a separate natural 7.5-minute input, the first read assigned just six words to 33.62 seconds of varying audio. A 53.62-second check took 2.36 seconds on the Mac. A weak join prevented replacement. Replaying those tokens with the original audio through the speaker and review stages preserved all 1,320 words, IDs and timings, and isolated just the six suspect words in a turn marked for a wording check. The correct words for that passage remain unknown.

**Full import.** A separate fresh run of the 23-minute example from build 33 triggered the independent recovery step without fault injection. On Mac the full pipeline took 333 seconds including about 223 for recognition and 109 for speakers. It returned 4,251 words across 100 turns and six anonymous speaker labels. Counts varied across reads of this audio. A full run with no independent reference cannot confirm the words or labels.

**Notes.** A mixed set of 16 native Mac replays included personal speech, a manually prepared passage, synthetic English and Hindi exchanges and longer stress inputs. All 16 completed the local notes path. In the final run, 13 also returned an overview accepted by the source checks. This varies across model runs. Passing those checks does not prove that the overview captured the main decision.

## When a short reread fails in build 35

Two fresh reads of the same audio stretched six words across 33.62 seconds in one case and 23.70 seconds in the other. The second run used the existing short-window path. That path could keep all six words without warning on a failed retry. A third pass produced much denser text, illustrating how much the decoder can vary between runs. No manual reference is available for this audio.

**The change.** In the existing short-window check, a passage is especially suspect if it spans at least 18 seconds, averages 2.5 seconds or more per word and has one word lasting at least six seconds. The audio must also have enough energy and variation. If a replacement cannot be verified, these words need review. The timing check can still flag them after an unrelated decoder loop has been removed or the section’s reread budget is gone. Neither situation starts a new model call. Pauses and stationary signals have separate controls.

**Controlled replay.** I kept the PCM, timings and 25 previously recorded model responses for 39 inputs, including repeated versions of some recordings and deliberately damaged transcripts. All 39 kept the same words and times. The updated reader requested the same 25 views of the audio, with no additional requests. Five inputs gained 35 word warnings in total. The other 34 stayed identical. The five include multiple versions of the same failure. In AMI IS1009a four suspect words covered 22.22 seconds with no word starts in the human reference. Noise can trigger a warning even without speech.

**Natural timing variants.** With an inconclusive reread forced on the two sparse variants, each returned six flagged words. The denser variant made no extra request. Replaying the 1,345-word variant through the speaker pipeline preserved each word, identifier and time. The six affected words shared a 49-word overlapping turn with incomplete word-level timing and no sentence boundary. The app flags that whole turn for review so it keeps the context together. These cases measure the warning policy. A fresh decode can produce different words and clocks, and an unflagged passage can still be wrong. No additional automatic task or speaker attribution was inferred by this policy.

## Device checks before release

1. On an existing installation, preserve the library and compare meeting IDs, titles, transcript counts and confirmed tasks before and after an in-place update. Confirm a manual rename and a corrected deadline survive relaunch.
2. Exercise foreground capture, minimizing, background opt-in, a real lock and unlock, interruptions and route changes. Check that the active microphone label matches the input route. Only use a glasses label when the route supports it.
3. Import speech, silence, music, a movie with audio and an invalid file. Cancel a long import. Test a complete long meeting under memory pressure while inspecting peak footprint, CPU, thermal state, energy use and time to usable notes.
4. Test the system Calendar and Reminders editors, cancellation, denied access and repeated taps on save. Check accessibility text sizes and VoiceOver. Verify offline behavior with the optional assistant disconnected.
5. Verify any connected assistant independently with a deliberately authorized test account. A functioning local search or protocol test cannot establish a working client connection.

The [device build guide](README.md) lists the public test commands. They exercise deterministic cases. Personal audio, full reference sets and private benchmark harnesses are excluded.

## Source credits

The [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/) and its [public license](https://groups.inf.ed.ac.uk/ami/corpus/license.shtml) cover meeting audio and manual references. [Indic DiarBench by Sarvam AI](https://huggingface.co/datasets/sarvamai/indic-diarbench) provides annotated Indian-language recordings. The public evaluations use [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) material with resampling to 16 kHz mono, selection of annotation spans and local text normalization as needed. No public or personal recordings are redistributed here.
