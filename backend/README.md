# ActionSync AWS endpoint

This optional stack accepts approved **checklist actions** for the signed-in Cognito user. Recording, summary review, local edits and queueing work offline. The stack provides outbound mutation sync only. It has no transcript endpoint, pull API or conflict UI. The iOS connectors are **COMPILE-UNVERIFIED**. Deployment and phone behavior need a test account and device.

## Local checks

From the package root, with Swift Testing, Python 3 and Bash available, run

```sh
scripts/test.sh --disable-sandbox
bash -n backend/deploy.sh
(cd backend && python3 -B -m unittest -v)
```

The Python suite loads the inline function from `template.yaml` and uses a conditional DynamoDB fake. It requires no Python packages or credentials. AWS service behavior needs the checks below.

## Deploy one test stack

Use a sandbox AWS account and a standard commercial AWS region. This creates billable resources. The fixed table name `meeting-actions` must be free for a new stack in that account and region. Use AWS CLI v2 with an existing authenticated profile or SSO session authorized for CloudFormation, IAM role creation and passing, DynamoDB, Cognito, Lambda and API Gateway. Use a private interactive terminal with shell tracing disabled. Never paste a credential into source, a command argument, a report or a file.

```bash
cd backend
set +x
set -o pipefail
export AWS_REGION=us-east-1
export STACK_NAME=meeting-actions
export AWS_PAGER=""
aws sts get-caller-identity
aws cloudformation validate-template --template-body file://template.yaml --region "$AWS_REGION"
./deploy.sh
```

The script runs `aws cloudformation deploy --capabilities CAPABILITY_IAM` and prints ApiBase, UserPoolId, ClientId and Region. The stack uses an on-demand table, an admin-created user pool, a public app client without a secret, an HTTP API with a JWT authorizer, and Python 3.12. The execution role can put items only in the stack table. The stack omits request logging and function log permissions.

To create a **new** test user, run the following instead of the last command or after it. The repeated deploy accepts an unchanged stack.

```bash
TEST_USER=checklist-test
./deploy.sh "$TEST_USER"
```

Enter a new permanent password at the hidden prompt. Use at least 12 characters including upper and lower case, a number and a symbol. The script suppresses invitations and sends the password to the CLI through a pipe. It will not reset an existing account. If password setup fails after creation, finish setting a permanent password in the Cognito console. For later deployments omit the username. Use a dedicated test user without a pending challenge. The client surfaces MFA or password-change challenges for separate handling.

## Verify with curl

Run from the same Bash session on macOS or Linux. Use a recent curl with header input from stdin. The helper prompts privately for each request and pipes the Cognito ID token directly to curl. Keep tracing, CLI debug output and curl verbosity disabled. No tokens are put in command arguments. Use fictional data only.

```bash
stackOutput() {
  aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue | [0]" --output text
}
API_BASE=$(stackOutput ApiBase)
CLIENT_ID=$(stackOutput ClientId)
curl -sS -o /dev/null -w '%{http_code}\n' -X POST "$API_BASE/items/batch"

postChecklist() {
  python3 -c '
import sys, getpass, json
print(json.dumps(dict(AuthFlow="USER_PASSWORD_AUTH", ClientId=sys.argv[1],
                      AuthParameters=dict(USERNAME=sys.argv[2], PASSWORD=getpass.getpass()))))
' "$CLIENT_ID" "$TEST_USER" |
    aws cognito-idp initiate-auth --region "$AWS_REGION" --cli-input-json file:///dev/stdin \
      --query AuthenticationResult.IdToken --output text |
    python3 -c 'import sys
token = sys.stdin.read().strip()
if token.count(".") != 2: raise SystemExit("Sign-in failed or challenge required")
print("Authorization: Bearer " + token)' |
    curl -sS -w '\nHTTP %{http_code}\n' -H @- -H 'Content-Type: application/json' \
      --data-binary "$1" "$API_BASE/items/batch"
}
upsert='{"items":[{"itemId":"demo#1#0#x","meetingId":"demo","meetingTitle":"Practice","meetingDate":"2026-01-01T00:00:00.000Z","kind":"task","text":"Pack samples","owner":"Mira","dueText":"Tomorrow at nine","dueDate":"2026-01-02T09:00:00.000Z","dueHasTime":true,"done":false,"updatedAt":"2026-01-01T00:00:01.125Z","deleted":false}]}'
postChecklist "$upsert"
postChecklist '{"items":[{"itemId":"demo#1#0#x","meetingId":"demo","meetingTitle":"","meetingDate":"2026-01-01T00:00:00.000Z","kind":"task","text":"","dueHasTime":false,"done":false,"updatedAt":"2026-01-01T00:00:02.250Z","deleted":true}]}'
postChecklist "$upsert"
```

Expect 401 without authorization, then HTTP 200 with `versions` arrays containing the strings `1767225601125`, `1767225602250`, `1767225602250` on a fresh key. Inspect the table in the console. The last request must leave a tombstone with no checklist text. Use a new fictional key to repeat the test.

## Wire and privacy contract

- POST `/items/batch` over HTTPS with a Cognito ID token as Bearer authorization. Gateway verifies the JWT. The function checks the trusted gateway claims for the pool issuer, app client audience, ID token use and subject. The subject alone determines `userId`.
- The connector encodes C3's `AWSBatchPayload` with one `items` array of 1–25 mutations. Each item requires `itemId`, `meetingId`, `meetingTitle`, `meetingDate`, `kind` (task, open or decision), `text`, `dueHasTime`, `done`, `updatedAt` and `deleted`. The flags `dueHasTime`, `done` and `deleted` are JSON booleans. Set `deleted` to true for a tombstone. Omit absent optional fields `owner`, `dueText` and `dueDate`. Unknown keys, including the old `operation`, are rejected.
- The sort key is `meetingId#itemId`. Use opaque nonempty IDs, no # in meetingId, printable ASCII without spaces in itemId, maximum 1024 UTF-8 bytes combined including the separator. Use printable, nonblank strings up to 8192 bytes for action text, 1024 for meeting title or due wording and 512 for owner. Deletes may have empty title and text. Use approved summary fields only. Keep transcript excerpts, speaker IDs and evidence out of every field. A whitelist cannot detect inappropriate free text.
- Send ISO-8601 dates with an explicit time zone. The mapper emits UTC with fractional seconds. Fractional seconds are required for `updatedAt`. DynamoDB retains meeting and due dates as strings and stores the version as an integer number of epoch milliseconds. Advance the version by at least one millisecond per edit. The local idempotency key retains the item ID and microsecond timestamp for queue compatibility.
- Conditional writes compare versions within the authenticated user's item key. A delete wins a millisecond tie. A newer upsert can restore a tombstone. The response reports the stored version for each input in order, including stale replays. All rows are validated before writing. A 503 can follow partial application, so retry the batch.
- For a stack previously using numeric microsecond timestamps, migrate existing stored versions to epoch milliseconds before switching clients, or use a fresh test table. Old microsecond values would otherwise outrank new millisecond writes.
- Deletes replace content with a minimal persistent tombstone to prevent stale resurrection. There is no automatic expiry. Keep user-scoped queues, receipts and cloud data separate. Sign-out removes the local token pair. Account deletion requires separate removal of retained local and cloud records.

## iOS integration

Add ActionSync and ActionSyncIOS to the existing iPhone target. Use the four stack outputs as public configuration. The user pool ID identifies the expected issuer. Keep the HTTPS API base and region under app control. Use a different private, backup-excluded Application Support directory per account, and one Outbox actor per file.

```swift
import ActionSync
import ActionSyncIOS

let auth = try CognitoAuth(region: region, clientID: clientID, username: username)
// Only at explicit online sign-in, with a transient password from the UI.
try await auth.signIn(password: password)
let aws = try AWSDestination(apiBase: apiBaseURL) { try await auth.idToken() }
let box = try Outbox(fileURL: accountDirectory.appendingPathComponent("outbox.json"))
let worker = OutboxWorker(outbox: box, destinations: [aws])
try await box.enqueue(item: approvedItem, operation: .upsert, destinations: [.aws])
let summary = await worker.flush()
let version = await box.receipt(for: approvedItem, destination: .aws)
let failures = await box.failed()
```

Construct the local queue independently of sign-in. Only configure the AWS destination for the matching opted-in account. Pass other enabled adapters alongside it. Save edits locally first, enqueue every change (including a blocked revision to withdraw a pending upsert), and use `.delete` for removal with a fresh timestamp. Keep the queue alive until that deletion is acknowledged. Reconcile the receipt with the local checklist. A transient retry stops that destination for the pass. Backoff begins at 1–2 seconds, doubles up to one hour and respects longer server delays. Permanent failures remain visible and require corrective action and a newer mutation. Call flush after edits, on foreground entry and when the earliest pending head is due. A concurrent flush returns alreadyFlushing. New edits during a pass may need another pass.

The Cognito helper uses HTTPS InitiateAuth with USER_PASSWORD_AUTH and REFRESH_TOKEN_AUTH. The password is never persisted. The ID and refresh token pair uses a device-only Keychain item accessible after first unlock. Refresh starts within 60 seconds of expiry. On sign-out stop triggers, end outstanding deliveries and call `try await auth.signOut()`. Never point an existing worker at a different user's token.

### Connectivity and background refresh

In Signing & Capabilities enable Background Modes → Background fetch. Replace the example identifier with one matching the app and add these Info.plist entries.

```xml
<key>BGTaskSchedulerPermittedIdentifiers</key>
<array><string>com.example.meeting.action-refresh</string></array>
<key>UIBackgroundModes</key>
<array><string>fetch</string></array>
```

Retain the monitor, call start once, and register the refresh handler exactly once before app launch finishes, including background launches. Reopen the same account queue for a cold launch. Use an account-aware destination provider that refuses delivery when signed out. Schedule on background entry and handle registration or scheduling failures visibly in development.

```swift
let monitor = ConnectivityMonitor(worker: worker)
monitor.start()
let refresh = BackgroundFlush(identifier: "com.example.meeting.action-refresh", worker: worker)
let registered = refresh.register()
if registered { try refresh.schedule() }
```

The handler requests another opportunity after 15 minutes. iOS controls actual execution. Expiration cancels the task and leaves unfinished work queued. Cancel the monitor and pending request on sign-out. Verify offline edits, app termination and relaunch, reconnect, an expired token, refresh expiration and account isolation on device. Avoid recording request headers or bodies.

## Remove a disposable test stack

This deletes the table, test accounts and stack resources. Use only after confirming the account, region and stack contain disposable test data.

```bash
aws cloudformation delete-stack --stack-name "$STACK_NAME" --region "$AWS_REGION"
aws cloudformation wait stack-delete-complete --stack-name "$STACK_NAME" --region "$AWS_REGION"
```
