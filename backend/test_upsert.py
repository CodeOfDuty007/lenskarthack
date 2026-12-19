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
    item = dict(operation="delete" if delete else "upsert", meetingId="m", itemId="m#1#0#x",
                updatedAt=version)
    if not delete:
        item.update(kind="task", text="Pack samples", done=False)
    return item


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
        for field in ["userId", "evidence", "speakerID", "transcript", "audio", "embedding", "receipts"]:
            self.post(mutation(1), dict(mutation(2), **{field: "private"}), status=400)
        for bad in [mutation(True), dict(mutation(1), meetingId="m#n"),
                    dict(mutation(2, True), text="unexpected"), dict(mutation(2), done=1)]:
            self.post(bad, status=400)
        self.post(status=400)
        self.assertFalse(self.table.rows)

    def test_retry_after_storage_failure(self):
        self.table.fail = True
        self.post(mutation(2), status=503)
        self.table.fail = False
        self.assertEqual(self.post(mutation(2)), ["2"])


if __name__ == "__main__":
    unittest.main()
