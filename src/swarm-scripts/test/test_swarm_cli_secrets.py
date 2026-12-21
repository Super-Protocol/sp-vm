"""
swarm-cli.py is how the bootstrap scripts write the swarm's long-lived secrets,
and it has to keep an existing row rather than replace it: the RKE2 join token,
the PKI auth token and the PKI material are all minted once and then depended
on forever. SwarmDB does not implement MySQL's `INSERT IGNORE` or
`ON DUPLICATE KEY UPDATE value = value` — both land as a last-writer-wins
upsert — so "do not overwrite" has to be enforced by reading first (SUP-700).

These tests drive the real CLI against a throwaway SQLite database, which is
enough to pin the two things that broke: which commands the dispatcher answers,
and whether a second create replaces the stored value. SQLite cannot reproduce
SwarmDB's upsert semantics, and that is the point — after the fix the CLI no
longer asks any backend to arbitrate a conflict, so the guarantee holds the
same way everywhere.
"""

import contextlib
import importlib.util
import io
import json
import os
import re
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CLI_PATH = os.path.join(SCRIPTS_DIR, "swarm-cli.py")
INITIALIZE_SECRETS_PATH = os.path.join(SCRIPTS_DIR, "00-initialize-secrets.sh")
RESTORE_ROWS_PATH = os.path.join(
    os.path.dirname(SCRIPTS_DIR),
    "rootfs/files/configs/usr/local/bin/swarm-restore-rows.sh",
)


def load_cli():
    spec = importlib.util.spec_from_file_location("swarm_cli", CLI_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


swarm_cli = load_cli()


class SwarmCliTestCase(unittest.TestCase):
    """Runs swarm-cli.py's main() against a SQLite stand-in for SwarmDB."""

    def setUp(self):
        from sqlalchemy import create_engine, text

        self._text = text
        handle, self.db_path = tempfile.mkstemp(suffix=".sqlite")
        os.close(handle)
        self.addCleanup(os.unlink, self.db_path)

        self.engine = create_engine(f"sqlite+pysqlite:///{self.db_path}", future=True)
        self.addCleanup(self.engine.dispose)
        with self.engine.begin() as conn:
            conn.execute(text("CREATE TABLE SwarmSecrets (id TEXT PRIMARY KEY, value TEXT)"))
            conn.execute(text("CREATE TABLE SwarmIdPointer (id TEXT PRIMARY KEY, value TEXT)"))
            # SUP-1186: the two tables the restore path records itself in. Column
            # names follow libs/swarm-db's NodeProperty and Measurement entities,
            # because an INSERT that names a column SwarmDB does not have fails on
            # the node and nowhere else.
            conn.execute(text(
                "CREATE TABLE NodeProperties (id TEXT PRIMARY KEY, node TEXT, name TEXT,"
                " value TEXT, created_ts TEXT, updated_ts TEXT, deleted_ts TEXT)"
            ))
            conn.execute(text(
                "CREATE TABLE SealedBackupEvents (id TEXT PRIMARY KEY, node TEXT, kind TEXT,"
                " swarm_id TEXT, payload_version INTEGER, mrenclave TEXT, custodians TEXT,"
                " result TEXT, ts TEXT)"
            ))

        original = swarm_cli.create_engine_from_env
        swarm_cli.create_engine_from_env = lambda db: self.engine
        self.addCleanup(setattr, swarm_cli, "create_engine_from_env", original)

    def run_cli(self, *argv):
        """Returns (exit_code, stdout). Exit code 0 means main() returned."""
        out = io.StringIO()
        code = 0
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            try:
                swarm_cli.main(list(argv))
            except SystemExit as exc:
                code = exc.code if isinstance(exc.code, int) else 1
        return code, out.getvalue()

    def stored(self, table, id_value):
        with self.engine.connect() as conn:
            row = conn.execute(
                self._text(f"SELECT value FROM {table} WHERE id = :id"), {"id": id_value}
            ).first()
        return None if row is None else row[0]


class CreateSwarmSecretsTest(SwarmCliTestCase):
    def test_creates_the_row_when_the_swarm_has_none(self):
        code, _ = self.run_cli("create", "SwarmSecrets", "rke2_join_token", "--value", "FIRST")
        self.assertEqual(code, 0)
        self.assertEqual(self.stored("SwarmSecrets", "rke2_join_token"), "FIRST")

    def test_a_rerun_keeps_the_stored_secret(self):
        # The swarm-init node runs 00-initialize-secrets.sh on every boot with a
        # freshly generated token. The second write must not land, or the running
        # cluster's nodes are the only ones that can ever hold a valid token.
        self.run_cli("create", "SwarmSecrets", "rke2_join_token", "--value", "FIRST")
        code, _ = self.run_cli("create", "SwarmSecrets", "rke2_join_token", "--value", "SECOND")
        self.assertEqual(code, 0, "a rerun must succeed, not fail on the duplicate key")
        self.assertEqual(self.stored("SwarmSecrets", "rke2_join_token"), "FIRST")

    def test_other_secrets_are_unaffected(self):
        self.run_cli("create", "SwarmSecrets", "pki_auth_token", "--value", "TOKEN")
        self.run_cli("create", "SwarmSecrets", "base_domain", "--value", "example.test")
        self.run_cli("create", "SwarmSecrets", "pki_auth_token", "--value", "ROTATED")
        self.assertEqual(self.stored("SwarmSecrets", "pki_auth_token"), "TOKEN")
        self.assertEqual(self.stored("SwarmSecrets", "base_domain"), "example.test")

    def test_a_value_is_required(self):
        code, _ = self.run_cli("create", "SwarmSecrets", "rke2_join_token")
        self.assertEqual(code, 1)
        self.assertIsNone(self.stored("SwarmSecrets", "rke2_join_token"))


class GetSwarmSecretsTest(SwarmCliTestCase):
    def test_an_existing_secret_exits_zero(self):
        # This is the exit code 00-initialize-secrets.sh reads as "already there".
        self.run_cli("create", "SwarmSecrets", "rke2_join_token", "--value", "FIRST")
        code, out = self.run_cli("get", "SwarmSecrets", "rke2_join_token")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out), {"id": "rke2_join_token"})

    def test_the_secret_value_is_not_printed(self):
        self.run_cli("create", "SwarmSecrets", "rke2_join_token", "--value", "SUPERSECRET")
        _, out = self.run_cli("get", "SwarmSecrets", "rke2_join_token")
        self.assertNotIn("SUPERSECRET", out)

    def test_a_missing_secret_exits_one(self):
        code, _ = self.run_cli("get", "SwarmSecrets", "nothing_here")
        self.assertEqual(code, 1)

    def test_an_id_is_required(self):
        code, _ = self.run_cli("get", "SwarmSecrets")
        self.assertEqual(code, 2)


class CreateSwarmIdPointerTest(SwarmCliTestCase):
    def test_a_rerun_keeps_the_stored_pointer(self):
        self.run_cli("create", "SwarmIdPointer", "global_id", "--value", "g1")
        code, _ = self.run_cli("create", "SwarmIdPointer", "global_id", "--value", "g2")
        self.assertEqual(code, 0)
        self.assertEqual(self.stored("SwarmIdPointer", "global_id"), "g1")


class CreateNodePropertiesTest(SwarmCliTestCase):
    """SUP-1186: the restore result as a node property (R9).

    A restoring node has no swarm-node worker yet - the restore happens before
    any plugin runs - so the channel that normally carries these values does not
    exist at that point, and phase C of the restore is the earliest anything can
    be published at all.
    """

    def row(self, id_value):
        with self.engine.connect() as conn:
            row = conn.execute(
                self._text("SELECT * FROM NodeProperties WHERE id = :id"), {"id": id_value}
            ).mappings().first()
        return None if row is None else dict(row)

    def test_the_id_follows_the_entity_convention(self):
        code, _ = self.run_cli(
            "create", "NodeProperties", "--node", "node-1",
            "--name", "sealed_backup_last_restore", "--value", "v42@1766300000000:ok",
        )
        self.assertEqual(code, 0)
        row = self.row("node-1:sealed_backup_last_restore")
        self.assertIsNotNone(row, "the primary key must be '<node>:<name>'")
        self.assertEqual(row["node"], "node-1")
        self.assertEqual(row["name"], "sealed_backup_last_restore")
        self.assertEqual(row["value"], "v42@1766300000000:ok")

    def test_the_timestamps_are_filled_in(self):
        self.run_cli(
            "create", "NodeProperties", "--node", "node-1", "--name", "p",
            "--value", "v", "--ts", "1766300000000",
        )
        row = self.row("node-1:p")
        self.assertEqual(row["created_ts"], "1766300000000")
        self.assertEqual(row["updated_ts"], "1766300000000")

    def test_a_rerun_keeps_the_stored_value(self):
        self.run_cli("create", "NodeProperties", "--node", "n", "--name", "p", "--value", "FIRST")
        code, _ = self.run_cli(
            "create", "NodeProperties", "--node", "n", "--name", "p", "--value", "SECOND"
        )
        self.assertEqual(code, 0, "a rerun must succeed, not fail on the duplicate key")
        self.assertEqual(self.row("n:p")["value"], "FIRST")

    def test_node_name_and_value_are_required(self):
        for argv in (
            ("create", "NodeProperties", "--name", "p", "--value", "v"),
            ("create", "NodeProperties", "--node", "n", "--value", "v"),
            ("create", "NodeProperties", "--node", "n", "--name", "p"),
        ):
            with self.subTest(argv=argv):
                code, _ = self.run_cli(*argv)
                self.assertEqual(code, 1)


class CreateSealedBackupEventsTest(SwarmCliTestCase):
    """SUP-1186: the restore as a durable, append-only event (R10).

    `NodeProperties` and `Measurements` are both last-writer-wins, so they carry
    a status and not a history — and "how are cluster keys recovered after a
    complete shutdown" is not a question a status answers.

    The timestamp is part of the id, which is what makes an append-only log work
    on a CRDT store with no sequencer: `<node>:<ts>:<kind>` is unique per event,
    so LWW never fires because no id is ever written twice.
    """

    def ids(self):
        with self.engine.connect() as conn:
            return [
                row[0]
                for row in conn.execute(
                    self._text("SELECT id FROM SealedBackupEvents ORDER BY id")
                )
            ]

    def row(self, id_value):
        with self.engine.connect() as conn:
            row = conn.execute(
                self._text("SELECT * FROM SealedBackupEvents WHERE id = :id"),
                {"id": id_value},
            ).mappings().first()
        return None if row is None else dict(row)

    def test_the_id_follows_the_entity_convention(self):
        code, _ = self.run_cli(
            "create", "SealedBackupEvents", "--node", "node-1", "--kind", "restore",
            "--ts", "1766300000000", "--result", "ok", "--swarm_id", "g-1",
            "--payload_version", "42", "--custodians", "dev,azure-skr",
            "--mrenclave", "ab",
        )
        self.assertEqual(code, 0)
        row = self.row("node-1:1766300000000:restore")
        self.assertIsNotNone(row, "the primary key must be '<node>:<ts>:<kind>'")
        self.assertEqual(row["kind"], "restore")
        self.assertEqual(row["swarm_id"], "g-1")
        self.assertEqual(row["payload_version"], 42)
        self.assertEqual(row["custodians"], "dev,azure-skr")
        self.assertEqual(row["mrenclave"], "ab")
        self.assertEqual(row["result"], "ok")
        self.assertEqual(row["ts"], "1766300000000")

    def test_a_second_restore_appends_rather_than_overwriting(self):
        for ts in ("1766300000000", "1766400000000"):
            self.run_cli(
                "create", "SealedBackupEvents", "--node", "node-1",
                "--kind", "restore", "--ts", ts, "--result", f"at-{ts}",
            )
        self.assertEqual(
            self.ids(),
            ["node-1:1766300000000:restore", "node-1:1766400000000:restore"],
        )

    def test_two_kinds_at_the_same_instant_are_two_rows(self):
        for kind in ("restore", "unseal"):
            self.run_cli(
                "create", "SealedBackupEvents", "--node", "node-1",
                "--kind", kind, "--ts", "1", "--result", "ok",
            )
        self.assertEqual(self.ids(), ["node-1:1:restore", "node-1:1:unseal"])

    def test_the_optional_columns_default_to_null(self):
        self.run_cli(
            "create", "SealedBackupEvents", "--node", "n", "--kind", "restore",
            "--ts", "1", "--result", "failed:custodian unreachable",
        )
        row = self.row("n:1:restore")
        self.assertIsNone(row["swarm_id"])
        self.assertIsNone(row["payload_version"])
        self.assertIsNone(row["custodians"])
        self.assertEqual(row["result"], "failed:custodian unreachable")

    def test_node_kind_and_result_are_required(self):
        for argv in (
            ("create", "SealedBackupEvents", "--kind", "restore", "--result", "ok"),
            ("create", "SealedBackupEvents", "--node", "n", "--result", "ok"),
            ("create", "SealedBackupEvents", "--node", "n", "--kind", "restore"),
        ):
            with self.subTest(argv=argv):
                code, _ = self.run_cli(*argv)
                self.assertEqual(code, 1)

    def test_an_unknown_kind_is_rejected(self):
        code, _ = self.run_cli(
            "create", "SealedBackupEvents", "--node", "n", "--kind", "rotate",
            "--result", "ok",
        )
        self.assertEqual(code, 2, "argparse rejects a kind outside the entity's four")

    def test_measurements_is_not_a_command(self):
        # The restore record moved to SealedBackupEvents: a Measurements row
        # keyed <node>:<type>:<ts> broke that table's node:type:target_node id
        # convention and duplicated this log.
        self.assertNotIn("create:Measurements", swarm_cli.COMMANDS)


class DispatchTest(unittest.TestCase):
    """
    The guard in ensure_secret short-circuits on the CLI's exit code, so a
    command the dispatcher does not answer makes it fail open silently: the
    probe exits 1 ("Unsupported command"), the script reads that as "no secret
    yet" and writes. `get SwarmSecrets` was missing for exactly that reason.
    """

    def test_every_command_the_bootstrap_script_issues_is_dispatched(self):
        with open(INITIALIZE_SECRETS_PATH, encoding="utf-8") as handle:
            script = handle.read()

        issued = set(
            re.findall(r'swarm-cli\.py"?\s+(create|get)\s+(\w+)', script)
        )
        self.assertTrue(issued, "found no swarm-cli.py invocations to check")

        for action, entity in sorted(issued):
            with self.subTest(command=f"{action} {entity}"):
                self.assertIn(f"{action}:{entity}", swarm_cli.COMMANDS)

    def test_every_command_the_restore_script_issues_is_dispatched(self):
        # SUP-1186: the same fail-open trap, reached from the restore path. Phase
        # C probes with `get SwarmSecrets` before every write, and a command the
        # dispatcher does not answer exits 1 - which the script reads as "no row
        # yet" and writes over whatever is there.
        with open(RESTORE_ROWS_PATH, encoding="utf-8") as handle:
            script = handle.read()

        # Matched on the `<action> <Entity>` pair rather than on the invocation,
        # because phase C builds one of its calls as an args array: a pattern
        # anchored on `"$swarm_cli"` silently stops seeing those. Entity names
        # are capitalised, which makes the looser pattern precise enough.
        issued = set(re.findall(r'\b(create|get)\s+([A-Z]\w+)', script))
        # Named rather than only counted: a refactor that stopped matching the
        # pattern would otherwise turn this test into a tautology.
        self.assertEqual(
            issued,
            {
                ("get", "SwarmSecrets"),
                ("create", "SwarmSecrets"),
                ("create", "NodeProperties"),
                ("create", "SealedBackupEvents"),
            },
        )

        for action, entity in sorted(issued):
            with self.subTest(command=f"{action} {entity}"):
                self.assertIn(f"{action}:{entity}", swarm_cli.COMMANDS)

    def test_an_unknown_command_is_still_rejected(self):
        self.assertNotIn("delete:SwarmSecrets", swarm_cli.COMMANDS)


if __name__ == "__main__":
    unittest.main()
