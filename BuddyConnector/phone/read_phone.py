"""One explicitly requested, read-only transfer. Never log device, file or meeting details."""
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
DEFAULT_APP = "org.example.BuddyNotes"
BUNDLE_ID = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+", re.ASCII)
SUPPORT = "Library/Application Support"


def app_domain():
    bundle = os.environ.get("BUDDY_BUNDLE_ID",DEFAULT_APP)
    if len(bundle)>255 or not BUNDLE_ID.fullmatch(bundle):
        raise ValueError("Invalid app bundle identifier.")
    return ["--domain-type","appDataContainer","--domain-identifier",bundle]


COUNTS = {"schemaVersion", "meetings", "new", "removed", "preservedStatuses"}
RECORD = re.compile(r"[a-fA-F\d]{8}-(?:[a-fA-F\d]{4}-){3}[a-fA-F\d]{12}\.json", re.ASCII)


def require(ok):
    if not ok:
        raise ValueError("Verification failed")


def run(command, timeout=15):
    return subprocess.run(command, check=True, timeout=timeout, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout


class Phone:
    def __init__(self, device, root):
        self.device, self.root = device, root
        self.domain = app_domain()

    def command(self, *args, limit=6):
        result = self.root / "transfer.json"
        result.unlink(missing_ok=True)
        run(["xcrun", "devicectl", "device", *args, "--device", self.device, "--timeout", str(limit),
             "--quiet", "--json-output", result],timeout=limit+3)
        payload = json.loads(result.read_bytes())
        require(payload.get("info", {}).get("outcome", "success") == "success")
        if args[:2] == ("copy","from"):
            # Some Xcode releases report success without a result payload.
            # receive() and transfer() also verify every local output.
            require(payload.get("info",{}).get("outcome") == "success")
            return {}
        require(isinstance(payload.get("result"),dict))
        return payload["result"]

    def check_access(self):
        state = self.command("info","lockState")
        explicit = False
        for key in ("locked","isLocked","deviceLocked","deviceIsLocked","isDeviceLocked","lockState","deviceLockState"):
            if key in state:
                value = state[key]
                require(value is False or (isinstance(value,str) and value.lower() == "unlocked"))
                explicit = True
        if "unlockedSinceBoot" in state:
            require(state["unlockedSinceBoot"] is True)
        if explicit:
            return True
        # Xcode 27 can report passcode policy and first unlock only. Neither
        # asserts current unlock. Require a complete, verified protected read.
        require(state.get("unlockedSinceBoot") is True and type(state.get("passcodeRequired")) is bool)
        return False

    def inventory(self):
        files = self.command("info", "files", *self.domain, "--subdirectory", SUPPORT, "--recurse")["files"]
        require(isinstance(files,list))
        items = {}
        directory = False
        for item in files:
            name = item["name"].rstrip("/")
            resources = item.get("resources",{})
            if name == "BuddyMeetings":
                require(not directory and resources.get("isSymbolicLink",False) is False
                        and resources.get("isDirectory",True) is True)
                directory = True
                continue
            if name.startswith("BuddyMeetings/"):
                require(RECORD.fullmatch(name[len("BuddyMeetings/"):]) is not None)
            elif name != "BuddyBetaTasks/state-v1.json":
                continue
            require(name not in items and resources.get("isSymbolicLink",False) is False
                    and resources.get("isReadable",True) is True and resources.get("isDirectory",False) is False)
            require(item.get("relativePath",name)==name)
            # Exclude last-access dates, which reading a file can change.
            fields = {}
            for src in [item, item.get("metadata"), item.get("resources")]:
                if isinstance(src,dict):
                    for k in ("fileSize", "size", "modificationDate", "contentModificationDate", "modificationTime","lastModDate"):
                        if k in src:
                            fields[k] = src[k]
            size = fields.get("fileSize",fields.get("size"))
            require(type(size) is int and size>0)
            items[name] = fields
        require(directory)
        return items

    def receive(self, name):
        dest = self.root / name
        dest.parent.mkdir(mode=0o700,exist_ok=True)
        self.command("copy","from",*self.domain,"--source",SUPPORT+"/"+name,"--destination",dest,limit=12)
        require(dest.exists() and not dest.is_symlink())

    def transfer(self):
        explicit = self.check_access()
        before = self.inventory()
        self.receive("BuddyMeetings")
        if "BuddyBetaTasks/state-v1.json" in before:
            self.receive("BuddyBetaTasks/state-v1.json")
        records = self.root / "BuddyMeetings"
        require(records.is_dir())
        names = {"BuddyMeetings/"+p.name for p in records.iterdir()}
        require(names == {k for k in before if k.startswith("BuddyMeetings/")})
        for name, meta in before.items():
            file = self.root/name
            require(file.is_file() and not file.is_symlink() and file.stat().st_size > 0)
            for key in ("fileSize","size"):
                if key in meta:
                    require(type(meta[key]) is int and meta[key] == file.stat().st_size)
            if name.startswith("BuddyBetaTasks/"):
                require(isinstance(json.loads(file.read_bytes()),dict))
        require(before == self.inventory())
        explicit_after = self.check_access()
        # A legacy explicit unlock can verify an empty directory. With the
        # policy-only format require protected content, never clear on silence.
        require(names or (explicit and explicit_after))
        return records, len(names)


def refresh(device, db):
    require(device.strip() and db.name and not db.is_symlink())
    app_domain()  # Validate before invoking any developer tools.
    cache = Path(os.environ.get("BUDDY_PHONE_BUILD_DIR") or
                 Path.home()/"Library/Caches/BuddyConnector/phone")
    # Serialize transfers per database so a slow old read cannot replace a fresh one.
    lock = db.with_name("."+db.name+".refresh.lock")
    with os.fdopen(os.open(lock,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600),"r+b") as guard:
        fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB)
        run(["/bin/bash",HERE/"compile.sh"],timeout=120)
        with TemporaryDirectory(prefix="buddy-transfer-") as tmp:
            root = Path(tmp)
            directory, n = Phone(device, root).transfer()
            snapshot = root/"snapshot.json"
            checked = json.loads(run([cache/"library-snapshot",directory,snapshot],timeout=90))
            require(checked["meetings"] == n and snapshot.stat().st_size == checked["bytes"])
            # Sole database mutation. The connector verifies schema, grants and
            # action versions and commits the complete replacement atomically.
            result = json.loads(run([sys.executable,"-B",HERE.parent/"buddy.py",
                                     "--db",db,"import-library",snapshot],timeout=30))
            require(set(result)==COUNTS and result["schemaVersion"] == 1 and result["meetings"] == n)
            require(all(type(v) is int and v>=0 for v in result.values()))
            return result


def interrupted(*unused):
    raise KeyboardInterrupt


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        output = refresh(sys.argv[1], Path(sys.argv[2]).expanduser().absolute())
    except (Exception,KeyboardInterrupt):
        print("Refresh unavailable. Check the unlocked paired device, app library and local database.",file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps(output,separators=(",",":")))
