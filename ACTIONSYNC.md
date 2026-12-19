# ActionSync: offline action checklist with sync (test guide for the phone machine)

**What it does.** After a meeting, the decisions, tasks and open items from teammate B's saved notes become a checklist on the phone. Everything works in Airplane Mode:
- Ticking, editing and confirming items happen on the phone.
- Reminders are written into Apple Reminders through EventKit, and a calendar event is added when a time was said.

When the phone is online, a local outbox pushes confirmed items to **AWS** (DynamoDB behind an authenticated API) and to **Notion**.

**What never leaves the phone:** transcript text, audio, voice embeddings and speaker IDs. Only the item text, owner, due date, done state, meeting title and meeting date are sent. Items marked "Needs review" (an unclear owner or date) are never sent until you confirm them.

**State:** all of this is unit-tested on macOS (Swift and Lambda tests). The iOS files are **COMPILE-UNVERIFIED**, because the build machine had no Xcode. Nothing has run on a phone or in AWS yet.

## Where the code is
| Part | Path |
|---|---|
| Core (import, due-date parsing, store, outbox, payloads), built and tested on Mac | `Sources/ActionSync/` |
| iOS connectors and UI (EventKit, Notion, AWS, connectivity, background flush, Keychain, checklist screen) | `Sources/ActionSyncIOS/` |
| Tests | `Tests/ActionSyncTests/`, `backend/test_upsert.py` |
| AWS stack (CloudFormation, Lambda, deploy script, curl check) | `backend/` (read `backend/README.md`) |

B's `MeetingProduct/` is not modified. The checklist reads B's saved meeting files (`Application Support/BuddyMeetings/*.json`) read-only.

## Run everything on the phone machine (in order)

### 1. Unit tests
```sh
scripts/test.sh                      # Swift: all suites including ActionSyncTests
(cd backend && python3 -B -m unittest -v)
```

### 2. Deploy AWS
Follow `backend/README.md`. In short: AWS CLI v2 signed in, then
```sh
cd backend && export AWS_REGION=us-east-1 && ./deploy.sh checklist-test
```
Then run the README's `curl` check: get a Cognito token, post one fictional item, read it with `aws dynamodb get-item`, and replay the same request to confirm it is not duplicated. Keep the outputs `ApiBase`, `UserPoolId`, `ClientId` and `Region` for step 4. Never paste keys or passwords into files, chat or the report.

### 3. Notion
1. In Notion, create a database with these properties: **Name** (title), **Done** (checkbox), **Due** (date), **Owner** (text), **Meeting** (text), **Kind** (select), **Source** (text).
2. Create a personal access token with access to that database.
3. Copy the database's data source ID.

The app stores the token and the ID in the iPhone Keychain from the settings screen. They never go in code. The connector checks the database properties on first use and names any that are missing.

### 4. Add to the iPhone app (Xcode)
1. Add the package products `ActionSync` and `ActionSyncIOS` to the app target, next to the speech products (see `INTEGRATION.md` and `Integration/README.md`).
2. Add these Info.plist keys:
   - `NSRemindersFullAccessUsageDescription`
   - `NSCalendarsFullAccessUsageDescription`
   - `BGTaskSchedulerPermittedIdentifiers`, containing the identifier passed to `BackgroundFlush`
   - `UIBackgroundModes`, containing `fetch`
3. Wire the app:
   - Build `ChecklistStore` and `ChecklistImporter`, pointed at B's meetings folder.
   - Build `Outbox` and `OutboxWorker` with three destinations: `EventKitDestination`, `NotionDestination`, and `AWSDestination(apiBase:tokenProvider:)` using the Cognito sign-in helper with the outputs from step 2.
   - Start `ConnectivityMonitor` and register `BackgroundFlush` at launch.
   - Show `ChecklistView`. B can link to it from their screen.
4. Build to the iPhone. Report any compile errors first; these files have never been compiled for iOS.

### 5. Phone checks (fictional meeting only)
1. **Airplane Mode** (Wi-Fi and Bluetooth off). Record the worksheet's case D, stop, and let B's notes finish.
2. Open the checklist. You should see:
   - Kabir: vendor quote, due Monday.
   - Meera: cost-sheet review, Thursday 10 am.
   - Signage: open, with no owner and no date.
   - The kiosk is not listed as an action.
   - Anything with an unclear owner or date sits under "Needs review".
3. Still offline: confirm items and tick one. They should appear in **Apple Reminders** in the "Meeting actions" list, plus a calendar event for the 10 am item, before any network is available.
4. **Go online.** Within one flush, the items should appear in **DynamoDB** (`aws dynamodb scan --table-name meeting-actions`, fictional data only) and as **Notion pages**. Tick another item and check that it updates in both. Items still under "Needs review" must not appear.
5. **Kill the app while offline** with pending items, go online, reopen it, and confirm the queue flushed. Leave the app in the background for a while, then check whether the background flush ran.
6. **Delete the meeting.** Its reminders should be removed, its Notion pages archived, and its DynamoDB rows marked deleted.

### 6. Report back
Add an **ActionSync** section to `DeviceKit/REPORT-TEMPLATE.md` with:
- compile errors, if any;
- pass or fail for each step in section 5;
- the time from going online to the item appearing in DynamoDB and in Notion;
- any wrong owner or date, any item sent while it still needed review, and any duplicate.

Do not include tokens, passwords, recordings or real meeting content.

## Logic to question
- Due-date parsing is deliberately cautious. Hindi "kal" (yesterday or tomorrow) always goes to review. Report any date that was parsed when it shouldn't have been, or flagged when it was obvious.
- When B's notes are revised, older checklist items are marked superseded, never deleted. Check that a done tick survives a revision.
- Sync is last-writer-wins on the edit time, which is fine for a single user. Report anything that looks out of order.
