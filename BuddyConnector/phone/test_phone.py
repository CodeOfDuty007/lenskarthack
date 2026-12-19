"""Synthetic only. A stub xcrun is mandatory before refresh.sh is called."""
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
FAKE = r'''#!/usr/bin/env python3
from pathlib import Path
import sys, os, json, shutil
a = sys.argv[1:]
assert a[:2] == ["devicectl", "device"] and a[a.index("--device")+1] == "test-only"
base = Path(os.environ["MOCK_PHONE"])
case = os.environ.get("SCENARIO")
out = Path(a[a.index("--json-output")+1])
if a[2:4] == ["info","lockState"]:
    result = {"locked":case=="locked"}
    if case=="unknown": result={}
    if case in ("modern","never-unlocked","size-mismatch","changed","modern-empty","lock-failure"):
        if case=="lock-failure": sys.exit(1)
        result={"passcodeRequired": True,"unlockedSinceBoot":case!="never-unlocked"}
else:
    assert a[a.index("--domain-identifier")+1] == os.environ["EXPECTED_BUNDLE"]
    assert a[a.index("--domain-type")+1] == "appDataContainer"
    if a[2:4]==["info","files"]:
        assert a[a.index("--subdirectory")+1]=="Library/Application Support"
        rows=[]
        for part in ["BuddyMeetings","BuddyBetaTasks"]:
            folder = base/part
            if not folder.exists(): continue
            rows.append({"name":part,"metadata":{},"relativePath":part,"resources":{}})
            for file in folder.iterdir():
                metadata={"fileSize":file.stat().st_size}
                if case in ("modern","size-mismatch","changed","modern-empty"):
                    metadata={"size":file.stat().st_size + (1 if case=="size-mismatch" else 0),
                              "lastModDate": "after" if case=="changed" and (out.parent/"BuddyMeetings").exists() else "before"}
                rows.append({"name":part+"/"+file.name,"metadata":metadata,
                             "resources":{"isReadable":True,"isDirectory":False,"isSymbolicLink":False}})
        result={"files":rows if case!="missing" else []}
    else:
        assert a[2:4]==["copy","from"]
        name=a[a.index("--source")+1].removeprefix("Library/Application Support/")
        assert name in ["BuddyMeetings","BuddyBetaTasks/state-v1.json"]
        dest=Path(a[a.index("--destination")+1])
        if name=="BuddyMeetings":
            if case=="partial":
                dest.mkdir()
            else:
                shutil.copytree(base/name,dest)
            if case=="corrupt":
                item=next(dest.iterdir())
                item.write_bytes(b"x"*item.stat().st_size)
        elif case=="ledger-error":
            print("never-print-transcript-or-phone-data",file=sys.stderr)
            sys.exit(1)
        else:
            shutil.copyfile(base/name,dest)
        result={}
out.write_text(json.dumps({"info":{"outcome":"success"},"result":result}))
'''

def run():
    with TemporaryDirectory(prefix="synthetic-library-") as tmp:
        root=Path(tmp)
        cache=Path(os.environ["BUDDY_PHONE_BUILD_DIR"]) if "BUDDY_PHONE_BUILD_DIR" in os.environ else root/"cache"
        env={**os.environ,"BUDDY_PHONE_BUILD_DIR":str(cache),"BUDDY_DEVICE":"test-only",
             "BUDDY_PYTHON":os.environ.get("BUDDY_PYTHON",sys.executable),"MOCK_PHONE":str(root)}
        env.pop("BUDDY_BUNDLE_ID",None)
        env["EXPECTED_BUNDLE"]="org.example.BuddyNotes"
        subprocess.run([HERE/"compile.sh"],env=env,check=True)
        subprocess.run([HERE/"compile.sh","--tests"],env=env,check=True)
        subprocess.run([cache/"library-snapshot-tests",root],check=True)
        stub=root/"xcrun"
        stub.write_text(FAKE)
        stub.chmod(0o700)
        env.update(PATH=str(root)+os.pathsep+os.environ["PATH"],TMPDIR=tmp)
        assert shutil.which("xcrun",path=env["PATH"])==str(stub)
        db=root/"Synthetic local.sqlite"
        def refresh(case, two=False):
            args=[HERE/"refresh.sh"]+(["test-only"] if two else [])+[db]
            result=subprocess.run(args,cwd=root,env={**env,"SCENARIO":case},capture_output=True)
            assert not list(root.glob("buddy-transfer-*"))
            assert b"never-print" not in result.stderr+result.stdout
            if case not in ("ok","modern"):
                assert result.returncode!=0 and not result.stdout, case
                return
            assert result.returncode==0,result.stderr
            counts=json.loads(result.stdout)
            assert set(counts)=={"schemaVersion","meetings","new","removed","preservedStatuses"}
            assert all(type(v) is int for v in counts.values())
            return counts
        assert refresh("ok",two=True)["new"]==4
        for invalid in ("", "org..example","../invalid","-bad.domain","example.app/other","bad_id.Test","org.example.app\n"):
            env["BUDDY_BUNDLE_ID"]=invalid
            refresh("invalid")
        env.update(BUDDY_BUNDLE_ID="org.example.Sample-Beta19",EXPECTED_BUNDLE="org.example.Sample-Beta19")
        assert refresh("ok")["new"]==0
        assert refresh("modern")["new"]==0
        with sqlite3.connect(db) as con:
            assert con.execute("select count(*) from actions where status='done' and version=2").fetchone()==(1,)
        old=db.read_bytes()
        for case in ("locked","unknown","missing","partial","corrupt","ledger-error","never-unlocked","lock-failure","size-mismatch","changed"):
            refresh(case)
            assert db.read_bytes()==old,case
        (root/"BuddyBetaTasks").rename(root/"Unused")
        assert refresh("ok")["meetings"]==4
        (root/"BuddyMeetings").rename(root/"Prior")
        (root/"BuddyMeetings").mkdir()
        refresh("modern-empty")
        assert refresh("ok")["removed"]==4
        assert refresh("ok")["meetings"]==0
        print("PASS · transfer stub, owner DB, count-only output, idempotence, locked/unknown/missing/partial/corrupt/ledger failure, absent ledger and verified empty library")

if __name__=="__main__":
    run()
