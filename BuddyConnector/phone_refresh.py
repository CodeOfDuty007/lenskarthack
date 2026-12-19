"""Optional owner-configured, on-demand refresh. No timer or remote command."""
from __future__ import annotations

from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import threading

import store


STALE = ("Phone refresh failed. The previous copy may be stale. No meeting data returned. "
         "Check the paired phone and retry list_meetings before reading or proposing changes.")
FIRST = "Call list_meetings, search_meetings or list_meeting_updates to refresh the phone before reading this library."
DISCOVERY = {"list_meetings", "search_meetings", "list_meeting_updates"}


@contextmanager
def refresh_lock(database: Path):
    # Coordinate simultaneous discovery calls from different MCP clients.
    lock = database.with_name(database.name + ".refresh.lock")
    fd = os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise store.Rejected(STALE)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def bridge_environment():
    # Forward only Xcode, path and owner-configured bridge settings.
    allowed = ("HOME","PATH","TMPDIR","USER","LOGNAME","LANG","LC_ALL","DEVELOPER_DIR",
               "TOOLCHAINS","SDKROOT","BUDDY_DEVICE","BUDDY_BUNDLE_ID","BUDDY_PHONE_BUILD_DIR",
               "BUDDY_PRODUCT_SRC","BUDDY_IOS_SRC")
    env = {key:os.environ[key] for key in allowed if key in os.environ}
    env.setdefault("BUDDY_BUNDLE_ID","org.example.BuddyNotes")
    env["BUDDY_PYTHON"] = sys.executable
    return env


def pull(database: Path):
    # No arguments from the model. Never pass transcript data or raw script
    # diagnostics back through stdio. Only the documented counts are accepted.
    script = Path(__file__).resolve().parent / "phone" / "refresh.sh"
    if not script.is_file() or script.is_symlink():
        raise store.Rejected(STALE)
    with subprocess.Popen(
        [str(script), str(database.absolute())], stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        env=bridge_environment(), start_new_session=True,
    ) as process:
        try:
            output, _ = process.communicate(timeout=45)
        except subprocess.TimeoutExpired:
            # Give the bridge a chance to remove its temporary snapshot.
            for sig in (signal.SIGTERM,signal.SIGKILL):
                try:
                    os.killpg(process.pid,sig)
                except ProcessLookupError:
                    pass
                try:
                    process.communicate(timeout=2)
                    break
                except subprocess.TimeoutExpired:
                    continue
            raise store.Rejected(STALE) from None
        if process.returncode or len(output) > 4096:
            raise store.Rejected(STALE)
    counts = json.loads(output, object_pairs_hook=store.unambiguous)
    expected = {"schemaVersion", "meetings", "new", "removed", "preservedStatuses"}
    if (not isinstance(counts, dict) or set(counts) != expected or counts["schemaVersion"] != 1
            or not all(type(n) is int and n >= 0 for n in counts.values())):
        raise store.Rejected(STALE)


class OnDemand:
    def __init__(self, session: store.Session):
        self.session = session
        self.problem = FIRST
        self.mutex = threading.Lock()

    def before(self, method: str):
        with self.mutex:
            if method not in DISCOVERY:
                if self.problem:
                    raise store.Rejected(self.problem)
                return
            self.problem = STALE
            # Reject revoked grants before launching the owner script. Every
            # handler checks the grant again in its own post-refresh transaction.
            with store.transaction(self.session.path) as db:
                store.require(db, self.session.grant_id)
                if not db.execute("SELECT 1 FROM library").fetchone():
                    raise store.Rejected("Phone refresh requires a dedicated library database.")
            try:
                with refresh_lock(self.session.path):
                    pull(self.session.path)
            except BlockingIOError:
                raise store.Rejected("Another phone refresh is in progress. No data returned. Retry discovery.") from None
            except (OSError, ValueError, TypeError, subprocess.SubprocessError):
                raise store.Rejected(STALE) from None
            self.problem = None
