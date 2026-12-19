"""Fictional aggregate, SDK stdio and short-lived loopback only. No real data."""
import asyncio
import json
import os
from pathlib import Path
import tempfile
import socket
import subprocess
import sys
import time
import unittest

import httpx2
from mcp.client import Client
from mcp.client.stdio import StdioServerParameters
from mcp.client.streamable_http import streamable_http_client
import store

ROOT = Path(__file__).resolve().parent
def fake(id,word,day):
    return {"id":id,"date":f"2026-12-{day:02}T09:00:00Z","title":f"Sample {id}","summary":f"Plan {word}",
            "transcript":[{"id":"turn-1","speaker":"Reader","text":f"Private {word} tablet नई"}],
            "actions":[{"id":"same-id","owner":"Test owner","title":"Assemble "+word,"due":"Friday"}]}


class LibraryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = self.root/"notes library.sqlite"
        self.file = self.root/"aggregate.json"
        self.prefix = [sys.executable,"-B",str(ROOT/"buddy.py"),"--db",str(self.db)]
        self.a = fake("left","amber",17)
        self.b = fake("right","blue",18)
        self.refresh([])
        self.grant = store.provision(self.db,"All",[],list(store.SCOPES),False,all_meetings=True)["grantId"]

    def refresh(self,items):
        temp=self.file.with_suffix(".new")
        temp.write_text(json.dumps({"schemaVersion":1,"meetings":items}))
        os.replace(temp,self.file)
        return store.import_library(self.db,self.file)

    async def tool(self,app,name,**args):
        reply=await app.call_tool(name,args)
        self.assertFalse(reply.is_error)
        return reply.structured_content

    def test_stdio_live_scope_and_cursor(self):
        params = StdioServerParameters(command=sys.executable,args=[*self.prefix[1:],"serve","--grant-id",self.grant])
        async def drive():
            async with Client(params,read_timeout_seconds=12) as app:
                def call(name,**args): return self.tool(app,name,**args)
                self.assertTrue({"search_meetings","list_meeting_updates","list_meetings","list_actions",
                                      "get_summary","get_transcript","update_action_status"} <=
                                {t.name for t in (await app.list_tools()).tools})
                self.assertEqual((await call("list_meetings"))["meetings"],[])
                self.refresh([self.a])
                self.assertEqual(len((await call("list_meetings"))["meetings"]),1)
                self.refresh([self.b,self.a])
                self.refresh([self.a,self.b])
                self.assertEqual([x["id"] for x in (await call("list_meetings"))["meetings"]],["right","left"])
                page = await call("list_meeting_updates",limit=1)
                self.assertEqual((page["hasMore"],page["nextSince"]),(True,1))
                self.assertEqual(page["updates"][0]["event"],"upsert")
                self.assertEqual((await call("list_meeting_updates",since=1))["nextSince"],2)
                matched = (await call("search_meetings",query="BLUE नई"))["meetings"]
                self.assertEqual([(i["id"],i["field"],i["sourceId"]) for i in matched],[("right","transcript","turn-1")])
                self.assertEqual((await call("search_meetings",query="amber blue"))["meetings"],[])
                self.assertEqual((await call("search_meetings",query="tablet",limit=1))["meetings"][0]["id"],"right")
                for bad in [{"limit":0},{"limit":51},{"limit":"4"},{"limit":True}]:
                    self.assertTrue((await app.call_tool("search_meetings",dict(query="tablet",**bad))).is_error)
                self.assertEqual((await call("get_summary",meeting_id="right"))["summary"],"Plan blue")
                self.assertIn("amber",(await call("get_transcript",meeting_id="left"))["transcript"][0]["text"])
                data = dict(meeting_id="left",action_id="same-id",status="done",expected_version=1)
                self.assertEqual((await call("update_action_status",**data))["version"],2)
                self.assertTrue((await app.call_tool("update_action_status",data)).is_error)
                self.assertFalse((await call("update_action_status",**dict(data,expected_version=2)))["changed"])
                self.refresh([self.b,self.a])
                self.assertEqual((await call("list_actions",meeting_id="left"))["actions"][0]["status"],"done")
                self.assertEqual((await call("list_actions",meeting_id="right"))["actions"][0]["version"],1)
                self.b["summary"]="Changed decision"
                self.refresh([self.b,self.a])
                self.refresh([self.b,self.a])
                self.assertEqual((await call("search_meetings",query="changed"))["meetings"][0]["id"],"right")
                self.refresh([self.b])
                for name in ("get_summary","get_transcript","list_actions"):
                    self.assertTrue((await app.call_tool(name,{"meeting_id":"left"})).is_error)
                self.assertEqual((await call("search_meetings",query="amber"))["meetings"],[])
                updates=await call("list_meeting_updates",since=2)
                self.assertEqual([(u["event"],u["meetingId"]) for u in updates["updates"]],
                                 [("status","left"),("upsert","right"),("delete","left")])
                self.assertNotIn('Changed decision',json.dumps(updates))
                self.assertIsNone(updates["updates"][-1]["title"])
                self.assertEqual((await call("list_meeting_updates",since=5))["updates"],[])
                store.revoke(self.db,"All")
                self.assertTrue((await app.call_tool("list_meeting_updates",{})).is_error)
                self.assertTrue((await app.call_tool("search_meetings",{"query":"blue"})).is_error)
        asyncio.run(asyncio.wait_for(drive(),50))

    def test_scoped_no_lost_edit_or_cross_join(self):
        self.refresh([self.a])
        fixed = store.provision(self.db,"Fixed",["left"],["read_summaries"],False)["grantId"]
        client=store.Session(self.db,fixed)
        self.refresh([self.a,self.b])
        self.assertEqual(client.search_meetings("tablet")["meetings"],[])
        self.assertEqual(client.search_meetings("blue")["meetings"],[])
        self.assertEqual(client.search_meetings("Assemble")["meetings"],[])
        self.assertEqual(client.search_meetings("amber")["meetings"][0]["field"],"summary")
        server=store.Session(self.db,self.grant)
        with self.assertRaises(store.Rejected): self.refresh([dict(self.a,actions=self.b["actions"])])
        self.assertEqual(len(server.list_meetings()["meetings"]),2)
        with self.assertRaises(store.Rejected): self.refresh([self.a,self.a])
        self.assertEqual(server.list_meeting_updates()["nextSince"],2)
        server.update_action_status("left","same-id","done",1)
        incoming=dict(self.a,actions=[dict(self.a["actions"][0],status="in_progress",version=2)])
        with self.assertRaises(store.Rejected): self.refresh([self.b,incoming])
        incoming["actions"][0]["version"]=3
        self.refresh([self.b,incoming])
        self.assertEqual(server.list_actions("left")["actions"][0]["version"],3)
        self.assertEqual(server.list_meeting_updates(3)["updates"][0]["event"],"status")
        self.refresh([])
        self.assertEqual(server.list_meetings()["meetings"],[])
        self.assertEqual([u["meetingId"] for u in client.list_meeting_updates()["updates"]],["left"])
        self.refresh([self.a])
        self.assertEqual(client.list_meetings()["meetings"],[])
        self.assertEqual(server.list_actions("left")["actions"][0]["version"],4)
        with self.assertRaises(store.Rejected): server.update_action_status("left","same-id","done",3)
        self.assertEqual(store.Session(self.db,self.grant).list_meeting_updates(6)["nextSince"],7)

    @unittest.skipUnless(os.getenv("BUDDY_TEST_LOOPBACK") == "1", "Opt-in loopback only")
    def test_loopback_bearer(self):
        self.refresh([self.a])
        with socket.socket() as sock:
            sock.bind(("127.0.0.1",0))
            port=sock.getsockname()[1]
        url=f"http://127.0.0.1:{port}/mcp"
        proc=subprocess.Popen([*self.prefix,"serve","--client-label","All","--http","--port",str(port)],
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
        async def drive():
            async with httpx2.AsyncClient(trust_env=False,timeout=4) as probe:
                for _ in range(90):
                    try:
                        r=await probe.get(url)
                        break
                    except httpx2.ConnectError:
                        await asyncio.sleep(0.1)
                else: self.fail("loopback unavailable")
                self.assertEqual(r.status_code,401)
                self.assertEqual((await probe.get(url,headers={"Authorization":"Bearer incorrect"})).status_code,401)
            async with httpx2.AsyncClient(trust_env=False,headers={"Authorization":"Bearer "+self.grant}) as http:
                async with Client(streamable_http_client(url,http_client=http),read_timeout_seconds=12) as app:
                    results=await self.tool(app,"search_meetings",query="amber")
                    self.assertEqual([item["id"] for item in results["meetings"]],["left"])
                store.revoke(self.db,"All")
                self.assertEqual((await http.get(url)).status_code,403)
        try:
            asyncio.run(asyncio.wait_for(drive(),25))
        finally:
            proc.terminate()
            proc.wait(timeout=8)

if __name__=="__main__":
    unittest.main(verbosity=2)
