"""Real MCP stdio clients, subprocess owner commands and fictional snapshots only."""
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path

from mcp.client import Client
from mcp.client.stdio import StdioServerParameters

import store

ROOT = Path(__file__).resolve().parent
EXAMPLE = ROOT / "example.json"
PRIMARY = "mock-meeting"
OTHER = "mock-other"
ACTION = "task-1"
WRITE = ("read_actions", "update_action_status")


class LocalConnectorTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=ROOT, prefix=".test-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = self.root / "private copy.sqlite"
        self.prefix = [str(ROOT / "buddy.py"), "--db", str(self.db)]

    def command(self, *args, denied=False):
        command = [sys.executable, *self.prefix, *map(str, args)]
        completed = subprocess.run(command, capture_output=True, text=True, timeout=8, stdin=subprocess.DEVNULL)
        if denied:
            self.assertNotEqual(completed.returncode, 0)
            self.assertEqual(completed.stdout, "")
            self.assertNotIn("Traceback", completed.stderr)
            return completed.stderr
        self.assertEqual(completed.returncode, 0, completed.stderr)
        return json.loads(completed.stdout)

    def load(self):
        result = self.command("import-snapshot", EXAMPLE)
        self.assertEqual(result["imported"], [PRIMARY, OTHER])

    def custom(self, meetings):
        path = self.root / "snapshot.json"
        path.write_text(json.dumps({"schemaVersion": 1, "meetings": meetings}))
        return path

    def grant(self, name, *scopes, meetings=(PRIMARY,), replace=False):
        args = ["grant", name]
        for meeting in meetings:
            args.extend(["--meeting", meeting])
        for scope in scopes:
            args.extend(["--scope", scope])
        if replace:
            args.append("--replace")
        return self.command(*args)["grantId"]

    def client(self, grant):
        params = StdioServerParameters(command=sys.executable, args=[*self.prefix, "serve", "--grant-id", grant])
        return Client(params, read_timeout_seconds=8)

    async def call(self, client, tool, **args):
        result = await client.call_tool(tool, args)
        self.assertFalse(result.is_error, result.content[0].text)
        self.assertIsInstance(result.structured_content, dict)
        self.assertEqual(result.structured_content, json.loads(result.content[0].text))
        return result.structured_content

    async def denied(self, client, tool, **args):
        result = await client.call_tool(tool, args)
        self.assertTrue(result.is_error)
        self.assertIsNone(result.structured_content)
        error = result.content[0].text
        self.assertNotIn("Another sample meeting", error)
        self.assertNotIn("We agreed on the studio.", error)
        return error

    def test_default_deny_and_import_boundaries(self):
        self.command("serve", "--grant-id", "not-provisioned", denied=True)
        self.assertFalse(self.db.exists())
        self.load()
        self.assertEqual(os.stat(self.db).st_mode & 0o777, 0o600)
        self.assertEqual(self.command("clients"), {"clients": []})
        self.command("serve", "--grant-id", "not-provisioned", denied=True)
        for args in [
            ("--meeting", PRIMARY, "--scope", "update_action_status"),
            ("--meeting", "future", "--scope", "read_summaries"),
            ("--meeting", PRIMARY),
            ("--scope", "read_summaries"),
        ]:
            self.command("grant", "test", *args, denied=True)
        self.assertEqual(self.command("clients"), {"clients": []})

        first = json.loads(EXAMPLE.read_text())["meetings"][0]
        conflict = self.custom([{"id": "new-item", "title": "New"}, first])
        self.command("import-snapshot", conflict, denied=True)
        self.command("grant", "test", "--meeting", "new-item", "--scope", "read_summaries", denied=True)
        for patch in [
            {"audio": "private-string-sentinel"},
            {"transcript": [{"id": "t1", "text": "One"}, {"id": "t1", "text": "Two"}]},
            {"actions": [{"id": ACTION, "title": "Task", "version": False}]},
            {"actions": [{"id": ACTION, "title": "Task", "status": "maybe"}]},
            {"reviewItems": [{"draft": "private-string-sentinel"}]},
        ]:
            sample = self.custom([dict(first, id="new", **patch)])
            error = self.command("import-snapshot", sample, denied=True)
            self.assertNotIn("private-string-sentinel", error)
            self.assertNotIn(first["summary"], error)
        managed = self.grant("test", "read_summaries")
        self.command("grant", "test", "--meeting", "missing", "--scope", "read_actions", "--replace", denied=True)
        self.assertEqual(self.command("clients")["clients"][0]["grantId"], managed)

    def test_stdio_scope_isolation_and_revoke(self):
        self.load()
        summary = self.grant("Local A", "read_summaries")
        transcript = self.grant("Local B", "read_transcripts", meetings=(PRIMARY, OTHER))
        grant_owner = self.command("clients")
        self.assertEqual(len(grant_owner["clients"]), 2)
        self.assertNotIn("We agreed", json.dumps(grant_owner))

        async def exercise():
            async with self.client(summary) as reader, self.client(transcript) as lines:
                advertised = (await reader.list_tools()).tools
                self.assertEqual({t.name for t in advertised}, {"list_meetings", "search_meetings", "list_meeting_updates", "get_summary"})
                self.assertTrue(all(t.annotations.read_only_hint and not t.annotations.open_world_hint for t in advertised))
                self.assertEqual({t.name for t in (await lines.list_tools()).tools}, {"list_meetings", "search_meetings", "list_meeting_updates", "get_transcript", "get_follow_ups"})
                seen = (await self.call(reader, "list_meetings"))["meetings"]
                self.assertEqual([m["id"] for m in seen], [PRIMARY])
                self.assertEqual(set(seen[0]), {"id", "date", "title"})
                self.assertEqual({m["id"] for m in (await self.call(lines, "list_meetings"))["meetings"]}, {PRIMARY, OTHER})
                details = await self.call(reader, "get_summary", meeting_id=PRIMARY)
                self.assertEqual(set(details), {"meetingId", "summary"})
                self.assertIn("studio", details["summary"])
                for tool in ("list_actions", "get_transcript", "grant", "revoke", "changes", "clients", "import_snapshot"):
                    await self.denied(reader, tool, meeting_id=PRIMARY)
                await self.denied(lines, "get_summary", meeting_id=PRIMARY)
                denied = await self.denied(reader, "get_summary", meeting_id=OTHER)
                self.assertEqual(denied, await self.denied(reader, "get_summary", meeting_id="missing"))
                self.assertEqual(denied, await self.denied(reader, "get_summary", meeting_id=OTHER, grant_id=transcript))
                received = await self.call(lines, "get_transcript", meeting_id=PRIMARY)
                self.assertEqual(received["transcript"][0]["speaker"], "Speaker 1")
                self.assertIsNone((await self.call(lines, "get_transcript", meeting_id=OTHER))["transcript"])

                # Adding a future sample must not widen existing grants.
                opaque = "5c9479b0-1a44-4574-a72e-3b15d35466f3"
                sample = self.custom([{"id": opaque, "title": "Fictional event"}])
                self.command("import-snapshot", sample)
                await self.denied(reader, "get_summary", meeting_id=opaque)
                self.assertEqual((await self.call(reader, "list_meetings"))["meetings"], seen)

                # Rotate in the owner process while the original client is connected.
                new_id = self.grant("Local A", "read_summaries", meetings=(opaque,), replace=True)
                self.assertNotEqual(new_id, summary)
                await self.denied(reader, "list_meetings")
                await self.denied(reader, "get_summary", meeting_id=PRIMARY)
                async with self.client(new_id) as renewed:
                    self.assertIsNone((await self.call(renewed, "get_summary", meeting_id=opaque))["summary"])
                    await self.denied(renewed, "get_summary", meeting_id=PRIMARY)
                self.command("revoke", "Local B")
                await self.denied(lines, "get_transcript", meeting_id=PRIMARY)
                self.command("serve", "--grant-id", transcript, denied=True)
                self.assertEqual(self.command("clients")["clients"][0]["client"], "Local A")

        asyncio.run(asyncio.wait_for(exercise(), 40))

    def test_stdio_update_conflict_and_change_feed(self):
        self.load()
        first = self.grant("Writer A", *WRITE)
        second = self.grant("Writer B", *WRITE)
        viewer = self.grant("Reader", "read_actions", meetings=(PRIMARY, OTHER))
        update = {"meeting_id": PRIMARY, "action_id": ACTION, "expected_version": 1, "status": "in_progress"}

        async def exercise():
            async with self.client(first) as a, self.client(second) as b, self.client(viewer) as reader:
                tools = {t.name: t for t in (await a.list_tools()).tools}
                self.assertEqual(set(tools), {"list_meetings", "search_meetings", "list_meeting_updates", "list_actions", "update_action_status"})
                self.assertFalse(tools["update_action_status"].annotations.read_only_hint)
                self.assertNotIn("grant_id", tools["update_action_status"].input_schema["properties"])
                self.assertEqual((await self.call(a, "list_actions", meeting_id=PRIMARY))["actions"][0]["version"], 1)
                await self.denied(reader, "update_action_status", **update)
                await self.denied(a, "update_action_status", **dict(update, meeting_id=OTHER))
                await self.denied(a, "update_action_status", **dict(update, action_id="other"))
                await self.denied(a, "update_action_status", **dict(update, status="removed"))
                for bad in (True, "1", 1.0, -1, 0):
                    await self.denied(a, "update_action_status", **dict(update, expected_version=bad))
                self.assertEqual(self.command("changes")["changes"], [])

                # Independent OS processes issue competing updates to one row.
                results = await asyncio.gather(a.call_tool("update_action_status", update),
                                               b.call_tool("update_action_status", update))
                self.assertEqual(sum(r.is_error for r in results), 1)
                self.assertIn("Version conflict", next(r.content[0].text for r in results if r.is_error))
                item = (await self.call(reader, "list_actions", meeting_id=PRIMARY))["actions"][0]
                self.assertEqual((item["status"], item["version"]), ("in_progress", 2))
                other = (await self.call(reader, "list_actions", meeting_id=OTHER))["actions"][0]
                self.assertEqual((other["id"], other["status"], other["version"]), (ACTION, "open", 1))
                unchanged = await self.call(a, "update_action_status", **dict(update, expected_version=2))
                self.assertFalse(unchanged["changed"])
                self.assertEqual(unchanged["version"], 2)
                changed = await self.call(b, "update_action_status", **dict(update, status="done", expected_version=2))
                self.assertEqual(changed["version"], 3)
                self.command("revoke", "Writer A")
                await self.denied(a, "update_action_status", **dict(update, status="open", expected_version=3))
                await self.denied(a, "list_actions", meeting_id=PRIMARY)
            async with self.client(second) as restarted:
                stored = (await self.call(restarted, "list_actions", meeting_id=PRIMARY))["actions"][0]
                self.assertEqual((stored["status"], stored["version"]), ("done", 3))
                await self.call(restarted, "update_action_status", **dict(update, status="open", expected_version=3))

        asyncio.run(asyncio.wait_for(exercise(), 40))
        feed = self.command("changes")
        self.assertEqual(feed["schemaVersion"], 1)
        self.assertEqual([c["status"] for c in feed["changes"]], ["in_progress", "done", "open"])
        self.assertEqual(feed["nextSince"], 3)
        for seq, change in enumerate(feed["changes"], 1):
            self.assertEqual(set(change), {"sequence", "meetingId", "actionId", "status", "expectedVersion", "version", "changedAt"})
            self.assertEqual((change["sequence"], change["expectedVersion"], change["version"]), (seq, seq, seq + 1))
            self.assertIsNotNone(datetime.fromisoformat(change["changedAt"]).tzinfo)
        self.assertEqual(self.command("changes", "--since", "1")["changes"], feed["changes"][1:])
        self.assertEqual(self.command("changes", "--since", "3"), {"schemaVersion": 1, "changes": [], "nextSince": 3})
        self.command("changes", "--since", "-1", denied=True)

    def test_independent_checks_on_previously_bound_sessions(self):
        self.load()
        grant = self.grant("Local", "read_summaries")
        bound = store.Session(self.db, grant)
        with self.assertRaises(store.Rejected):
            bound.get_transcript(PRIMARY)
        with self.assertRaises(store.Rejected):
            bound.list_actions(PRIMARY)
        with self.assertRaises(store.Rejected):
            bound.update_action_status(PRIMARY, ACTION, "done", 1)
        self.command("revoke", "Local")
        self.grant("Local", "read_summaries")
        with self.assertRaises(store.Rejected):
            bound.get_summary(PRIMARY)
        self.assertEqual(json.loads((ROOT / "snapshot.schema.json").read_text()), store.Snapshot.model_json_schema())

    def test_change_paging_and_noninitial_import_version(self):
        mid = "55306519-0d48-45df-bd9b-0f58de035d2d"
        aid = "turn:७/task.0"
        source = self.custom([{"id": mid, "title": "Synthetic status history",
                               "date": "2026-12-19T16:20:00+05:30",
                               "actions": [{"id": aid, "title": "Review a draft", "version": 7}]}])
        self.command("import-snapshot", source)
        session = store.Session(self.db, self.grant("Writer", *WRITE, meetings=(mid,)))
        self.assertEqual(session.list_actions(mid)["actions"][0]["version"], 7)
        for i in range(501):
            session.update_action_status(mid, aid, "done" if i % 2 == 0 else "open", i + 7)
        page = self.command("changes")
        self.assertEqual((len(page["changes"]), page["nextSince"]), (500, 500))
        last = self.command("changes", "--since", page["nextSince"])
        self.assertEqual((len(last["changes"]), last["nextSince"]), (1, 501))
        change = last["changes"][0]
        self.assertEqual((change["meetingId"], change["actionId"], change["version"]), (mid, aid, 508))
        self.assertRegex(change["changedAt"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        feed_schema = json.loads((ROOT / "changes.schema.json").read_text())
        self.assertEqual(set(change), set(feed_schema["properties"]["changes"]["items"]["required"]))
        self.assertEqual(set(last), set(feed_schema["required"]))
        self.command("import-snapshot", source, denied=True)
        self.assertEqual(session.list_actions(mid)["actions"][0]["version"], 508)


if __name__ == "__main__":
    unittest.main(verbosity=2)
