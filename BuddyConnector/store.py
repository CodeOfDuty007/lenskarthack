"""Owner-only snapshot import and grant administration. No networking."""
from __future__ import annotations

import json
import hashlib
import os
import sqlite3
import stat
import unicodedata
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Annotated, Literal
from uuid import uuid4

from pydantic import AfterValidator, BaseModel, ConfigDict, Field, StringConstraints

SCOPES = ("read_summaries", "read_transcripts", "read_actions", "update_action_status")
MAX_VERSION = 9_007_199_254_740_991  # Exact JSON integer for clients using IEEE doubles.
LIBRARY_BYTES = 64 * 1024 * 1024
MAX_BYTES = 4 * 1024 * 1024
APP_ID = 0x424E4F54
DENIED = "Access denied or item unavailable."


class Rejected(Exception):
    """Messages can be shown directly. Never include speech or paths."""


def identifier(value: str) -> str:
    if not 0 < len(value) <= 256 or value.strip() != value or not value.isprintable():
        raise ValueError("Invalid ID")
    return value


Identifier = Annotated[str, StringConstraints(strict=True, min_length=1, max_length=256), AfterValidator(identifier)]
Version = Annotated[int, Field(strict=True, ge=1, le=MAX_VERSION)]
Status = Literal["open", "in_progress", "done"]
Title = Annotated[str, StringConstraints(max_length=512, pattern=r"\S")]


class Input(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


class Line(Input):
    id: Identifier
    speaker: Annotated[str, Field(max_length=256)] | None = None
    text: Annotated[str, Field(min_length=1, max_length=32_768)]


class Action(Input):
    id: Identifier
    title: Title
    owner: Annotated[str, Field(max_length=256)] | None = None
    due: Annotated[str, Field(max_length=256)] | None = None
    status: Status = "open"
    version: Version = 1


class Meeting(Input):
    id: Identifier
    title: Title
    date: Annotated[str, Field(min_length=1, max_length=64)] | None = None
    summary: Annotated[str, Field(max_length=65_536)] | None = None
    transcript: Annotated[list[Line], Field(max_length=10_000)] | None = None
    actions: Annotated[list[Action], Field(max_length=1_000)] = Field(default_factory=list)


class Snapshot(Input):
    schemaVersion: Literal[1]
    meetings: Annotated[list[Meeting], Field(min_length=1, max_length=100)]


class Library(Input):
    schemaVersion: Literal[1]
    meetings: Annotated[list[Meeting], Field(max_length=2000)]


Query = Annotated[str, Field(min_length=1, max_length=256)]
Limit = Annotated[int, Field(strict=True, ge=1, le=50)]
Cursor = Annotated[int, Field(strict=True, ge=0, le=MAX_VERSION)]


def unique(values) -> bool:
    return len(values) == len({item.id for item in values})


def unambiguous(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Duplicate field")
    return result


def read_snapshot(path: Path, *, aggregate=False) -> Snapshot | Library:
    try:
        if not path.is_file() or path.is_symlink():
            raise Rejected("Select a local JSON snapshot.")
        maximum = LIBRARY_BYTES if aggregate else MAX_BYTES
        with path.open("rb") as stream:
            raw = stream.read(maximum + 1)
        return parse_snapshot(raw, aggregate=aggregate)
    except OSError:
        raise Rejected("Cannot read snapshot.") from None


def parse_snapshot(raw: bytes, *, aggregate=False) -> Snapshot | Library:
    """Validate an in-memory payload with exactly the same policy as a local import."""
    try:
        maximum = LIBRARY_BYTES if aggregate else MAX_BYTES
        if len(raw) > maximum:
            raise Rejected("Snapshot exceeds the size limit.")
        data = json.loads(raw.decode("utf-8"), object_pairs_hook=unambiguous)
        if not isinstance(data, dict) or type(data.get("schemaVersion")) is not int:
            raise ValueError
        payload = (Library if aggregate else Snapshot).model_validate(data)
        if not unique(payload.meetings):
            raise ValueError
        for meeting in payload.meetings:
            if not unique(meeting.actions) or not unique(meeting.transcript or []):
                raise ValueError
            if meeting.date is not None:
                datetime.fromisoformat(meeting.date)
        return payload
    except (OSError, ValueError, RecursionError):
        raise Rejected("Invalid snapshot. Check schemaVersion 1, field types, dates and unique IDs.") from None


SCHEMA = f"""
PRAGMA application_id = {APP_ID};
PRAGMA user_version = 2;
CREATE TABLE meetings(
  id TEXT PRIMARY KEY, title TEXT NOT NULL, date TEXT, summary TEXT, transcript TEXT
);
CREATE TABLE actions(
  meeting_id TEXT REFERENCES meetings(id), id TEXT NOT NULL, title TEXT NOT NULL,
  owner TEXT, due TEXT, status TEXT NOT NULL CHECK(status IN ('open','in_progress','done')),
  version INTEGER NOT NULL CHECK(version BETWEEN 1 AND {MAX_VERSION}),
  PRIMARY KEY(meeting_id, id)
);
CREATE TABLE grants(
  id TEXT PRIMARY KEY, client TEXT NOT NULL UNIQUE, scopes TEXT NOT NULL
);
CREATE TABLE library(singleton INTEGER PRIMARY KEY CHECK(singleton=1));
CREATE TABLE events(sequence INTEGER PRIMARY KEY AUTOINCREMENT, meeting_id TEXT NOT NULL,
  event TEXT NOT NULL, changed_at TEXT NOT NULL);
CREATE TABLE removed_access(sequence INTEGER REFERENCES events(sequence), grant_id TEXT REFERENCES grants(id) ON DELETE CASCADE,
  PRIMARY KEY(sequence,grant_id));
CREATE TABLE all_grants(grant_id TEXT PRIMARY KEY REFERENCES grants(id) ON DELETE CASCADE);
CREATE TABLE retired(meeting_id TEXT, action_id TEXT, version INTEGER, PRIMARY KEY(meeting_id,action_id));
CREATE TABLE selected(
  grant_id TEXT REFERENCES grants(id) ON DELETE CASCADE, meeting_id TEXT REFERENCES meetings(id),
  PRIMARY KEY(grant_id, meeting_id)
);
CREATE TABLE changes(
  sequence INTEGER PRIMARY KEY AUTOINCREMENT, meeting_id TEXT NOT NULL, action_id TEXT NOT NULL,
  status TEXT NOT NULL, expected_version INTEGER NOT NULL, version INTEGER NOT NULL, changed_at TEXT NOT NULL,
  UNIQUE(meeting_id, action_id, version)
);
"""


@contextmanager
def transaction(path: Path, *, create=False, writing=False):
    """Check permissions and read or mutate in one SQLite transaction per call."""
    fresh = False
    if create:
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            os.close(fd)
            fresh = True
        except FileExistsError:
            pass
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise Rejected("Choose a private, owner-only database file.")
    mode = "rw" if writing else "ro"
    db = sqlite3.connect(path.absolute().as_uri() + "?mode=" + mode, uri=True, timeout=4, isolation_level=None)
    try:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        if fresh:
            db.executescript("BEGIN IMMEDIATE;\n" + SCHEMA)
        else:
            db.execute("BEGIN IMMEDIATE" if writing else "BEGIN")
            if db.execute("PRAGMA application_id").fetchone()[0] != APP_ID or db.execute("PRAGMA user_version").fetchone()[0] != 2:
                raise Rejected("This file is not a supported Buddy Notes connector database.")
        yield db
        db.commit()
    finally:
        # Closing rolls back any uncommitted transaction, including a failed import.
        db.close()


def emit(db,mid,event):
    when = datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00","Z")
    seq = db.execute("INSERT INTO events(meeting_id,event,changed_at) VALUES(?,?,?)",
                     (mid,event,when)).lastrowid
    if event=="delete":
        db.execute("INSERT INTO removed_access SELECT ?,grant_id FROM selected WHERE meeting_id=?",(seq,mid))


def fingerprint(db,mid):
    # Only compare the visible, merged library. Replayed input and reordered
    # actions produce no duplicate event, even after a local task edit.
    header = tuple(db.execute("SELECT * FROM meetings WHERE id=?",(mid,)).fetchone())
    tasks = [tuple(r) for r in db.execute("SELECT * FROM actions WHERE meeting_id=? ORDER BY id",(mid,))]
    content = (header,[task[:-2] for task in tasks])
    return (hashlib.sha256(json.dumps(content,ensure_ascii=False).encode()).digest(),
            [(task[-2],task[-1]) for task in tasks])


def import_snapshot(path: Path, source: Path) -> dict:
    payload = read_snapshot(source)
    with transaction(path, create=True, writing=True) as db:
        if db.execute("SELECT 1 FROM library").fetchone():
            raise Rejected("Use import-library for this database.")
        for m in payload.meetings:
            if db.execute("SELECT 1 FROM meetings WHERE id=?", (m.id,)).fetchone():
                raise Rejected("A meeting ID already exists. No meetings were imported.")
            transcript = None if m.transcript is None else json.dumps([line.model_dump() for line in m.transcript])
            db.execute("INSERT INTO meetings VALUES (?,?,?,?,?)", (m.id, m.title, m.date, m.summary, transcript))
            db.executemany("INSERT INTO actions VALUES (?,?,?,?,?,?,?)",
                           ((m.id, a.id, a.title, a.owner, a.due, a.status, a.version) for a in m.actions))
            emit(db,m.id,"upsert")
    return {"schemaVersion": 1, "imported": [m.id for m in payload.meetings]}


def import_library(path: Path, source: Path) -> dict:
    """One authoritative aggregate, atomically published. Keep unrelated clients scoped."""
    # Validate the first input before creating a database. On refresh, read
    # only after taking the writer lock so overlapping pulls cannot race.
    if not path.exists():
        read_snapshot(source, aggregate=True)
    with transaction(path, create=True, writing=True) as db:
        payload = read_snapshot(source, aggregate=True)
        return apply_library(db, payload)


def apply_library(db, payload: Library, *, prefer_phone=frozenset()) -> dict:
    """Merge inside the caller's writer transaction, including its sync metadata.

    Only the remote phone API can resolve explicit status conflicts. The caller
    must verify the snapshot and revision against an owner-approved conflict.
    """
    incoming = {meeting.id for meeting in payload.meetings}
    old = {r[0] for r in db.execute("SELECT id FROM meetings")}
    if old and not db.execute("SELECT 1 FROM library").fetchone():
        raise Rejected("Choose a dedicated new database for an aggregate library.")
    db.execute("INSERT OR REPLACE INTO library VALUES (1)")
    before = {mid:fingerprint(db,mid) for mid in old & incoming}
    # Tombstones contain only opaque keys and version floors. A delayed
    # edit from before a removal cannot update a restored action.
    current = {(r["meeting_id"],r["id"]): r for r in db.execute("SELECT * FROM actions")}
    retired = {(r[0],r[1]): r[2] for r in db.execute("SELECT * FROM retired")}
    db.execute("DELETE FROM actions")
    for mid in sorted(old - incoming):
        emit(db,mid,"delete")
        db.execute("DELETE FROM selected WHERE meeting_id=?", (mid,))
        db.execute("DELETE FROM meetings WHERE id=?", (mid,))
    kept = 0
    for meeting in payload.meetings:
        lines = None if meeting.transcript is None else json.dumps([l.model_dump() for l in meeting.transcript], ensure_ascii=False)
        db.execute("""INSERT INTO meetings VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
                  title=excluded.title,date=excluded.date,summary=excluded.summary,transcript=excluded.transcript""",
                  (meeting.id,meeting.title,meeting.date,meeting.summary,lines))
        for task in meeting.actions:
            key = (meeting.id,task.id)
            previous = current.pop(key,None)
            identity = (task.title,task.owner,task.due)
            status, version = task.status, task.version
            if previous is not None:
                if identity != (previous["title"],previous["owner"],previous["due"]):
                    raise Rejected("Changed action identity. Assign a fresh action ID for edited tasks.")
                if key not in prefer_phone:
                    if previous["version"] == version and previous["status"] != status:
                        raise Rejected("Conflicting status at the same version. Reconcile on the owning device.")
                    if previous["version"] > version:
                        status, version = previous["status"], previous["version"]
                        kept += 1
            elif key in retired:
                version = max(version, retired[key] + 1)
                if version > MAX_VERSION:
                    raise Rejected("Action version limit reached.")
            db.execute("INSERT INTO actions VALUES (?,?,?,?,?,?,?)", (*key,*identity,status,version))
        after = fingerprint(db,meeting.id)
        if before.get(meeting.id) != after:
            event = "status" if meeting.id in before and before[meeting.id][0]==after[0] else "upsert"
            emit(db,meeting.id,event)
    db.executemany("INSERT OR REPLACE INTO retired VALUES (?,?,?)",
                   ((*key,row["version"]) for key,row in current.items()))
    return {"schemaVersion":1,"meetings":len(incoming),"new":len(incoming-old),
            "removed":len(old-incoming),"preservedStatuses":kept}


def provision(path: Path, client: str, meetings: list[str], scopes: list[str], replace: bool, *, all_meetings=False) -> dict:
    try:
        identifier(client)
    except ValueError:
        raise Rejected("Use a nonempty client label without control characters.") from None
    allowed = sorted(set(scopes))
    selected = sorted(set(meetings))
    if bool(selected) == all_meetings or not allowed or set(allowed).difference(SCOPES):
        raise Rejected("Choose one or more meetings and permissions.")
    if "update_action_status" in allowed and "read_actions" not in allowed:
        raise Rejected("Updating action status also requires read_actions.")
    grant_id = str(uuid4())
    with transaction(path, writing=True) as db:
        if all_meetings and not db.execute("SELECT 1 FROM library").fetchone():
            raise Rejected("Use import-library in a dedicated database before granting all meetings.")
        for meeting_id in selected:
            if not db.execute("SELECT 1 FROM meetings WHERE id=?", (meeting_id,)).fetchone():
                raise Rejected("Select meetings that are already in this database.")
        if db.execute("SELECT 1 FROM grants WHERE client=?", (client,)).fetchone():
            if not replace:
                raise Rejected("Client already exists. Use --replace to rotate its grant.")
            db.execute("DELETE FROM grants WHERE client=?", (client,))
        db.execute("INSERT INTO grants VALUES (?,?,?)", (grant_id, client, json.dumps(allowed)))
        if all_meetings:
            db.execute("INSERT INTO all_grants VALUES (?)",(grant_id,))
        db.executemany("INSERT INTO selected VALUES (?,?)", ((grant_id, mid) for mid in selected))
    return {"grantId": grant_id, "client": client, "meetings": selected, "scopes": allowed, "allMeetings":all_meetings}


def revoke(path: Path, client: str) -> dict:
    with transaction(path, writing=True) as db:
        if db.execute("DELETE FROM grants WHERE client=?", (client,)).rowcount != 1:
            raise Rejected("No active grant for that client label.")
    return {"revoked": True}


def clients(path: Path) -> dict:
    with transaction(path) as db:
        rows = db.execute("SELECT id,client,scopes FROM grants ORDER BY client")
        return {"clients": [
            {"client": row["client"], "grantId": row["id"], "scopes": json.loads(row["scopes"]),
             "allMeetings": is_all(db,row["id"]),
             "meetings": [m[0] for m in db.execute(
                 "SELECT meeting_id FROM selected WHERE grant_id=? ORDER BY meeting_id", (row["id"],))]}
            for row in rows
        ]}


def changes(path: Path, since: int) -> dict:
    if not 0 <= since <= MAX_VERSION:
        raise Rejected("Choose a nonnegative checkpoint.")
    with transaction(path) as db:
        page = [dict(row) for row in db.execute(
            """SELECT sequence, meeting_id AS meetingId, action_id AS actionId, status,
                      expected_version AS expectedVersion, version, changed_at AS changedAt
                 FROM changes WHERE sequence>? ORDER BY sequence LIMIT 500""", (since,))]
    return {"schemaVersion": 1, "changes": page, "nextSince": page[-1]["sequence"] if page else since}


def is_all(db, grant_id):
    return db.execute("SELECT 1 FROM all_grants WHERE grant_id=?",(grant_id,)).fetchone() is not None


def require(db, grant_id: str, meeting_id=None, scope=None) -> set[str]:
    row = db.execute("SELECT scopes FROM grants WHERE id=?", (grant_id,)).fetchone()
    if row is None:
        raise Rejected(DENIED)
    allowed = set(json.loads(row[0]))
    if not allowed or not allowed.issubset(SCOPES) or (scope and scope not in allowed):
        raise Rejected(DENIED)
    if meeting_id is not None:
        row = db.execute("""SELECT 1 FROM meetings WHERE id=? AND (
            EXISTS (SELECT 1 FROM all_grants WHERE grant_id=?) OR
            EXISTS (SELECT 1 FROM selected WHERE grant_id=? AND meeting_id=meetings.id))""",
            (meeting_id,grant_id,grant_id)).fetchone()
        if row is None:
            raise Rejected(DENIED)
    return allowed


class Session:
    """The service binds this ID at process launch. No tool takes a grant ID."""

    def __init__(self, path: Path, grant_id: str):
        self.path = path
        self.grant_id = grant_id
        with transaction(path) as db:
            self.advertised = require(db, grant_id)

    def list_meetings(self) -> dict:
        with transaction(self.path) as db:
            require(db, self.grant_id)
            rows = self._visible(db, set())
            return {"meetings": [dict(row) for row in rows]}

    def _visible(self,db,allowed):
        fields = "m.id,m.title,m.date"
        if "read_summaries" in allowed:
            fields += ",m.summary"
        if "read_transcripts" in allowed:
            fields += ",m.transcript"
        # Only constant projections above become SQL. Client data is always bound.
        return db.execute(f"""SELECT {fields} FROM meetings m WHERE
            EXISTS (SELECT 1 FROM all_grants WHERE grant_id=?) OR
            EXISTS (SELECT 1 FROM selected WHERE grant_id=? AND meeting_id=m.id)
            ORDER BY julianday(m.date) DESC,m.id""",(self.grant_id,self.grant_id))

    @staticmethod
    def _fields(db,row,allowed):
        yield "title", row["title"], None
        if row["date"]:
            yield "date", row["date"], None
        if "read_summaries" in allowed and row["summary"]:
            yield "summary",row["summary"],None
        if "read_actions" in allowed:
            for action in db.execute("SELECT id,title,owner,due,status FROM actions WHERE meeting_id=? ORDER BY id",(row["id"],)):
                yield "action"," · ".join(filter(None,action[1:])),action["id"]
        if "read_transcripts" in allowed and row["transcript"]:
            for line in json.loads(row["transcript"]):
                yield "transcript"," · ".join(filter(None,(line.get("speaker"),line["text"]))),line["id"]

    def search_meetings(self, query: str, limit: int=10) -> dict:
        def normalize(s):
            return unicodedata.normalize("NFKC",s).casefold()
        if not isinstance(query,str) or not 1 <= len(query) <= 256 or type(limit) is not int or not 1 <= limit <= 50:
            raise Rejected("Enter a search term and a limit from 1 to 50.")
        terms = list(dict.fromkeys(normalize(query).split()))
        if not terms or len(terms) > 24:
            raise Rejected("Enter 1 to 24 search terms.")
        results = []
        with transaction(self.path) as db:
            allowed = require(db,self.grant_id)
            for row in self._visible(db,allowed):
                for field,text,source in self._fields(db,row,allowed):
                    normalized = normalize(text)
                    if all(term in normalized for term in terms):
                        start = max(0,normalized.find(terms[0])-72)
                        results.append({"id":row["id"],"title":row["title"],"date":row["date"],
                                        "field":field,"sourceId":source,"snippet":text[start:start+240]})
                        break
                if len(results) >= limit:
                    break
        return {"meetings":results}

    def list_meeting_updates(self,since=0,limit=20):
        if type(since) is not int or not 0 <= since <= MAX_VERSION or type(limit) is not int or not 1 <= limit <= 50:
            raise Rejected("Use a nonnegative cursor and a limit from 1 to 50.")
        with transaction(self.path) as db:
            allowed = require(db,self.grant_id)
            rows = db.execute("""
                SELECT e.sequence,e.meeting_id AS meetingId,e.event,e.changed_at AS changedAt,
                       CASE WHEN e.event!='delete' THEN m.title END AS title,
                       CASE WHEN e.event!='delete' THEN m.date END AS date
                FROM events e LEFT JOIN meetings m ON m.id=e.meeting_id
                WHERE e.sequence>? AND (e.event!='status' OR ?)
                  AND (EXISTS (SELECT 1 FROM all_grants WHERE grant_id=?)
                    OR (e.event!='delete' AND EXISTS (SELECT 1 FROM selected WHERE grant_id=? AND meeting_id=e.meeting_id))
                    OR EXISTS (SELECT 1 FROM removed_access WHERE grant_id=? AND sequence=e.sequence))
                ORDER BY e.sequence LIMIT ?""",
                (since,"read_actions" in allowed,self.grant_id,self.grant_id,self.grant_id,limit+1)).fetchall()
        page = [dict(r) for r in rows[:limit]]
        return {"updates":page,"nextSince":page[-1]["sequence"] if page else since,"hasMore":len(rows)>limit}

    def get_summary(self, meeting_id: str) -> dict:
        with transaction(self.path) as db:
            require(db, self.grant_id, meeting_id, "read_summaries")
            row = db.execute("SELECT summary FROM meetings WHERE id=?", (meeting_id,)).fetchone()
            return {"meetingId": meeting_id, "summary": row[0]}

    def get_transcript(self, meeting_id: str) -> dict:
        with transaction(self.path) as db:
            require(db, self.grant_id, meeting_id, "read_transcripts")
            row = db.execute("SELECT transcript FROM meetings WHERE id=?", (meeting_id,)).fetchone()
            return {"meetingId": meeting_id, "transcript": None if row[0] is None else json.loads(row[0])}

    def get_follow_ups(self, meeting_id: str):
        from followups import propose
        with transaction(self.path) as db:
            require(db,self.grant_id,meeting_id,"read_transcripts")
            row = db.execute("SELECT title,transcript FROM meetings WHERE id=?",(meeting_id,)).fetchone()
            return propose(meeting_id,row[0],None if row[1] is None else json.loads(row[1]))

    def client_version(self, db, meeting_id, action_id, version):
        """Local grants share the source version. Remote grants can fence superseded edits."""
        return version

    def list_actions(self, meeting_id: str) -> dict:
        with transaction(self.path) as db:
            require(db, self.grant_id, meeting_id, "read_actions")
            rows = db.execute("""SELECT id,title,owner,due,status,version FROM actions
                                 WHERE meeting_id=? ORDER BY id""", (meeting_id,))
            return {"meetingId": meeting_id, "actions": [
                dict(row, version=self.client_version(db, meeting_id, row["id"], row["version"])) for row in rows
            ]}

    def update_action_status(self, meeting_id: str, action_id: str, status: Status, expected_version: int) -> dict:
        with transaction(self.path, writing=True) as db:
            allowed = require(db, self.grant_id, meeting_id, "update_action_status")
            if "read_actions" not in allowed:
                raise Rejected(DENIED)
            if status not in ("open", "in_progress", "done") or type(expected_version) is not int:
                raise Rejected("Invalid status or version.")
            row = db.execute("SELECT status,version FROM actions WHERE meeting_id=? AND id=?",
                             (meeting_id, action_id)).fetchone()
            if row is None:
                raise Rejected(DENIED)
            if self.client_version(db, meeting_id, action_id, row["version"]) != expected_version:
                raise Rejected("Version conflict. Read the current action before deciding whether to retry.")
            changed = status != row["status"]
            expected_version = row["version"]
            version = expected_version
            if changed:
                if version >= MAX_VERSION:
                    raise Rejected("Action version limit reached.")
                version += 1
                result = db.execute("""UPDATE actions SET status=?,version=?
                                        WHERE meeting_id=? AND id=? AND version=?""",
                                    (status, version, meeting_id, action_id, expected_version))
                if result.rowcount != 1:
                    raise Rejected("Version conflict.")
                db.execute("""INSERT INTO changes(meeting_id,action_id,status,expected_version,version,changed_at)
                               VALUES (?,?,?,?,?,?)""", (meeting_id, action_id, status, expected_version, version,
                                                        datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")))
                emit(db,meeting_id,"status")
            version = self.client_version(db, meeting_id, action_id, version)
        return {"meetingId": meeting_id, "actionId": action_id, "status": status, "version": version, "changed": changed}
