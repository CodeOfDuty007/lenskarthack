"""Private, single-phone state. All mutations share the meeting store's writer lock."""
from __future__ import annotations

import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import stat
import time

import store

PAIR_SECONDS = 600
CODE_SECONDS = 300
DEVICE_SECONDS = 180 * 86400
CONFLICT_SECONDS = 300

# Never run executescript() inside an open transaction. sqlite3 would commit it.
SCHEMA = (
    """CREATE TABLE remote_state(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), origin TEXT NOT NULL,
        pair_hash TEXT, pair_until INTEGER, device_hash TEXT, device_until INTEGER,
        approval_hash TEXT, approval_until INTEGER, attempts INTEGER,
        snapshot_version INTEGER, snapshot_hash TEXT,
        conflict_hash TEXT, conflict_revision INTEGER, conflict_until INTEGER)""",
    """CREATE TABLE phone_actions(
        meeting_id TEXT, action_id TEXT, version INTEGER, status TEXT,
        PRIMARY KEY(meeting_id,action_id))""",
    """CREATE TABLE version_offsets(
        meeting_id TEXT, action_id TEXT, offset INTEGER,
        PRIMARY KEY(meeting_id,action_id))""",
    """CREATE TABLE oauth_clients(
        id TEXT PRIMARY KEY, name TEXT, metadata TEXT, secret_hash TEXT, created INTEGER)""",
    """CREATE TABLE oauth_flows(
        cookie_hash TEXT PRIMARY KEY, csrf_hash TEXT, client_id TEXT REFERENCES oauth_clients(id)
        ON DELETE CASCADE, params TEXT, expires INTEGER)""",
    """CREATE TABLE oauth_codes(
        code_hash TEXT PRIMARY KEY, grant_id TEXT UNIQUE REFERENCES grants(id) ON DELETE CASCADE,
        params TEXT, expires INTEGER)""",
    """CREATE TABLE oauth_tokens(
        grant_id TEXT PRIMARY KEY REFERENCES grants(id) ON DELETE CASCADE,
        access_hash TEXT UNIQUE, access_until INTEGER, refresh_hash TEXT UNIQUE,
        refresh_until INTEGER, family_until INTEGER, scope TEXT)""",
    """CREATE TABLE oauth_spent(
        refresh_hash TEXT PRIMARY KEY, grant_id TEXT REFERENCES grants(id) ON DELETE CASCADE)""",
)


class Problem(Exception):
    """Only static, public-safe error codes cross the HTTP boundary."""
    def __init__(self, status: int, code: str):
        self.status = status
        self.code = code


def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def now() -> int:
    return int(time.time())


def secret() -> str:
    return secrets.token_urlsafe(32)


def check_private_location(path: Path) -> None:
    if not path.is_absolute() or path.resolve().is_relative_to(Path(__file__).resolve().parents[1]):
        raise store.Rejected("Use an absolute path in a private directory outside the checkout.")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.parent.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise store.Rejected("Use an owner-only directory (mode 0700).")


def clear_phone(db) -> None:
    # The remote database is a disposable cache, never a source for the phone.
    db.execute("DELETE FROM grants")
    db.execute("DELETE FROM oauth_clients")
    for table in ("phone_actions", "version_offsets", "changes", "retired", "actions", "meetings", "events"):
        db.execute(f"DELETE FROM {table}")
    db.execute("INSERT OR REPLACE INTO remote_state(singleton,origin) SELECT 1,origin FROM remote_state")


def phone_active(db) -> bool:
    return bool(db.execute("SELECT 1 FROM remote_state WHERE device_until>?", (now(),)).fetchone())


def require_device(db, token: str) -> None:
    row = db.execute("SELECT device_hash FROM remote_state WHERE device_until>?", (now(),)).fetchone()
    if not row or not hmac.compare_digest(row[0], digest(token)):
        raise Problem(401, "invalid_device")


def revoke(db, client_id: str) -> None:
    db.execute("DELETE FROM grants WHERE client=?", (client_id,))
    db.execute("DELETE FROM oauth_flows WHERE client_id=?", (client_id,))


def revision(db) -> int:
    # Acknowledged changes are compacted, but AUTOINCREMENT never reuses a sequence.
    row = db.execute("SELECT seq FROM sqlite_sequence WHERE name='changes'").fetchone()
    return row[0] if row else 0


def status(db) -> dict:
    rows = db.execute("""SELECT c.id,c.name,g.scopes FROM grants g
        JOIN oauth_clients c ON g.client=c.id
        LEFT JOIN oauth_tokens t ON t.grant_id=g.id
        LEFT JOIN oauth_codes a ON a.grant_id=g.id
        WHERE t.access_until>? OR t.refresh_until>? OR a.expires>?
        ORDER BY c.name,c.id""", (now(), now(), now()))
    return {"clients": [{"id": row["id"], "name": row["name"], "scopes": json.loads(row["scopes"])}
                        for row in rows], "revision": revision(db)}


def pending(db) -> dict:
    updates = [dict(row) for row in db.execute("""SELECT meeting_id AS meetingId,
        action_id AS actionId,status,expected_version AS expectedVersion,version
        FROM changes ORDER BY sequence""")]
    return {**status(db), "updates": updates}


class Service:
    def __init__(self, path: Path, origin: str):
        check_private_location(path)
        self.path = path
        self.origin = origin
        self.resource = origin + "/mcp"
        fresh = not path.exists()
        with store.transaction(path, create=True, writing=True) as db:
            if fresh:
                for statement in SCHEMA:
                    db.execute(statement)
                db.execute("INSERT INTO remote_state(singleton,origin) VALUES (1,?)", (origin,))
                db.execute("INSERT INTO library VALUES (1)")
            elif not db.execute("SELECT 1 FROM sqlite_master WHERE name='remote_state'").fetchone():
                raise store.Rejected("Choose a dedicated new database for this phone service.")
            elif db.execute("SELECT origin FROM remote_state").fetchone()[0] != origin:
                raise store.Rejected("Origin changed. Use the original origin or a new dedicated database.")

    def stage(self, path: Path) -> None:
        check_private_location(path)
        code = secret()
        with store.transaction(self.path, writing=True) as db:
            if phone_active(db):
                raise store.Rejected("A phone is already paired. Restart without --pair-file.")
            if db.execute("SELECT device_hash FROM remote_state").fetchone()[0]:
                # An expired device still owns the previous contents.
                raise store.Rejected("Disconnect the expired phone before pairing again.")
            db.execute("UPDATE remote_state SET pair_hash=?,pair_until=?", (digest(code), now()+PAIR_SECONDS))
            fd = os.open(path, os.O_EXCL | os.O_CREAT | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                json.dump({"server": self.origin, "code": code}, output)

    def pair(self, code: str) -> dict:
        token = secret()
        with store.transaction(self.path, writing=True) as db:
            changed = db.execute("""UPDATE remote_state SET device_hash=?,device_until=?,
                pair_hash=NULL,pair_until=NULL WHERE device_hash IS NULL AND pair_until>? AND pair_hash=?""",
                (digest(token), now()+DEVICE_SECONDS, now(), digest(code))).rowcount
            if changed != 1:
                raise Problem(401, "invalid_pairing")
        return {"deviceToken": token}

    def phone(self, operation: str, token: str, data: dict) -> dict:
        with store.transaction(self.path, writing=operation != "status") as db:
            require_device(db, token)
            if operation == "status":
                return status(db)
            if operation == "code":
                code = f"{secrets.randbelow(100_000_000):08d}"
                db.execute("UPDATE remote_state SET approval_hash=?,approval_until=?,attempts=5",
                           (digest(code), now()+CODE_SECONDS))
                return {"code": code, "expiresIn": CODE_SECONDS}
            if operation == "revoke":
                revoke(db, data["id"])
            elif operation == "disconnect":
                clear_phone(db)
            else:
                raise Problem(404, "unknown_operation")
            return {"ok": True}

    def sync(self, token: str, raw: bytes, version: int | None, prefer_phone: bool) -> dict:
        try:
            snapshot = store.parse_snapshot(raw, aggregate=True)
        except store.Rejected:
            raise Problem(400, "invalid_snapshot") from None
        # Key order, whitespace and optional nulls have no effect on retries.
        fingerprint = digest(snapshot.model_dump_json())
        with store.transaction(self.path, writing=True) as db:
            require_device(db, token)
            state = db.execute("SELECT * FROM remote_state").fetchone()
            last = state["snapshot_version"]
            last_seen = state["conflict_hash"] or state["snapshot_hash"]
            if last is not None and (version is None or version < last or
                                    (version == last and fingerprint != last_seen)):
                raise Problem(409, "stale_snapshot")
            if fingerprint == state["snapshot_hash"]:
                # This phone state was validated and applied before. Only remote
                # edits may have accumulated. Avoid rewriting the entire library.
                db.execute("UPDATE remote_state SET snapshot_version=?,conflict_hash=NULL", (version,))
                return pending(db)
            actions = {(m.id, a.id): a for m in snapshot.meetings for a in m.actions}
            conflicts = _check_versions(db, actions)
            # A confirmation cannot discard edits made while the owner was deciding.
            confirmed = (prefer_phone and state["conflict_hash"] == fingerprint
                         and state["conflict_revision"] == revision(db) and state["conflict_until"] > now())
            if conflicts and not confirmed:
                db.execute("""UPDATE remote_state SET snapshot_version=?,conflict_hash=?,
                           conflict_revision=?,conflict_until=?""",
                           (version, fingerprint, revision(db), now()+CONFLICT_SECONDS))
            else:
                # An agent may have seen v2=done while the phone independently chose
                # v2=open. Give the agent v3 on resolution so a stale conditional write
                # for v2 cannot succeed. The phone keeps its own exact ledger version.
                for key in conflicts:
                    row = db.execute("SELECT version FROM actions WHERE meeting_id=? AND id=?", key).fetchone()
                    extra = row["version"] + 1 - actions[key].version
                    db.execute("""INSERT INTO version_offsets VALUES (?,?,?) ON CONFLICT(meeting_id,action_id)
                        DO UPDATE SET offset=offset+excluded.offset""", (*key, extra))
                store.apply_library(db, snapshot, prefer_phone=conflicts)
                if db.execute("""SELECT 1 FROM actions a JOIN version_offsets v
                    ON v.meeting_id=a.meeting_id AND v.action_id=a.id WHERE a.version+v.offset>?""",
                    (store.MAX_VERSION,)).fetchone():
                    raise Problem(409, "version_limit")
                db.execute("UPDATE remote_state SET snapshot_version=?,snapshot_hash=?,conflict_hash=NULL",
                           (version, fingerprint))
                db.execute("DELETE FROM phone_actions")
                db.executemany("INSERT INTO phone_actions VALUES (?,?,?,?)",
                               ((*key, a.version, a.status) for key, a in actions.items()))
                db.executemany("DELETE FROM changes WHERE meeting_id=? AND action_id=?", conflicts)
                db.execute("""DELETE FROM changes WHERE NOT EXISTS (
                    SELECT 1 FROM phone_actions p WHERE p.meeting_id=changes.meeting_id
                    AND p.action_id=changes.action_id AND p.version<changes.version)""")
                return pending(db)
        # Persist the version and confirmation challenge, never a partial merge.
        raise Problem(409, "status_conflict")


def _check_versions(db, incoming) -> set:
    """Validate each action against the phone's last accepted state and queued edits."""
    conflicts = set()
    previous = {(r[0], r[1]): (r[2], r[3]) for r in db.execute("SELECT * FROM phone_actions")}
    for row in db.execute("SELECT * FROM retired"):
        key = (row[0], row[1])
        if key in incoming and key not in previous and incoming[key].version <= row[2]:
            raise Problem(409, "retired_action")
    for key, action in incoming.items():
        if key not in previous:
            continue
        version, status = previous[key]
        if action.version < version:
            raise Problem(409, "stale_action")
        if action.version == version and action.status != status:
            conflicts.add(key)
    for row in db.execute("SELECT * FROM changes ORDER BY sequence"):
        key = (row["meeting_id"], row["action_id"])
        action = incoming.get(key)
        if action is None:
            continue  # A phone deletion also cancels its queued edits.
        if row["expected_version"] != previous[key][0] or row["version"] != row["expected_version"]+1:
            raise Problem(409, "missing_update")
        previous[key] = (row["version"], row["status"])
        if row["version"] == action.version and row["status"] != action.status:
            conflicts.add(key)
    return conflicts
