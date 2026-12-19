# Offline history benchmark

The native Mac test in `TaskPolishHistoryTests.swift` makes two fictional 40-minute meetings. Each has four speakers and 480 five-second turns with English and Hindi text. One includes 6,968 words, 506 search documents, 16 action items and three excerpts. The other has only excerpts. The saved library contains the first meeting and 40 one-minute meetings with 12 turns each. All saved files live in a temporary directory.

## Results

Milliseconds per operation, averaged across two process medians for each version. Each process used three samples per operation. Runs were sequential at low priority, in original, revised, revised, original order.

| Operation | CPU before | CPU after | Elapsed before | Elapsed after |
| --- | ---: | ---: | ---: | ---: |
| Ten pre-normalized searches over the long meeting | 73.6 | 17.2 | 77.7 | 19.6 |
| Index 40 short meetings | 226.7 | 148.6 | 271.7 | 162.4 |
| Index the long excerpt-only meeting | 217.0 | 115.7 | 252.7 | 123.9 |
| Index the long meeting with tasks | 112.4 | 110.2 | 128.1 | 120.0 |
| Validate notes after changing a speaker's display name | 415.2 | 199.4 | 443.4 | 218.9 |
| Read an unedited transcript view | 0.138 | <0.001 | 0.311 | <0.001 |
| Resolve a linked summary and redact disputed items | 0.155 | 0.015 | 0.279 | 0.015 |
| Check evidence for the three excerpts | 0.813 | 0.054 | 0.877 | 0.099 |
| Generate overview passages directly | 91.8 | 96.2 | 105.8 | 108.2 |
| Load and validate one long file | 211.6 | 217.7 | 220.6 | 237.5 |
| Load, validate and index all 41 saved files | 815.4 | 769.1 | 901.4 | 931.6 |

Repeated searches, excerpt-only indexing and display name edits showed the largest savings. Direct excerpt generation and ordinary file validation remained expensive. The full load elapsed time varied from 787 to 1,076 ms on the revised build, so these samples do not establish an overall launch speedup. This benchmark excludes recording, speech recognition, rendering and physical iPhone performance.

## Reproduction

Use the native compiler command at the top of `TaskPolishHistoryTests.swift`, then run the binary with `--profile`. For the older implementation, substitute its `MeetingHistory.swift` and add `-D HISTORY_BASELINE` to omit the assertions for the new snapshot API. Use the same `NotesTypes.swift` and `LocalBrief.swift` for both builds.

The comparison on 19 December 2026 UTC used the following SHA-256 prefixes.

| Source | Prefix |
| --- | --- |
| Original MeetingHistory.swift | `1d54b58c8fd52b8c` |
| Revised MeetingHistory.swift | `45796a9652a1da2c` |
| LocalBrief.swift frozen before parallel edits | `2579dbaecb4f54bf` |
| NotesTypes.swift | `16b3782c5e0a08ed` |

All four runs returned the same two fixture signatures and work checksum (`106611`). The signatures cover the public meeting views, names, edit flags, linked summaries, titles, previews, excerpt sources, search documents, action IDs and ordering. The tests also compare search scores against the prior scoring rules.
