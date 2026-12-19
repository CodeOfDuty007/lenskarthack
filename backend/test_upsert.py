"""Exercise the actual inline Lambda with a conditional-write fake. No AWS SDK required."""
import json
import os
from pathlib import Path
import sys
import textwrap
import types
import unittest
from unittest.mock import patch


class Conflict(Exception):
    def __init__(self, row):
        self.response = {"Item": row}


class Table:
    exceptions = types.SimpleNamespace(ConditionalCheckFailedException=Conflict)

    def __init__(self):
        self.rows = {}
        self.fail = False

    def put_item(self, **query):
        if self.fail:
            raise OSError()
        row = query["Item"]
        key = row["userId"]["S"], row["itemKey"]["S"]
        old = self.rows.get(key)
        assert query["TableName"] == "meeting-actions"
        assert query["ReturnValuesOnConditionCheckFailure"] == "ALL_OLD"
        assert query["ExpressionAttributeNames"]["#v"] == "updatedAt"
        version = query["ExpressionAttributeValues"][":v"]["N"]
        assert version == row["updatedAt"]["N"]
        condition = query["ConditionExpression"]
        simple = "attribute_not_exists(#v) OR #v < :v"
        tie = simple + " OR (#v = :v AND #d = :live)"
        assert condition in (simple, tie)
        if condition == tie:
            assert query["ExpressionAttributeNames"]["#d"] == "deleted"
            assert query["ExpressionAttributeValues"][":live"] == {"BOOL": False}
        if old:
            earlier = int(old["updatedAt"]["N"])
            wins_tie = condition == tie and not old["deleted"]["BOOL"]
            if earlier > int(version) or (earlier == int(version) and not wins_tie):
                raise Conflict(old)
        self.rows[key] = row


def mutation(version, delete=False):
    return dict(itemId="m#1#0#x", meetingId="m", meetingTitle="" if delete else "Practice",
                meetingDate="1970-01-01T00:00:00.000Z", kind="task", text="" if delete else "Pack samples",
                dueHasTime=False, done=False, updatedAt=f"1970-01-01T00:00:00.{version:03d}Z", deleted=delete)


class UpsertTests(unittest.TestCase):
    def setUp(self):
        self.table = Table()
        self.claims = dict(sub="alice", iss="pool", aud="client", token_use="id")
        env = patch.dict(os.environ, TABLE_NAME="meeting-actions", CLIENT_ID="client", ISSUER="pool")
        env.start()
        self.addCleanup(env.stop)
        template = Path(__file__).with_name("template.yaml").read_text()
        code = template.split("ZipFile: |\n", 1)[1].split("\n  Api:", 1)[0]
        module = {}
        fake = types.SimpleNamespace(client=lambda service: self.table)
        with patch.dict(sys.modules, boto3=fake):
            exec(compile(textwrap.dedent(code), "index.py", "exec"), module)
        self.handler = module["handler"]

    def post(self, *items, status=200):
        result = self.handler({"requestContext": {"authorizer": {"jwt": {"claims": self.claims}}},
                               "body": json.dumps({"items": items})}, None)
        self.assertEqual(result["statusCode"], status)
        return json.loads(result["body"]).get("versions")

    def test_newest_and_replay(self):
        self.assertEqual(self.post(mutation(10), mutation(5), mutation(11)), ["10", "10", "11"])
        self.assertEqual(self.post(dict(mutation(11), done=True)), ["11"])
        self.assertEqual(len(self.table.rows), 1)
        self.assertFalse(self.table.rows["alice", "m#m#1#0#x"]["done"]["BOOL"])

    def test_tombstone_removes_content_and_wins_ties(self):
        self.post(mutation(10), mutation(10, True), mutation(10), mutation(8))
        row = next(iter(self.table.rows.values()))
        self.assertEqual(set(row), {"userId", "itemKey", "updatedAt", "deleted"})
        self.assertTrue(row["deleted"]["BOOL"])
        self.assertEqual(self.post(mutation(10, True), mutation(11), mutation(9, True)), ["10", "11", "11"])
        self.assertFalse(next(iter(self.table.rows.values()))["deleted"]["BOOL"])

    def test_shared_payload_fields_delete_and_stale_replay(self):
        item = dict(mutation(125), owner="Mira", dueText="कल", dueHasTime=True,
                    dueDate="1970-01-02T09:00:00.000Z", done=True)
        self.assertEqual(self.post(item), ["125"])
        row = self.table.rows["alice", "m#m#1#0#x"]
        for field in ("meetingTitle", "meetingDate", "kind", "text", "owner", "dueText", "dueDate"):
            self.assertEqual(row[field], {"S": item[field]})
        for field in ("deleted", "done", "dueHasTime"):
            self.assertEqual(row[field], {"BOOL": item[field]})
        # A delete encoded directly by AWSItemPayload can still have content.
        deletion = dict(item, updatedAt="1970-01-01T00:00:00.250Z", deleted=True)
        self.assertEqual(self.post(deletion, item), ["250", "250"])
        row = self.table.rows["alice", "m#m#1#0#x"]
        self.assertEqual(set(row), {"userId", "itemKey", "updatedAt", "deleted"})
        self.assertEqual(row["deleted"], {"BOOL": True})

    def test_epoch_milliseconds_and_time_zone_ties(self):
        first = dict(mutation(1), updatedAt="2000-01-01T05:30:00.123999+05:30")
        deletion = dict(mutation(1, True), updatedAt="2000-01-01T00:00:00.123Z")
        self.assertEqual(self.post(first, deletion, first), ["946684800123"] * 3)
        self.assertTrue(next(iter(self.table.rows.values()))["deleted"]["BOOL"])

    def test_new_upsert_clears_omitted_optional_fields(self):
        self.post(dict(mutation(1), owner="Mira", dueText="Friday", dueDate="2000-01-07T00:00:00Z"))
        self.post(mutation(2))
        row = next(iter(self.table.rows.values()))
        self.assertFalse({"owner", "dueText", "dueDate"} & row.keys())

    def test_user_partition_and_claim_checks(self):
        self.post(mutation(1))
        self.claims["sub"] = "bob"
        self.post(mutation(1, True))
        self.assertEqual({key[0] for key in self.table.rows}, {"alice", "bob"})
        for field in self.claims:
            with patch.dict(self.claims, {field: ""}):
                self.post(mutation(2), status=401)
        self.assertEqual(self.handler({}, None)["statusCode"], 401)

    def test_reject_entire_invalid_batch(self):
        for field in ["operation", "userId", "evidence", "speakerID", "transcript", "audio", "embedding", "receipts"]:
            self.post(mutation(1), dict(mutation(2), **{field: "private"}), status=400)
            self.post(dict(mutation(2, True), **{field: "private"}), status=400)
        for field in mutation(1):
            bad = mutation(2)
            del bad[field]
            self.post(bad, status=400)
        for field in ("deleted", "done", "dueHasTime"):
            for value in (1, None, "false"):
                self.post(dict(mutation(2), **{field: value}), status=400)
        for bad in [dict(mutation(1), meetingId="m#n"), dict(mutation(1), text=""),
                    dict(mutation(1), kind="other"), dict(mutation(1), updatedAt=1000000)]:
            self.post(bad, status=400)
        self.post(status=400)
        self.assertFalse(self.table.rows)

    def test_reject_invalid_dates_and_unprintable_or_oversized_strings(self):
        for field in ("meetingDate", "updatedAt", "dueDate"):
            for value in (None, "2026-02-30T12:00:00.000Z", "2026-01-01T12:00:00.000",
                          "2026-01-01", "2026-01-01T12:00:00.000Z\n", "x" * 36):
                self.post(dict(mutation(1), **{field: value}), status=400)
        self.post(dict(mutation(1), updatedAt="2000-01-01T00:00:00Z"), status=400)
        for field, size in (("owner", 512), ("dueText", 1024), ("meetingTitle", 1024), ("text", 8192)):
            for value in (None, 7, "bad\nline", "bad\x00", "x" * (size - 1) + "é"):
                self.post(dict(mutation(1), **{field: value}), status=400)
        self.assertFalse(self.table.rows)

    def test_retry_after_storage_failure(self):
        self.table.fail = True
        self.post(mutation(2), status=503)
        self.table.fail = False
        self.assertEqual(self.post(mutation(2)), ["2"])


if __name__ == "__main__":
    unittest.main()
