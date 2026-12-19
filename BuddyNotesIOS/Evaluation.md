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

### Code switching and quiet speech

A four-turn Hindi–English script changed two deadlines. Eight overlapping microphone mixes lost the quiet final weekday in both Automatic and Hinglish across two script variants and two ending days. They nevertheless returned a normal recognition status. Treat overlapping deadlines as unverified even if a plausible date appears. Replaying an already labelled script tests the note logic separately and cannot certify the speaker model.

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

## Device checks before release

1. On an existing installation, preserve the library and compare meeting IDs, titles, transcript counts and confirmed tasks before and after an in-place update. Confirm a manual rename and a corrected deadline survive relaunch.
2. Exercise foreground capture, minimizing, background opt-in, a real lock and unlock, interruptions and route changes. Check that the active microphone label matches the input route. Only use a glasses label when the route supports it.
3. Import speech, silence, music, a movie with audio and an invalid file. Cancel a long import. Test a complete long meeting under memory pressure while inspecting peak footprint, CPU, thermal state, energy use and time to usable notes.
4. Test the system Calendar and Reminders editors, cancellation, denied access and repeated taps on save. Check accessibility text sizes and VoiceOver. Verify offline behavior with the optional assistant disconnected.
5. Verify any connected assistant independently with a deliberately authorized test account. A functioning local search or protocol test cannot establish a working client connection.

The [device build guide](README.md) lists the public test commands. They exercise deterministic cases. Personal audio, full reference sets and private benchmark harnesses are excluded.

## Source credits

The [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/) and its [public license](https://groups.inf.ed.ac.uk/ami/corpus/license.shtml) cover meeting audio and manual references. [Indic DiarBench by Sarvam AI](https://huggingface.co/datasets/sarvamai/indic-diarbench) provides annotated Indian-language recordings. The public evaluations use [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) material with resampling to 16 kHz mono, selection of annotation spans and local text normalization as needed. No public or personal recordings are redistributed here.
