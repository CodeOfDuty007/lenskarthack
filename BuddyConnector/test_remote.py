"""Synthetic phone, consent browser and MCP SDK. No external network, credentials or phone."""
import asyncio
import json
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import parse_qsl, urlsplit

import httpx2
from mcp.client import Client
from mcp.client.auth import AuthorizationCodeResult, OAuthClientProvider, PKCEParameters
from mcp.client.streamable_http import streamable_http_client
from mcp.shared.auth import OAuthClientMetadata

import remote
from remote_oauth import MUSE_REDIRECT
import store
from test_library import fake

ROOT = Path(__file__).resolve().parent
CALLBACK = "http://127.0.0.1:19008/return"


class Memory:
    tokens = client = None

    async def get_tokens(self):
        return self.tokens

    async def set_tokens(self, value):
        self.tokens = value

    async def get_client_info(self):
        return self.client

    async def set_client_info(self, value):
        self.client = value


class RemoteTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.db = self.folder/"host.sqlite3"
        self.stage = self.folder/"pair.json"
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        self.origin = f"http://127.0.0.1:{port}"
        self.url = self.origin + "/mcp"
        self.start = [sys.executable, "-B", str(ROOT/"remote.py"), "--origin", self.origin,
                      "--port", str(port), "--db", str(self.db)]
        self.http = httpx2.AsyncClient(base_url=self.origin, trust_env=False, timeout=5)
        self.addAsyncCleanup(self.http.aclose)
        await self.boot("--pair-file", str(self.stage))
        self.assertEqual(self.stage.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.db.stat().st_mode & 0o777, 0o600)
        staged = json.loads(self.stage.read_text())
        self.assertEqual(staged["server"], self.origin)
        self.pair_code = staged["code"]
        result = await self.http.post("/v1/pair", json={"code": self.pair_code})
        self.assertEqual(result.status_code, 200)
        self.device = {"Authorization": "Bearer " + result.json()["deviceToken"]}
        self.a, self.b = fake("left", "amber", 17), fake("right", "blue", 18)

    async def boot(self, *args):
        proc = subprocess.Popen(self.start+list(args), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
        self.process = proc
        self.addCleanup(self.close_host, proc)
        for _ in range(100):
            try:
                result = await self.http.get("/mcp")
                self.assertEqual(result.status_code, 401)
                self.assertIn(self.origin+"/.well-known/oauth-protected-resource/mcp",
                              result.headers["www-authenticate"])
                return
            except httpx2.ConnectError:
                if proc.poll() is not None:
                    break
                await asyncio.sleep(.05)
        self.fail("OAuth host did not listen on loopback")

    def close_host(self, proc):
        if proc.poll() is None:
            proc.terminate()
        stdout, stderr = proc.communicate(timeout=8)
        self.assertFalse(stdout or stderr, "Service unexpectedly wrote to a log or console")

    async def phone(self, op, data=None, expected=200):
        reply = (await self.http.get("/v1/status", headers=self.device) if op == "status"
                 else await self.http.post("/v1/"+op, headers=self.device, json=data or {}))
        self.assertEqual(reply.status_code, expected, f"Phone {op}")
        return reply.json()

    async def sync(self, meetings, version, *, prefer=False, expected=200):
        headers = dict(self.device)
        if version is not None:
            headers["X-Buddy-Snapshot-Version"] = str(version)
        if prefer:
            headers["X-Buddy-Conflict"] = "prefer-phone"
        reply = await self.http.post("/v1/sync", headers=headers, json={"schemaVersion": 1, "meetings": meetings})
        self.assertEqual(reply.status_code, expected, "Unexpected sync result")
        return reply.json()

    async def consent(self, page, *, chosen=store.SCOPES, callback=CALLBACK, code=None, expected=303):
        self.assertEqual(page.status_code, 200)
        self.assertIn(callback, page.text)
        self.assertEqual(page.headers["X-Frame-Options"], "DENY")
        csrf = re.search(r'name="csrf" value="([^"]+)"', page.text)[1]
        if code is None:
            approval = await self.phone("code")
            code = approval["code"]
            self.assertRegex(code, r"^[0-9]{8}$")
            self.assertEqual(approval["expiresIn"], 300)
        result = await self.http.post("/approve", data={"decision": "allow", "csrf": csrf, "code": code,
            **{key: "on" for key in chosen}}, headers={"Origin": self.origin})
        self.assertEqual(result.status_code, expected)
        if expected == 303:
            self.assertTrue(result.headers["location"].startswith(callback+"?"))
            return dict(parse_qsl(urlsplit(result.headers["location"]).query))

    async def test_sdk_end_to_end(self):
        memory = Memory()
        redirect_values = {}

        async def redirect(url):
            self.assertTrue(url.startswith(self.origin+"/authorize?"))
            page = await self.http.get(url)
            self.assertIn("Fictional SDK", page.text)
            redirect_values.update(await self.consent(page))

        async def callback():
            return AuthorizationCodeResult(**redirect_values)

        auth = OAuthClientProvider(self.url, OAuthClientMetadata(client_name="Fictional SDK",
            redirect_uris=[CALLBACK], token_endpoint_auth_method="none"), memory, redirect, callback)
        synced = await self.sync([self.a], 1)
        self.assertEqual(synced, {"clients": [], "updates": [], "revision": 0})
        async with httpx2.AsyncClient(auth=auth, trust_env=False, timeout=10) as http:
            async with Client(streamable_http_client(self.url, http_client=http), read_timeout_seconds=12) as mcp:
                self.assertEqual({t.name for t in (await mcp.list_tools()).tools}, set(remote.TOOL_SCOPES))

                async def call(name, **args):
                    reply = await mcp.call_tool(name, args)
                    self.assertFalse(reply.is_error, name)
                    return reply.structured_content

                self.assertEqual([v["id"] for v in (await call("list_meetings"))["meetings"]], ["left"])
                self.assertEqual((await call("list_meeting_updates"))["nextSince"], 1)
                await self.sync([self.a, self.b], 2)
                self.assertEqual((await call("list_meeting_updates", since=1))["updates"][0]["meetingId"], "right")
                self.assertEqual((await call("search_meetings", query="tablet blue"))["meetings"][0]["id"], "right")
                self.assertEqual((await call("get_summary", meeting_id="left"))["summary"], "Plan amber")
                self.assertIn("blue", (await call("get_transcript", meeting_id="right"))["transcript"][0]["text"])
                await call("get_follow_ups", meeting_id="left")
                self.assertEqual((await call("list_actions", meeting_id="left"))["actions"][0]["version"], 1)
                args = {"meeting_id": "left", "action_id": "same-id", "status": "in_progress", "expected_version": 1}
                self.assertEqual((await call("update_action_status", **args))["version"], 2)
                self.assertTrue((await mcp.call_tool("update_action_status", args)).is_error)
                args.update(status="done", expected_version=2)
                self.assertEqual((await call("update_action_status", **args))["version"], 3)
                statuses = await self.phone("status")
                self.assertEqual(statuses["revision"], 2)
                self.assertEqual(statuses["clients"], [{"id": memory.client.client_id, "name": "Fictional SDK",
                                                       "scopes": list(store.SCOPES)}])
                pending = await self.sync([self.a, self.b], 2)
                self.assertEqual(pending["updates"], [
                    {"meetingId": "left", "actionId": "same-id", "status": "in_progress", "expectedVersion": 1, "version": 2},
                    {"meetingId": "left", "actionId": "same-id", "status": "done", "expectedVersion": 2, "version": 3}])
                self.a["actions"][0].update(status="in_progress", version=2)
                self.assertEqual((await self.sync([self.a, self.b], 3))["updates"], pending["updates"][1:])
                self.a["actions"][0].update(status="done", version=3)
                result = await self.sync([self.a, self.b], 4)
                self.assertEqual((result["updates"], result["revision"]), ([], 2))
                await self.sync([], 5)
                self.assertEqual((await call("list_meetings"))["meetings"], [])
                self.assertTrue((await mcp.call_tool("get_summary", {"meeting_id": "left"})).is_error)
        await self.phone("revoke", {"id": memory.client.client_id})
        self.assertEqual((await self.phone("status"))["clients"], [])
        self.assertEqual((await self.http.get("/mcp", headers={
            "Authorization": "Bearer "+memory.tokens.access_token})).status_code, 401)
        reply = await self.http.post("/token", data={"client_id": memory.client.client_id,
            "grant_type": "refresh_token", "refresh_token": memory.tokens.refresh_token})
        self.assertEqual(reply.status_code, 400)

    async def register(self, *, callback=MUSE_REDIRECT, scope="mcp", method="none", label="Synthetic client"):
        r = await self.http.post("/register", json={"client_name": label, "redirect_uris": [callback],
            "token_endpoint_auth_method": method, "grant_types": ["authorization_code", "refresh_token"],
            "scope": scope, "response_types": ["code"]})
        self.assertEqual(r.status_code, 201)
        client = r.json()
        pkce = PKCEParameters.generate()
        params = {"response_type": "code", "client_id": client["client_id"], "redirect_uri": callback,
                  "code_challenge_method": "S256", "code_challenge": pkce.code_challenge,
                  "state": "sample-state", "scope": scope, "resource": self.url}
        token = {"grant_type": "authorization_code", "client_id": client["client_id"], "redirect_uri": callback,
                 "code_verifier": pkce.code_verifier, "resource": self.url}
        return client, params, token

    async def authorize(self, *, chosen=store.SCOPES, **kwargs):
        client, params, fields = await self.register(**kwargs)
        page = await self.http.get("/authorize", params=params)
        result = await self.consent(page, chosen=chosen, callback=params["redirect_uri"])
        self.assertEqual((result["state"], result["iss"]), (params["state"], self.origin))
        fields["code"] = result["code"]
        basic = None
        if kwargs.get("method") == "client_secret_post":
            fields["client_secret"] = client["client_secret"]
        if kwargs.get("method") == "client_secret_basic":
            basic = httpx2.BasicAuth(fields.pop("client_id"), client["client_secret"])
        r = await self.http.post("/token", data=fields, auth=basic)
        self.assertEqual(r.status_code, 200)
        return client, r.json()

    @staticmethod
    def headers(tokens):
        return {"Authorization": "Bearer "+tokens["access_token"]}

    async def token_probe(self, tokens, expected):
        reply = await self.http.post("/mcp", headers={**self.headers(tokens),
            "Accept": "application/json, text/event-stream"}, json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        self.assertEqual(reply.status_code, expected)
        if expected == 200:
            return [tool["name"] for tool in reply.json()["result"]["tools"]]

    async def test_muse_dcr_pkce_approval_and_refresh(self):
        for path in ["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"]:
            metadata = (await self.http.get(path)).json()
            self.assertEqual(metadata["scopes_supported"], ["mcp"])
            self.assertEqual(metadata["resource"], self.url)
            self.assertEqual(metadata["authorization_servers"], [self.origin])
        discovery = (await self.http.get("/.well-known/oauth-authorization-server")).json()
        self.assertEqual(discovery["issuer"], self.origin)
        self.assertIn("none", discovery["token_endpoint_auth_methods_supported"])
        self.assertEqual(discovery["code_challenge_methods_supported"], ["S256"])
        client, params, fields = await self.register(label="Muse <example>")
        self.assertNotIn("client_secret", client)
        self.assertEqual((await self.phone("status"))["clients"], [])
        for changes in ({"redirect_uri": CALLBACK}, {"resource": self.origin+"/other"}, {"scope": "root"},
                        {"code_challenge_method": "plain"}, {"code_challenge": "not-a-challenge"}):
            r = await self.http.get("/authorize", params={**params, **changes})
            self.assertEqual(r.status_code, 400)
            self.assertNotIn("location", r.headers)
        # Muse-style requests may omit the single known resource on both endpoints.
        params.pop("resource")
        fields.pop("resource")
        page = await self.http.get("/authorize", params=params)
        self.assertIn("Muse &lt;example&gt;", page.text)
        self.assertNotIn("Muse <example>", page.text)
        self.assertIn("agent.meta.ai", page.text)
        self.assertNotIn('name="update_action_status" checked', page.text)
        code = (await self.phone("code"))["code"]
        bad = await self.http.post("/approve", data={"decision": "allow", "code": code, "read_actions": "on"})
        self.assertEqual(bad.status_code, 403)
        await self.consent(page, callback=MUSE_REDIRECT, code="bogus", expected=403)
        accepted = await self.consent(page, chosen=["read_actions"], callback=MUSE_REDIRECT, code=code)
        fields["code"] = accepted["code"]
        # New browser flow cannot redeem the already consumed approval code.
        another = await self.http.get("/authorize", params=params)
        await self.consent(another, callback=MUSE_REDIRECT, code=code, expected=403)
        for changes in ({"code_verifier": "A"*43}, {"resource": self.origin+"/other"}, {"redirect_uri": CALLBACK}):
            r = await self.http.post("/token", data={**fields, **changes})
            self.assertEqual(r.status_code, 400)
        issued = await self.http.post("/token", data=fields)
        self.assertEqual(issued.status_code, 200)
        tokens = issued.json()
        self.assertEqual(tokens["scope"], "mcp")
        self.assertEqual((await self.http.post("/token", data=fields)).status_code, 400)
        self.assertEqual(set(await self.token_probe(tokens, 200)),
            {"list_meetings", "list_meeting_updates", "search_meetings", "list_actions"})
        refresh = {"grant_type": "refresh_token", "client_id": client["client_id"],
                   "refresh_token": tokens["refresh_token"], "resource": self.url}
        for changes in ({"scope": "read_transcripts"}, {"resource": self.origin+"/other"}):
            self.assertEqual((await self.http.post("/token", data={**refresh, **changes})).status_code, 400)
        renewed = await self.http.post("/token", data=refresh)
        self.assertEqual(renewed.status_code, 200)
        replacement = renewed.json()
        self.assertTrue(replacement["refresh_token"] != tokens["refresh_token"])
        await self.token_probe(tokens, 401)
        await self.token_probe(replacement, 200)
        self.assertEqual((await self.http.post("/token", data=refresh)).status_code, 400)
        await self.token_probe(replacement, 401)  # refresh replay invalidates its family
        self.assertEqual((await self.phone("status"))["clients"], [])

    async def test_conflicts_and_device_deletion(self):
        await self.sync([self.a, self.b], 1)
        _, tokens = await self.authorize()
        async with httpx2.AsyncClient(trust_env=False, headers=self.headers(tokens)) as http:
            async with Client(streamable_http_client(self.url, http_client=http), read_timeout_seconds=10) as mcp:
                async def edit(version, new, expected_error=False):
                    r = await mcp.call_tool("update_action_status", {"meeting_id": "left", "action_id": "same-id",
                        "status": new, "expected_version": version})
                    self.assertEqual(r.is_error, expected_error)
                    if not expected_error:
                        return r.structured_content["version"]

                self.assertEqual(await edit(1, "done"), 2)
                self.a["actions"][0].update(status="in_progress", version=2)
                self.assertEqual((await self.sync([self.a], 2, expected=409))["error"], "status_conflict")
                await self.sync([], 1, expected=409)  # stale upload cannot slip in during review
                # Failed merge did not remove the other meeting.
                self.assertEqual(len((await mcp.call_tool("list_meetings", {})).structured_content["meetings"]), 2)
                self.assertEqual(await edit(2, "open"), 3)
                await self.sync([self.a], 3, prefer=True, expected=409)
                resolved = await self.sync([self.a], 4, prefer=True)
                self.assertEqual(resolved["updates"], [])
                row = (await mcp.call_tool("list_actions", {"meeting_id": "left"})).structured_content["actions"][0]
                self.assertEqual((row["status"], row["version"]), ("in_progress", 4))
                await edit(2, "done", True)
                await edit(3, "done", True)
                self.assertEqual(await edit(4, "done"), 5)
                self.assertEqual((await self.sync([self.a], 5))["updates"], [
                    {"meetingId": "left", "actionId": "same-id", "expectedVersion": 2, "version": 3, "status": "done"}])
                self.a["actions"][0].update(status="open", version=4)
                self.assertEqual((await self.sync([self.a], 6))["updates"], [])  # newer phone wins
                self.assertEqual(await edit(6, "done"), 7)
                self.assertEqual((await self.sync([], 7))["updates"], [])  # queued item was deleted
                self.assertEqual((await self.sync([self.a], 6, expected=409))["error"], "stale_snapshot")
                self.assertEqual((await self.sync([self.a], 7, expected=409))["error"], "stale_snapshot")
                self.assertEqual((await self.sync([self.a], 8, expected=409))["error"], "retired_action")
                self.assertEqual((await self.sync([self.a], None, expected=409))["error"], "stale_snapshot")
                self.assertEqual((await mcp.call_tool("list_meetings", {})).structured_content["meetings"], [])
        self.assertEqual(await self.phone("disconnect"), {"ok": True})
        await self.token_probe(tokens, 401)
        self.assertEqual((await self.phone("status", expected=401))["error"], "invalid_device")
        service = remote.Service(self.db, self.origin)
        new = self.folder/"new.json"
        service.stage(new)
        result = await self.http.post("/v1/pair", json={"code": json.loads(new.read_text())["code"]})
        self.device = {"Authorization": "Bearer " + result.json()["deviceToken"]}
        self.assertEqual((await self.sync([self.a], 1))["clients"], [])

    async def test_two_clients_scope_isolation_refresh_and_restart(self):
        await self.sync([self.a], 1)
        first, f_tokens = await self.authorize(method="client_secret_post", label="Reader",
                                             scope="read_summaries read_actions")
        second, s_tokens = await self.authorize(method="client_secret_basic", label="Transcriber",
                                               scope="read_transcripts")
        self.assertEqual(len((await self.phone("status"))["clients"]), 2)
        self.process.terminate()
        await asyncio.to_thread(self.process.wait, timeout=8)
        await self.boot()
        async with httpx2.AsyncClient(trust_env=False, headers=self.headers(f_tokens)) as f_http, \
                   httpx2.AsyncClient(trust_env=False, headers=self.headers(s_tokens)) as s_http:
            async with Client(streamable_http_client(self.url, http_client=f_http)) as f_mcp, \
                       Client(streamable_http_client(self.url, http_client=s_http)) as s_mcp:
                async def read(mcp, name):
                    return await mcp.call_tool(name, {"meeting_id": "left"})

                for _ in range(3):
                    replies = await asyncio.gather(read(f_mcp, "get_summary"), read(s_mcp, "get_summary"),
                                                   read(f_mcp, "get_transcript"), read(s_mcp, "get_transcript"))
                    self.assertEqual([r.is_error for r in replies], [False, True, True, False])
                self.assertEqual((await f_mcp.call_tool("search_meetings",
                    {"query": "tablet"})).structured_content["meetings"], [])
        refresh = {"client_id": first["client_id"], "grant_type": "refresh_token", "scope": "read_summaries",
                   "refresh_token": f_tokens["refresh_token"]}
        self.assertEqual((await self.http.post("/token", data=refresh)).status_code, 401)
        renewal = await self.http.post("/token", data={**refresh, "client_secret": first["client_secret"]})
        self.assertEqual(renewal.status_code, 200)
        narrowed = renewal.json()
        self.assertNotIn("list_actions", await self.token_probe(narrowed, 200))
        await self.phone("revoke", {"id": first["client_id"]})
        await self.token_probe(narrowed, 401)
        await self.token_probe(s_tokens, 200)
        response = await self.http.post("/revoke", auth=httpx2.BasicAuth(second["client_id"], second["client_secret"]),
                                         data={"token": s_tokens["refresh_token"]})
        self.assertEqual(response.status_code, 200)
        await self.token_probe(s_tokens, 401)

    async def test_host_redirect_and_device_boundaries(self):
        for headers, expected in [
                ({"Host": "example.invalid"}, 421), ({"Origin": "https://example.invalid"}, 403),
                ({"X-Forwarded-Host": "example.invalid", "Host": "example.invalid"}, 421)]:
            reply = await self.http.get("/.well-known/oauth-authorization-server", headers=headers)
            self.assertEqual(reply.status_code, expected)
        for uri in ("http://example.invalid/cb", "https://example.invalid/cb",
                    "https://agent.meta.ai.example.invalid/api/hatch/oauth/callback",
                    "https://agent.meta.ai@other.invalid/api/hatch/oauth/callback",
                    MUSE_REDIRECT+"/extra", MUSE_REDIRECT+"?next=x", MUSE_REDIRECT+"#fragment",
                    "http://127.0.0.2:8080/cb", "http://localhost.invalid:9090/cb", "javascript:alert(1)"):
            reply = await self.http.post("/register", json={"redirect_uris": [uri]})
            self.assertEqual((reply.status_code, reply.json()["error"]), (400, "invalid_redirect_uri"))
        replay = await self.http.post("/v1/pair", json={"code": self.pair_code})
        self.assertEqual(replay.status_code, 401)
        self.assertEqual((await self.http.get("/mcp", headers=self.device)).status_code, 401)
        self.assertEqual((await self.http.get("/v1/status?token=bogus")).status_code, 400)
        self.assertEqual((await self.http.get("/v1/status")).status_code, 401)
        self.assertEqual((await self.http.post("/v1/sync", json={})).status_code, 401)
        self.assertEqual((await self.http.post("/v1/code", json={})).status_code, 401)
        self.assertEqual((await self.http.post("/v1/disconnect", json={})).status_code, 401)
        large = await self.http.post("/v1/code", headers=self.device, json={"data": "x"*17000})
        self.assertEqual((large.status_code, large.json()["error"]), (413, "body_too_large"))
        self.assertEqual((await self.http.get("/v1/code", headers=self.device)).status_code, 405)
        duplicates = await self.http.post("/v1/code", headers=[*self.device.items(), *self.device.items()], json={})
        self.assertEqual(duplicates.status_code, 400)
        self.assertEqual((await self.sync([self.a, self.a], 1, expected=400))["error"], "invalid_snapshot")
        await self.sync([{**self.a, "audio": "excluded"}], 1, expected=400)
        await self.sync([self.a], -1, expected=400)
        await self.sync([self.a], 2**63, expected=400)
        await self.sync([self.a], 1)
        client, tokens = await self.authorize()
        for endpoint in ("status", "code", "revoke", "disconnect"):
            if endpoint == "status":
                reply = await self.http.get("/v1/status", headers=self.headers(tokens))
            else:
                reply = await self.http.post("/v1/"+endpoint, headers=self.headers(tokens), json={})
            self.assertEqual(reply.status_code, 401)
        self.assertEqual((await self.http.post("/revoke", data={"client_id": client["client_id"],
            "token": tokens["access_token"]})).status_code, 200)
        await self.token_probe(tokens, 401)

    async def test_approval_expiry_rate_limit_and_denial(self):
        client, params, _ = await self.register()
        page = await self.http.get("/authorize", params=params)
        self.assertEqual((await self.phone("status"))["clients"], [])
        code = (await self.phone("code"))["code"]
        for _ in range(5):
            await self.consent(page, callback=MUSE_REDIRECT, code="bogus", expected=403)
        await self.consent(page, callback=MUSE_REDIRECT, code=code, expected=403)
        code = (await self.phone("code"))["code"]
        with store.transaction(self.db, writing=True) as db:
            db.execute("UPDATE remote_state SET approval_until=0")
        await self.consent(page, callback=MUSE_REDIRECT, code=code, expected=403)
        for _ in range(4):
            await self.phone("code")
        self.assertEqual((await self.phone("code", expected=429))["error"], "rate_limited")
        csrf = re.search(r'name="csrf" value="([^"]+)"', page.text)[1]
        denied = await self.http.post("/approve", data={"decision": "deny", "csrf": csrf})
        self.assertEqual(denied.status_code, 303)
        self.assertIn("error=access_denied", denied.headers["location"])
        self.assertEqual((await self.phone("status"))["clients"], [])
        self.assertTrue(client["client_id"])

    async def test_expiry_and_persisted_secrets(self):
        client, tokens = await self.authorize(method="client_secret_post")
        needles = [self.pair_code, self.device["Authorization"][7:], client["client_secret"],
                   tokens["access_token"], tokens["refresh_token"]]
        database = self.db.read_bytes()
        self.assertFalse(any(value.encode() in database for value in needles))
        with store.transaction(self.db, writing=True) as db:
            db.execute("UPDATE oauth_tokens SET access_until=0")
        await self.token_probe(tokens, 401)
        with store.transaction(self.db, writing=True) as db:
            db.execute("UPDATE oauth_tokens SET refresh_until=0")
        reply = await self.http.post("/token", data={"grant_type": "refresh_token",
            "refresh_token": tokens["refresh_token"], "client_id": client["client_id"],
            "client_secret": client["client_secret"]})
        self.assertEqual(reply.status_code, 400)
        with store.transaction(self.db, writing=True) as db:
            db.execute("UPDATE remote_state SET device_until=0")
        self.assertEqual((await self.phone("status", expected=401))["error"], "invalid_device")


class ForwardingTests(unittest.IsolatedAsyncioTestCase):
    async def test_discovery_without_registration(self):
        origin = "https://device.example.invalid:8443"
        with tempfile.TemporaryDirectory() as directory:
            service = remote.Service(Path(directory)/"private.sqlite", origin)
            app = remote.build_app(service, registration_enabled=False)
            async with app.app.router.lifespan_context(app.app), httpx2.AsyncClient(
                    transport=httpx2.ASGITransport(app=app), base_url=origin, trust_env=False) as browser:
                for path in ("/mcp", "/v1/status"):
                    self.assertEqual((await browser.get(path)).status_code, 401)
                doc = await browser.get("/.well-known/oauth-authorization-server")
                self.assertEqual(doc.status_code, 200)
                self.assertEqual(doc.json()["issuer"], origin)
                self.assertNotIn("registration_endpoint", doc.json())
                self.assertEqual((await browser.post("/register", json={})).status_code, 404)
                prm = await browser.get("/.well-known/oauth-protected-resource/mcp")
                self.assertEqual(prm.json()["resource"], origin + "/mcp")

    async def test_public_oauth_sdk_through_https_proxy_on_8443(self):
        # Synthetic HTTPS origin only. Both browser and real SDK use ASGI in
        # memory, including all discovery, DCR, token exchange and tool calls.
        host = "buddy.test-tail.example.invalid:8443"
        origin = "https://" + host
        resource = origin + "/mcp"
        form = {"Content-Type": "application/x-www-form-urlencoded; charset=UTF-8", "Origin": origin}
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            service = remote.Service(folder/"host.sqlite", origin)
            app = remote.build_app(service)
            service.stage(folder/"pair.json")
            staging = json.loads((folder/"pair.json").read_text())
            self.assertEqual(staging["server"], origin)

            async def proxy(scope, receive, send):
                self.assertEqual(scope["scheme"], "https")
                # Preserve the incoming Host, even though the actual upstream is plain HTTP.
                await app({**scope, "scheme": "http", "server": ("127.0.0.1", 8766)}, receive, send)

            transport = httpx2.ASGITransport(app=proxy)
            async with app.app.router.lifespan_context(app.app), httpx2.AsyncClient(
                    transport=transport, base_url=origin, trust_env=False) as browser:
                bad_host = await browser.get("/mcp", headers={"Host": host.split(":")[0],
                                                              "X-Forwarded-Host": host})
                self.assertEqual(bad_host.status_code, 421)
                bad_origin = await browser.get("/mcp", headers={"Origin": origin.removesuffix(":8443")})
                self.assertEqual(bad_origin.status_code, 403)
                challenge = await browser.get("/mcp", headers={"Origin": origin, "Host": host})
                self.assertEqual(challenge.status_code, 401)
                prm_path = "/.well-known/oauth-protected-resource"
                self.assertIn(f'resource_metadata="{origin}{prm_path}/mcp"', challenge.headers["www-authenticate"])
                for path in (prm_path, prm_path+"/mcp"):
                    result = await browser.get(path)
                    self.assertEqual(result.status_code, 200)
                    self.assertIn("application/json", result.headers["content-type"])
                    metadata = result.json()
                    self.assertEqual(metadata["resource"], resource)
                    self.assertEqual(metadata["authorization_servers"], [origin])
                    self.assertEqual(metadata["scopes_supported"], ["mcp"])
                issuer = (await browser.get("/.well-known/oauth-authorization-server")).json()
                self.assertEqual(issuer["issuer"], origin)
                self.assertIn("none", issuer["token_endpoint_auth_methods_supported"])
                self.assertEqual(issuer["code_challenge_methods_supported"], ["S256"])
                self.assertEqual(set(issuer["scopes_supported"]), {"mcp", *store.SCOPES})
                for key, path in {"authorization": "/authorize", "registration": "/register",
                                  "token": "/token", "revocation": "/revoke"}.items():
                    self.assertEqual(issuer[key+"_endpoint"], origin+path)

                paired = await browser.post("/v1/pair", json={"code": staging["code"]})
                self.assertEqual(paired.status_code, 200)
                device = {"Authorization": "Bearer "+paired.json()["deviceToken"]}
                snapshot = {"schemaVersion": 1, "meetings": [fake("sample", "violet", 18)]}
                initial = await browser.post("/v1/sync", headers={**device, "X-Buddy-Snapshot-Version": "1"},
                                             json=snapshot)
                self.assertEqual(initial.json(), {"clients": [], "revision": 0, "updates": []})
                memory, approved = Memory(), {}

                async def authorize(url):
                    self.assertTrue(url.startswith(origin+"/authorize?"))
                    params = dict(parse_qsl(urlsplit(url).query))
                    self.assertEqual(params["resource"], resource)
                    self.assertEqual(params["scope"], "mcp")
                    self.assertEqual(params["redirect_uri"], MUSE_REDIRECT)
                    # OAuth clients may POST application/x-www-form-urlencoded.
                    page = await browser.post("/authorize", headers=form, data=params)
                    self.assertEqual(page.status_code, 200)
                    self.assertIn("text/html", page.headers["content-type"])
                    self.assertIn(MUSE_REDIRECT, page.text)
                    self.assertTrue("Secure" in page.headers["set-cookie"])
                    csrf = re.search(r'name="csrf" value="([^"]+)"', page.text)[1]
                    pin = (await browser.post("/v1/code", headers=device, json={})).json()["code"]
                    decision = await browser.post("/approve", headers=form, data={"csrf": csrf, "code": pin,
                        "decision": "allow", **{scope: "on" for scope in store.SCOPES}})
                    self.assertEqual(decision.status_code, 303)
                    location = decision.headers["location"]
                    self.assertTrue(location.startswith(MUSE_REDIRECT+"?"))
                    approved.update(parse_qsl(urlsplit(location).query))
                    self.assertEqual(approved["iss"], origin)

                async def callback():
                    return AuthorizationCodeResult(**approved)

                auth = OAuthClientProvider(resource, OAuthClientMetadata(client_name="Synthetic public agent",
                    redirect_uris=[MUSE_REDIRECT], token_endpoint_auth_method="none"), memory, authorize, callback)
                async with httpx2.AsyncClient(transport=transport, auth=auth, trust_env=False) as http:
                    async with Client(streamable_http_client(resource, http_client=http), read_timeout_seconds=10) as mcp:
                        self.assertIsNone(memory.client.client_secret)
                        self.assertEqual(memory.tokens.scope, "mcp")
                        self.assertEqual({tool.name for tool in (await mcp.list_tools()).tools}, set(remote.TOOL_SCOPES))
                        meeting = {"meeting_id": "sample"}
                        calls = {"list_meetings": {}, "list_meeting_updates": {}, "search_meetings": {"query": "violet"},
                                 "get_summary": meeting, "get_transcript": meeting, "get_follow_ups": meeting,
                                 "list_actions": meeting, "update_action_status": {**meeting, "action_id": "same-id",
                                     "status": "done", "expected_version": 1}}
                        self.assertEqual(set(calls), set(remote.TOOL_SCOPES))
                        for name, args in calls.items():
                            reply = await mcp.call_tool(name, args)
                            self.assertFalse(reply.is_error, name)
                        self.assertEqual(reply.structured_content["version"], 2)

                status = await browser.get("/v1/status", headers=device)
                self.assertEqual(status.status_code, 200)
                self.assertEqual(status.json(), {"revision": 1, "clients": [{"id": memory.client.client_id,
                    "name": "Synthetic public agent", "scopes": list(store.SCOPES)}]})
                sync = await browser.post("/v1/sync", headers={**device, "X-Buddy-Snapshot-Version": "2"}, json=snapshot)
                self.assertEqual(sync.json()["updates"], [{"meetingId": "sample", "actionId": "same-id",
                    "expectedVersion": 1, "version": 2, "status": "done"}])
                refresh = {"client_id": memory.client.client_id, "refresh_token": memory.tokens.refresh_token,
                           "grant_type": "refresh_token", "scope": "mcp", "resource": resource}
                wrong_resource = await browser.post("/token", headers=form, data={
                    **refresh, "resource": resource.replace(":8443", "")})
                self.assertEqual((wrong_resource.status_code, wrong_resource.json()["error"]), (400, "invalid_target"))
                renewed = await browser.post("/token", headers=form, data=refresh)
                self.assertEqual(renewed.status_code, 200)
                self.assertEqual(renewed.json()["scope"], "mcp")
                self.assertTrue(renewed.json()["refresh_token"] != memory.tokens.refresh_token)
                old = await browser.get("/mcp", headers={"Authorization": "Bearer "+memory.tokens.access_token})
                self.assertEqual(old.status_code, 401)
                fresh = await browser.post("/mcp", headers={"Authorization": "Bearer "+renewed.json()["access_token"],
                    "Accept": "application/json, text/event-stream", "Origin": origin},
                    json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
                self.assertEqual(fresh.status_code, 200)
                self.assertEqual({t["name"] for t in fresh.json()["result"]["tools"]}, set(remote.TOOL_SCOPES))
                revoked = await browser.post("/revoke", headers=form, data={
                    "client_id": memory.client.client_id, "token": renewed.json()["refresh_token"]})
                self.assertEqual(revoked.status_code, 200)
                self.assertEqual((await browser.get("/v1/status", headers=device)).json()["clients"], [])

    async def test_https_origin_over_http_upstream(self):
        # The fake proxy preserves the public Host, then changes the upstream
        # transport to HTTP. ASGI transport prevents all external traffic.
        origin = "https://notes.example.invalid"
        callback = "https://client.example.invalid/oauth/return"
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            service = remote.Service(folder/"host.sqlite", origin)
            app = remote.build_app(service, [callback])
            service.stage(folder/"once.json")
            code = json.loads((folder/"once.json").read_text())["code"]

            async def proxy(scope, receive, send):
                await app({**scope, "scheme": "http", "server": ("127.0.0.1", 8766)}, receive, send)

            transport = httpx2.ASGITransport(app=proxy)
            async with app.app.router.lifespan_context(app.app), httpx2.AsyncClient(
                    transport=transport, base_url=origin, trust_env=False) as browser:
                anonymous = await browser.get("/mcp")
                self.assertEqual(anonymous.status_code, 401)
                self.assertIn(origin+"/.well-known/oauth-protected-resource/mcp",
                              anonymous.headers["www-authenticate"])
                self.assertEqual((await browser.get("/.well-known/oauth-authorization-server")).json()["issuer"], origin)
                wrong_host = await browser.get("/mcp", headers={"Host": "127.0.0.1:8766",
                                                              "X-Forwarded-Host": "notes.example.invalid"})
                self.assertEqual(wrong_host.status_code, 421)
                paired = (await browser.post("/v1/pair", json={"code": code})).json()
                header = {"Authorization": "Bearer "+paired["deviceToken"]}
                registration = await browser.post("/register", json={"redirect_uris": [callback],
                    "token_endpoint_auth_method": "none", "scope": "mcp", "client_name": "Fictional web app"})
                self.assertEqual(registration.status_code, 201)
                client_id = registration.json()["client_id"]
                pkce = PKCEParameters.generate()
                page = await browser.get("/authorize", params={"response_type": "code", "client_id": client_id,
                    "code_challenge": pkce.code_challenge, "code_challenge_method": "S256",
                    "redirect_uri": callback, "resource": origin+"/mcp"})
                self.assertEqual(page.status_code, 200)
                for flag in ("__Host-buddy-approval=", "HttpOnly", "Secure", "SameSite=lax", "Path=/"):
                    self.assertTrue(flag in page.headers["set-cookie"])
                csrf = re.search(r'name="csrf" value="([^"]+)"', page.text)[1]
                pin = (await browser.post("/v1/code", headers=header, json={})).json()["code"]
                approval = await browser.post("/approve", headers={"Origin": origin},
                    data={"decision": "allow", "csrf": csrf, "code": pin, "read_actions": "on"})
                self.assertEqual(approval.status_code, 303)
                self.assertTrue(approval.headers["location"].startswith(callback+"?"))
                result = dict(parse_qsl(urlsplit(approval.headers["location"]).query))
                self.assertEqual(result["iss"], origin)
                token = await browser.post("/token", data={"client_id": client_id, "code": result["code"],
                    "grant_type": "authorization_code", "redirect_uri": callback, "code_verifier": pkce.code_verifier,
                    "resource": origin+"/mcp"})
                self.assertEqual(token.status_code, 200)
                response = await browser.post("/mcp", headers={
                    "Authorization": "Bearer "+token.json()["access_token"], "Accept": "application/json, text/event-stream"
                }, json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
                self.assertEqual(response.status_code, 200)
                self.assertEqual(len(response.json()["result"]["tools"]), 4)


class OwnerTests(unittest.TestCase):
    def test_occupied_port_does_not_issue_pairing_code(self):
        with tempfile.TemporaryDirectory() as directory, socket.socket() as occupied:
            occupied.bind(("127.0.0.1", 0))
            occupied.listen(1)
            port = str(occupied.getsockname()[1])
            stage = Path(directory)/"once.json"
            result = subprocess.run([sys.executable, "-B", str(ROOT/"remote.py"),
                "--origin", "http://127.0.0.1:"+port, "--port", port, "--pair-file", str(stage),
                "--db", str(Path(directory)/"state.sqlite")], capture_output=True, timeout=12)
            self.assertFalse(stage.exists() or result.stdout)
            self.assertEqual(result.returncode, 1)
            self.assertIn(b"loopback port", result.stderr)

    def test_owner_paths_origin_pair_expiry_and_host_pinning(self):
        for origin in ("http://example.invalid", "https://example.invalid/", "https://example.invalid/extra",
                       "https://example.invalid?a=b", "https://example.invalid#foo", "https://a@b.invalid"):
            with self.assertRaises(store.Rejected):
                remote.checked_origin(origin)
        for origin in ("http://localhost:9999", "http://127.0.0.1:8766", "https://example.invalid"):
            self.assertEqual(remote.checked_origin(origin), origin)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            origin = "https://example.invalid"
            service = remote.Service(path/"host.sqlite", origin)
            with self.assertRaises(store.Rejected):
                remote.Service(path/"host.sqlite", "https://changed.invalid")
            with self.assertRaises(store.Rejected):
                remote.build_app(service, ["https://client.invalid/redirect#fragment"])
            with self.assertRaises(store.Rejected):
                service.stage(Path("relative.json"))
            insecure = path/"shared"
            insecure.mkdir()
            insecure.chmod(0o755)
            with self.assertRaises(store.Rejected):
                service.stage(insecure/"code.json")
            stage = path/"once.json"
            service.stage(stage)
            with self.assertRaises(FileExistsError):
                service.stage(stage)
            with store.transaction(service.path, writing=True) as db:
                db.execute("UPDATE remote_state SET pair_until=0")
            with self.assertRaises(remote.Problem):
                service.pair(json.loads(stage.read_text())["code"])
            self.assertTrue(remote.valid_redirect("https://app.invalid/callback", ["https://app.invalid/callback"]))
            self.assertFalse(remote.valid_redirect("https://app.invalid/other", ["https://app.invalid/callback"]))
            local = path/"local.sqlite"
            with store.transaction(local, create=True, writing=True):
                pass
            with self.assertRaises(store.Rejected):
                remote.Service(local, origin)


if __name__ == "__main__":
    unittest.main(verbosity=2)
