# Connect Buddy Notes to an MCP app

The iPhone supplies a copy of all saved meetings, including future meetings. The Mac serves the most recent successful sync. The phone receives approved status edits the next time it syncs. Audio stays out of the connector. Titles, summaries, action text, speaker labels and transcripts can contain private speech. Only connect a client you trust with the fields you choose.

The host binds to `127.0.0.1:8766`. It never establishes a public tunnel, sends messages or schedules a poll. A remote phone or cloud client needs a separate, owner-approved HTTPS endpoint. The Mac and that endpoint must be available for new requests.

## Start on the Mac

Use Python 3.11–3.15 and uv. From the repository root, run the following once. The first dependency sync may download packages. Use `uv sync --frozen --offline` when they are already cached.

```sh
cd BuddyConnector
umask 077
uv sync --frozen
private="$HOME/Library/Application Support/BuddyNotesConnector"
mkdir -p "$private"
```

Choose the exact HTTPS origin of your approved endpoint, with no path or trailing slash. Replace the example address below. Use a stable origin because the host binds its database and OAuth issuer to that address. For a Mac-only rehearsal you can instead use `http://127.0.0.1:8766`. That address on an iPhone would refer to the phone itself.

```sh
origin="https://notes.example.invalid"
stage="$private/pair-$(date +%s).json"
uv run --frozen --offline python -B remote.py --origin "$origin" --pair-file "$stage"
```

- The service creates a dedicated `remote.sqlite3` in the private directory. Use `--db /absolute/private/host.sqlite3` for a separate instance. Use a new database and keep both files outside the checkout. The service requires owner-only directories and creates files with mode `0600`.
- HTTPS forwarding must preserve the public `Host`, original path, query, HTTP method, browser cookies, authorization and `X-Buddy-*` headers. Allow requests up to 64 MiB. Disable proxy logs of bodies, query strings, credentials and responses. The proxy can see the traffic it terminates. The service ignores forwarded host headers and rejects foreign origins.
- For another local port add `--port 8767` and adjust forwarding. Only the public origin goes in the phone and MCP configuration.
- Keep the process running. It intentionally prints no pairing credential or request log. An unauthenticated request to `/mcp` should return HTTP 401 and the protected-resource metadata address.

## Pair the phone once

1. The new private JSON file at `$stage` contains `server` and a one-time `code`. Use the phone’s private pairing import or enter those values in Buddy Notes. Keep the file and any pairing QR private. The QR payload format is `buddynotes://connect?server=<encoded-origin>&code=<one-use-code>`. A code expires in ten minutes and can pair just one device. Starting with a new staging filename before pairing invalidates the previous code.
2. Approve library sync on the phone. Its device credential is separate from every OAuth token. Never paste a device credential, pairing link or approval code into an AI chat.
3. After pairing, restart the service without `--pair-file`. The same database retains the phone and client grants.

```sh
uv run --frozen --offline python -B remote.py --origin "$origin"
```

## Approve a client

1. In an app supporting remote MCP, use **Streamable HTTP** with `https://YOUR-HOST/mcp` and OAuth. The client discovers the authorization server and registers itself. Registration alone gives no access.
2. In the consent window check the exact callback address. An app supplies its own display name. All grants include meeting IDs, titles, dates, search within permitted fields and an update feed.
3. Choose which fields it may read. Leave **Change action statuses** unchecked for read-only use. For all eight tools, allow summaries, transcripts and actions, then explicitly check **Change action statuses**. Editing also requires permission to read actions.
4. Request a fresh eight-digit code on your paired phone. Enter it on the Buddy Notes consent page and choose **Allow selected access**. The code expires after five minutes or five wrong attempts. A newer code cancels the previous one.
5. Try asking “List my saved meetings. Find the launch decision and cite the original transcript lines.” To test an edit, ask the client to list actions first and change one confirmed item by ID. Check the next sync on the phone.

**Muse compatibility target.** The default HTTPS callback is exactly `https://agent.meta.ai/api/hatch/oauth/callback`. The service supports public DCR clients with `token_endpoint_auth_method=none`, PKCE S256 and the `mcp` scope. The callback and scope follow [a community integration report](https://github.com/koala73/worldmonitor/issues/9527) and [its related change](https://github.com/koala73/worldmonitor/pull/9532). Tests simulate that request shape locally. They do not establish that a particular Muse or WhatsApp account offers the connector or that Meta completed a live connection.

For another HTTPS client, add its exact documented callback with `--allow-redirect https://app.example.invalid/oauth/callback` at every launch. Repeat the option for additional callbacks. Wildcards, credentials, query strings and fragments are refused. Local native clients can register an explicit HTTP loopback port and callback path. The later authorization and token requests must match a registered callback.

## What updates and when

- The phone replaces the cached library atomically. A valid empty snapshot clears it. New meetings become visible to each authorized client after sync. A client can call `list_meeting_updates` with its last saved cursor, process all pages, and store `nextSince` after success. The [tool table and polling prompt](README.md#controls-and-limits) describe the shared tools. No automatic notification or WhatsApp message is sent.
- For a write, call `list_actions` and use the returned integer as `expected_version`. A stale request fails. Read the action again before deciding whether to retry. The phone receives ordered `open`, `in_progress` or `done` changes. Applying a subset safely leaves the rest queued. Deleting a meeting or an action on the phone drops its pending edits.
- Concurrent different statuses at the same version require a choice on the phone. Choosing the phone copy only applies to the snapshot and remote revision that caused the conflict. A new edit or a five-minute delay prompts for review again. After a conflict, client versions can differ from phone ledger versions so an old edit cannot silently succeed.
- Polling observes the latest successful phone sync. If the phone is offline, the host can still answer from its copy. A client must avoid claiming the copy is current without a successful sync.

## Revoke or recover

Revoke a client from the phone to invalidate its access and refresh tokens, consent requests and unredeemed codes. New approval rotates an existing grant for the same client ID. Revoking access cannot recall any data already copied by a client. Disconnecting the phone invalidates every client and clears the service’s cached meetings. Source records on the phone stay in place.

The device credential lasts 180 days. Access tokens last up to one hour. Refresh tokens rotate and have a 30-day idle limit and a 90-day overall limit. Reuse of an old refresh token invalidates that client’s grant. Reauthorize after expiry.

If the phone is lost or the device credential expires, stop the host and run the following local owner command **only when you intend to disconnect every client and clear the remote cache**. Add the matching `--db` option if you chose a separate database. Start again with a new staging filename for a fresh pairing.

```sh
uv run --frozen --offline python -B remote.py --origin "$origin" --disconnect
```

Keep the state directory out of shared or synced folders. SQLite contains plaintext meeting content. Pairing, device, authorization, client-secret and token checks use digests in the database. The staging file is a temporary plaintext secret until consumed or expired.

## Wire contract

The SDK advertises protected-resource metadata at `/.well-known/oauth-protected-resource/mcp`, with a root fallback, and issuer metadata at `/.well-known/oauth-authorization-server`. OAuth endpoints are `/register`, `/authorize`, `/token` and `/revoke`. The server accepts public clients, Basic and client-secret POST. The single audience is the configured `/mcp` URL. The `mcp` scope delegates field selection to the owner. Clients can also register for specific `read_summaries`, `read_transcripts`, `read_actions` and `update_action_status` scopes.

Phone requests use JSON and `Authorization: Bearer <deviceToken>` except for pairing. Credentials never belong in request URLs.

| Request | Result |
| --- | --- |
| `POST /v1/pair` with `{"code":"…"}` | One device token, returned once |
| `POST /v1/sync` with a [library snapshot](library.schema.json) | Client list, revision and ordered pending status updates |
| `GET /v1/status` | Client IDs, names, approved scopes and the remote edit revision |
| `POST /v1/code` with `{}` | One eight-digit approval code and `expiresIn` in seconds |
| `POST /v1/revoke` with `{"id":"…"}` | Invalidates one public client ID |
| `POST /v1/disconnect` with `{}` | Disconnects the phone and clears the service cache |

Send `X-Buddy-Snapshot-Version` as a persisted, increasing nonnegative Int64 per pairing. A retry may reuse the same version for identical content. Once the host sees a numbered upload, unnumbered, older and conflicting duplicates are refused. Legacy clients omitting the header must serialize uploads. A `409` with `status_conflict` allows an explicit retry with `X-Buddy-Conflict: prefer-phone` after user confirmation. Other conflicts require refreshing the source snapshot. Assign a new action ID after an identity change or deletion. Limits are 2,000 meetings and 64 MiB per library.

## Run the synthetic test suite

```sh
BUDDY_TEST_LOOPBACK=1 uv run --frozen --offline python -B -m unittest -v \
  test_connector test_library test_proposals test_remote
```

The tests use temporary databases, loopback subprocesses and the installed Python MCP SDK. They simulate phone pairing and browser approval, interrupt stale writes, exercise all eight tools, verify independent client scopes, restart the host and check refresh rotation, revocation, deletion and disconnect. No tunnel, real account, API key or phone is required.
