#!/usr/bin/env python3
"""Always-on rook-ceph needs a separate unused OSD disk, never the LUKS state disk."""

import unittest
from pathlib import Path

REPOSITORY_ROOT = Path(__file__).resolve().parents[3]


class GcpLauncherOsdDiskTest(unittest.TestCase):
    def setUp(self):
        self.script = (REPOSITORY_ROOT / "scripts" / "gcp" / "run_custom_conf_vm.sh").read_text(encoding="utf-8")

    def test_state_and_osd_use_distinct_device_names(self):
        self.assertIn('STATE_DISK_DEVICE_NAME="${STATE_DISK_DEVICE_NAME:-sp-state}"', self.script)
        self.assertIn('OSD_DISK_DEVICE_NAME="${OSD_DISK_DEVICE_NAME:-osd-disk}"', self.script)
        self.assertIn('device-name=${STATE_DISK_DEVICE_NAME}', self.script)
        self.assertIn('device-name=${OSD_DISK_DEVICE_NAME}', self.script)
        self.assertNotIn("device-name=data-disk", self.script)

    def test_osd_disk_must_be_smaller_than_state(self):
        self.assertIn("must be smaller than --data-disk-size", self.script)
        self.assertIn("google-data-disk is the LUKS", self.script)


if __name__ == "__main__":
    unittest.main()
