# Buddy Notes

![A speech waveform resolves into speaker turns and a follow-up linked to its source](docs/meeting.svg)

Record a conversation on iPhone, search the transcript and turn a quote into a task. Each follow-up keeps a link to the words behind it, so a teammate can check what was agreed and when it changed.

[Build for iPhone](BuddyNotesIOS/README.md) · [Device evaluation](BuddyNotesIOS/Evaluation.md) · [Speaker evaluation](BuddyNotesIOS/Speaker-evaluation.md) · [Optional connector](BuddyConnector/README.md)

## Try one meeting

1. With everyone’s consent, record two people agreeing on a task and then changing its deadline. A short fictional example works well.
2. Stop the recording and let the phone finish saving. Check the speaker labels and correct any misattributed turns.
3. Choose **Make task** on the corrected line. Open the saved task's source to confirm you can get back to the conversation.

Recording, file import, speech recognition, speaker labels, notes and search can run on the phone. Review overlapping speech, names and dates before relying on them. **Ask Buddy** and the optional MCP connector have separate network and data-sharing requirements.

## Two ways to get started

**Test the speech package on a Mac** with the Swift toolchain and Xcode or Command Line Tools.

```sh
bash scripts/test.sh
```

These tests exercise the session lifecycle, text alignment and speaker attribution. The [evaluation notes](BuddyNotesIOS/Evaluation.md) explain what still needs a physical phone.

**Build the iPhone app** using the [device guide](BuddyNotesIOS/README.md). Check the required iOS and Xcode versions, signing and available disk space first. The setup downloads model assets and native dependencies.

```sh
bash BuddyNotesIOS/setup-voice.sh
open BuddyNotesIOS/VisionProbe.xcodeproj
```

Select the **VisionProbe** scheme in Xcode. The installed app is called **Buddy Notes**.

## Source map

| Component | Responsibility |
| --- | --- |
| [BuddyNotesIOS](BuddyNotesIOS/) | iPhone host, recording controls, imports, local voice memory and task status |
| [MeetingProduct](MeetingProduct/) | Meeting library, search, review history and source-linked notes |
| [Sources](Sources/) | Session lifecycle, local speech engines, word timing and speaker attribution |
| [Tests](Tests/) | Recording, lifecycle, alignment and integration checks |
| [BuddyConnector](BuddyConnector/) | Optional tools for searching a library and updating tasks |

<details>
<summary>Earlier component handoffs</summary>

[Status](STATUS.md) · [Device setup](DeviceKit/README.md) · [Integration](INTEGRATION.md) · [Ownership](OWNERSHIP.md) · [ActionSync](ACTIONSYNC.md) · [Backend](backend/README.md)

These documents cover earlier milestones. Follow the current [iPhone guide](BuddyNotesIOS/README.md) for the integrated build.

</details>
