#!/usr/bin/env python3
"""Unit tests for `cluster_config.py render`.

The rendered provider_config is the only durable input a node has, so it is
what decides the node's mode on every boot. These tests pin the two shapes
detect_swarm_pki_state() accepts, and that a node rendered as a join node
declares it may not create a swarm of its own (SUP-655).

Run with: python3 -m unittest discover -s src/rootfs/tests -p 'test_*.py'
"""

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

SRC = Path(__file__).resolve().parents[2]
TOOL = SRC.parent / "scripts/azure/cluster_config.py"
HELPER = SRC / "rootfs/files/configs/pki-service/scripts/pki_configure_helper.py"
CA = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"

# The guest-side reader of the same config this tool writes. Loaded so the two
# halves of the contract can be checked against each other in one test.
_spec = importlib.util.spec_from_file_location("pki_configure_helper", HELPER)
helper = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(helper)


class _RenderFixture(unittest.TestCase):
    """Fixture only: it declares no test, so unittest collects nothing from it."""

    def setUp(self):
        self.work = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.work)], check=False))
        template = self.work / "template"
        (template / "swarm").mkdir(parents=True)
        (template / "swarm" / "config.yaml").write_text(
            yaml.safe_dump(
                {
                    "swarm_db": {"node_name": "", "advertise_addr": "", "join_addresses": []},
                    "pki_authority": {"networkID": "swarm"},
                }
            ),
            encoding="utf-8",
        )
        self.template = template
        self.ca_file = self.work / "ca.pem"
        self.ca_file.write_text(CA, encoding="utf-8")

    def render(self, role, *extra):
        out = self.work / f"out-{role}-{len(extra)}"
        subprocess.run(
            [sys.executable, str(TOOL), "render", "--template", str(self.template),
             "--out", str(out), "--node-name", "node-1", "--role", role, *extra],
            check=True, capture_output=True, text=True,
        )
        return yaml.safe_load((out / "swarm" / "config.yaml").read_text(encoding="utf-8"))

    def render_failure(self, role, *extra):
        out = self.work / f"fail-{role}-{len(extra)}"
        result = subprocess.run(
            [sys.executable, str(TOOL), "render", "--template", str(self.template),
             "--out", str(out), "--node-name", "node-1", "--role", role, *extra],
            capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0, result.stdout)
        return result.stderr

    def restore_file(self, **overrides):
        section = {
            "store": {"backend": "s3", "bucket": "payloads"},
            "custodians": [{"backend": "sp-attested-key-service", "endpoint": "https://ks"}],
            "threshold": {"k": 1, "n": 1},
        }
        section.update(overrides)
        path = self.work / f"restore-{len(overrides)}.yaml"
        path.write_text(yaml.safe_dump(section), encoding="utf-8")
        return str(path)


class Render(_RenderFixture):
    def test_bootstrap_role_declares_it_may_create_a_swarm(self):
        cfg = self.render("bootstrap")
        self.assertIs(cfg["swarm_db"]["bootstrap"], True)
        self.assertEqual(cfg["swarm_db"]["join_addresses"], [])
        self.assertNotIn("caBundle", cfg["pki_authority"])
        self.assertNotIn("servers", cfg["pki_authority"])

    def test_join_role_declares_it_may_not(self):
        cfg = self.render("join", "--peer", "10.0.0.10", "--ca", str(self.ca_file))
        self.assertIs(cfg["swarm_db"]["bootstrap"], False)
        self.assertEqual(cfg["swarm_db"]["join_addresses"], ["10.0.0.10:7946"])
        self.assertIn("BEGIN CERTIFICATE", cfg["pki_authority"]["caBundle"])
        self.assertEqual(cfg["pki_authority"]["servers"], ["10.0.0.10:9443"])

    def test_the_bootstrap_node_can_be_re_rendered_as_a_join_node(self):
        # cluster.sh promotes the bootstrap node's config this way once another
        # node serves the cluster CA, so its next boot enrols instead of
        # generating a second chain.
        cfg = self.render(
            "join", "--peer", "10.0.0.11", "--peer", "10.0.0.12", "--ca", str(self.ca_file)
        )
        self.assertIs(cfg["swarm_db"]["bootstrap"], False)
        self.assertEqual(
            cfg["swarm_db"]["join_addresses"], ["10.0.0.11:7946", "10.0.0.12:7946"]
        )
        self.assertEqual(
            cfg["pki_authority"]["servers"], ["10.0.0.11:9443", "10.0.0.12:9443"]
        )

# --- SUP-1186: the restore role --------------------------------------------


class RenderRestore(_RenderFixture):
    """A restore node is a bootstrap node that also carries a `restore` section.

    It has to be: `detect_swarm_pki_state` only reaches the restore branch when
    the config names no swarm, and that is the same shape a bootstrap config
    has. What separates the two is the section itself — and what ends the
    restore role is the promotion that takes the section away, exactly as the
    promotion to a join config ends the bootstrap role (SUP-655).
    """

    def test_restore_role_names_no_swarm_and_may_bootstrap(self):
        cfg = self.render(
            "restore", "--restore-swarm-id", "g-1",
            "--restore-config", self.restore_file(),
        )
        self.assertIs(cfg["swarm_db"]["bootstrap"], True)
        self.assertEqual(cfg["swarm_db"]["join_addresses"], [])
        self.assertNotIn("caBundle", cfg["pki_authority"])
        self.assertIs(cfg["restore"]["enabled"], True)
        self.assertEqual(cfg["restore"]["swarm_id"], "g-1")
        self.assertEqual(cfg["restore"]["store"]["backend"], "s3")

    def test_promoting_a_restored_node_clears_the_restore_section(self):
        # The restored node's next boot is `normal` by precedence either way, but
        # a config that still says `restore.enabled` on a node that has finished
        # restoring is a config an operator will one day read as an instruction.
        cfg = self.render("join", "--peer", "10.0.0.11", "--ca", str(self.ca_file))
        self.assertNotIn("restore", cfg)

    def test_a_restore_node_takes_no_peers(self):
        stderr = self.render_failure(
            "restore", "--peer", "10.0.0.11", "--ca", str(self.ca_file),
            "--restore-swarm-id", "g-1", "--restore-config", self.restore_file(),
        )
        self.assertIn("takes no --peer", stderr)

    def test_a_restore_node_needs_a_swarm_id(self):
        stderr = self.render_failure("restore", "--restore-config", self.restore_file())
        self.assertIn("--restore-swarm-id", stderr)

    def test_a_restore_node_needs_a_store_and_custodians(self):
        stderr = self.render_failure(
            "restore", "--restore-swarm-id", "g-1",
            "--restore-config", self.restore_file(store=None),
        )
        self.assertIn("'store'", stderr)

        stderr = self.render_failure(
            "restore", "--restore-swarm-id", "g-1",
            "--restore-config", self.restore_file(custodians=[]),
        )
        self.assertIn("'custodians'", stderr)

    def test_the_rendered_section_is_one_the_guest_accepts(self):
        # The renderer and the guest's reader are two files that have to agree
        # on one section, and nothing else makes them: cluster_config.py writes
        # it on an operator's workstation and pki_configure_helper.py reads it
        # inside the guest, a release apart. So this test runs both and asserts
        # the guest reaches `restore` mode on what the renderer produced.
        cfg = self.render(
            "restore", "--restore-swarm-id", "g-1",
            "--restore-config", self.restore_file(),
        )
        cfg["pki_authority"].setdefault("caBundle", "")
        cfg["pki_authority"].setdefault("servers", [])
        self.assertEqual(helper.detect_swarm_pki_state(cfg), "restore")


if __name__ == "__main__":
    unittest.main()
