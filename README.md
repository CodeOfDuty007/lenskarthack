# Buddy Notes

Buddy Notes captures in-person meetings on iPhone. It turns speech into a searchable transcript, notes and follow-ups that link back to the words behind them. Recording, imports, speaker separation, local notes and search work on the phone. An optional connected assistant can use the meeting library with permission.

## Start here

- [Build the iPhone app](BuddyNotesIOS/README.md) covers signed device builds, local assets and checks.
- [Evaluation and limits](BuddyNotesIOS/Evaluation.md) separates Mac tests from device behavior.
- [Speaker tests](BuddyNotesIOS/Speaker-evaluation.md) explains the word and timing measurements.
- [Optional MCP connector](BuddyConnector/README.md) covers desktop and remote clients. The app starts without a server.

## Source map

| Path | Responsibility |
| --- | --- |
| [BuddyNotesIOS](BuddyNotesIOS) | iPhone host, recording controls, import, local voice memory, task status and Apple editors |
| [MeetingProduct](MeetingProduct) | Meeting library, SwiftUI screens, search, review history and notes with source references |
| [Sources](Sources) | Swift package with session lifecycle, local native speech engines, word timing and speaker attribution |
| [Tests](Tests) | Speech, recording, lifecycle and alignment tests |
| [BuddyConnector](BuddyConnector) | Optional server and tools for searching a library and updating task status |

## Speech integration background

The original component handoff remains in [STATUS](STATUS.md), [DeviceKit](DeviceKit/README.md), [INTEGRATION](INTEGRATION.md), [OWNERSHIP](OWNERSHIP.md) and [ACTIONSYNC](ACTIONSYNC.md). These documents describe earlier milestones. Use the iPhone build guide above for the joined app.
