#!/usr/bin/env python3
"""Unit tests for cluster_config.py spec/node disk fields.

The guest treats the largest extra disk as LUKS state, so an OSD data disk
that is not strictly smaller would be swallowed on boot.
"""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parents[3] / "scripts" / "azure" / "cluster_config.py"


class ClusterConfigSpecTest(unittest.TestCase):
    def setUp(self):
        self.work = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__("shutil").rmtree(self.work, ignore_errors=True))
        template = self.work / "provider_config"
        (template / "swarm").mkdir(parents=True)
        (template / "swarm" / "config.yaml").write_text("pki_authority:\n  networkID: swarm\n", encoding="utf-8")
        self.template = template

    def write_spec(self, defaults, nodes=None):
        spec = {
            "name": "disk-test",
            "release": "build-1-debug",
            "provider_config": str(self.template),
            "defaults": defaults,
            "nodes": nodes or [{}, {}, {}],
        }
        path = self.work / "spec.yaml"
        path.write_text(__import__("yaml").safe_dump(spec), encoding="utf-8")
        return path

    def run_spec(self, path):
        return subprocess.run(
            [sys.executable, str(TOOL), "spec", str(path)],
            capture_output=True,
            text=True,
        )

    def test_omitted_data_disk_defaults_to_osd_size(self):
        path = self.write_spec(
            {"size": "Standard_DC8es_v6", "location": "westus", "state_disk_size": 300}
        )
        result = self.run_spec(path)
        self.assertEqual(result.returncode, 0, result.stderr)
        spec = json.loads(result.stdout)
        self.assertEqual(spec["nodes"][0]["data_disk_size"], 64)
        self.assertEqual(spec["nodes"][0]["state_disk_size"], 300)

    def test_explicit_zero_data_disk_is_kept(self):
        path = self.write_spec(
            {
                "size": "Standard_DC8es_v6",
                "location": "westus",
                "state_disk_size": 300,
                "data_disk_size": 0,
            }
        )
        result = self.run_spec(path)
        self.assertEqual(result.returncode, 0, result.stderr)
        spec = json.loads(result.stdout)
        self.assertEqual(spec["nodes"][0]["data_disk_size"], 0)

    def test_smaller_data_disk_is_accepted(self):
        path = self.write_spec(
            {
                "size": "Standard_DC8es_v6",
                "location": "westus",
                "state_disk_size": 300,
                "data_disk_size": 64,
            }
        )
        result = self.run_spec(path)
        self.assertEqual(result.returncode, 0, result.stderr)
        spec = json.loads(result.stdout)
        self.assertEqual(spec["nodes"][0]["data_disk_size"], 64)

    def test_data_disk_as_large_as_state_disk_is_rejected(self):
        path = self.write_spec(
            {
                "size": "Standard_DC8es_v6",
                "location": "westus",
                "state_disk_size": 300,
                "data_disk_size": 300,
            }
        )
        result = self.run_spec(path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must be smaller than state_disk_size", result.stderr)

    def test_data_disk_without_managed_state_disk_is_rejected(self):
        path = self.write_spec(
            {
                "size": "Standard_DC8es_v6",
                "location": "westus",
                "state_disk_size": 0,
                "data_disk_size": 64,
            }
        )
        result = self.run_spec(path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("needs a managed state_disk_size", result.stderr)


if __name__ == "__main__":
    unittest.main()
