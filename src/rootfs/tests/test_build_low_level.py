"""Tests for pinned Ubuntu mirror manifests and low-level build selection."""

import gzip
import hashlib
import importlib.util
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[3] / "scripts/build_low_level.py"
SPEC = importlib.util.spec_from_file_location("build_low_level", SCRIPT)
low_level = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(low_level)

SNAPSHOT = "20260714T000000Z"
BASE = "ubuntu:noble"
PACKAGE = "pool/main/a/adduser/adduser_1_all.deb"
DIGEST = "a" * 64


class MirrorTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))

    def test_archive_checksums_reads_only_sha256_table(self):
        release = self.root / "InRelease"
        release.write_text(
            "Suite: noble\nSHA1:\n ignored 10 Packages\nSHA256:\n"
            f" {DIGEST} 10 {low_level.INDEXES[0]}\n"
            "SHA512:\n ignored 10 Packages\n"
        )
        self.assertEqual(low_level.archive_checksums(release), {low_level.INDEXES[0]: DIGEST})

        release.write_text("Suite: noble\n")
        with self.assertRaisesRegex(RuntimeError, "No SHA-256 table"):
            low_level.archive_checksums(release)

    def test_package_checksums_reads_selected_files_from_gzip_indexes(self):
        record = f"Package: adduser\nFilename: {PACKAGE}\nSHA256: {DIGEST}\n\n"
        for suite in low_level.POCKETS:
            for index in low_level.INDEXES:
                path = self.root / "dists" / suite / index
                path.parent.mkdir(parents=True, exist_ok=True)
                with gzip.open(path, "wt") as stream:
                    if suite == "noble" and index == low_level.INDEXES[0]:
                        stream.write(record)
        self.assertEqual(low_level.package_checksums(self.root, {PACKAGE}), {PACKAGE: DIGEST})
        with self.assertRaisesRegex(RuntimeError, "absent from the signed indices"):
            low_level.package_checksums(self.root, {"pool/missing.deb"})

    def test_apt_plan_decodes_a_package_under_pool(self):
        mirror = self.root / SNAPSHOT
        url = f"file:/mirror/{SNAPSHOT}/{PACKAGE.replace('_', '%5f')}"
        result = subprocess.CompletedProcess([], 0, f"'{url}' adduser.deb 10 MD5Sum:0\n", "")
        with patch.object(low_level.subprocess, "run", return_value=result):
            self.assertEqual(low_level.apt_package_plan(mirror, BASE, ["adduser"]), {PACKAGE})

    def test_apt_plan_rejects_traversal_and_paths_outside_pool(self):
        mirror = self.root / SNAPSHOT
        for url in (
            f"file:/mirror/{SNAPSHOT}/pool/../adduser.deb",
            f"file:/mirror/{SNAPSHOT}/pool/%2e%2e/adduser.deb",
            f"file:/mirror/{SNAPSHOT}/dists/adduser.deb",
            f"file:/mirror/other/{PACKAGE}",
        ):
            with self.subTest(url=url):
                result = subprocess.CompletedProcess([], 0, f"'{url}' adduser.deb 10 MD5Sum:0\n", "")
                with patch.object(low_level.subprocess, "run", return_value=result):
                    with self.assertRaisesRegex(RuntimeError, "Unexpected APT package path"):
                        low_level.apt_package_plan(mirror, BASE, ["adduser"])


class MirrorSelectionTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        dockerfile = root / "Dockerfile"
        dockerfile.write_text(
            f"FROM {BASE} AS low_level_builder_base\nARG UBUNTU_SNAPSHOT_ID={SNAPSHOT}\n"
        )
        packages = root / "packages.txt"
        packages.write_text("adduser\n")
        self.cache_dir = root / "cache"
        key = hashlib.sha256(f"{SNAPSHOT}\n{BASE}\nadduser".encode()).hexdigest()[:16]
        self.cached_mirror = self.cache_dir / f"{SNAPSHOT}-{key}"
        self.explicit_mirror = root / "supplied"
        release = self.explicit_mirror / SNAPSHOT / "dists/noble/InRelease"
        release.parent.mkdir(parents=True)
        release.touch()
        self.enterContext(patch.object(low_level, "DOCKERFILE", dockerfile))
        self.enterContext(patch.object(low_level, "PACKAGE_LIST", packages))
        self.build = self.enterContext(patch.object(low_level, "build"))
        self.create = self.enterContext(patch.object(low_level, "create_mirror"))

    def run_main(self, *args):
        with patch.object(sys, "argv", [str(SCRIPT), "--cache-dir", str(self.cache_dir), *args]):
            return low_level.main()

    def test_explicit_mirror_is_forwarded_without_creation(self):
        self.build.return_value = (1, True)
        self.assertEqual(self.run_main("--mirror", str(self.explicit_mirror)), 1)
        self.assertEqual([call.args[1] for call in self.build.call_args_list], [self.explicit_mirror])
        self.create.assert_not_called()

    def test_auto_mirror_creates_cache_and_retries_after_snapshot_failure(self):
        self.build.side_effect = [(1, True), (0, False)]
        self.assertEqual(self.run_main("--auto-mirror"), 0)
        self.assertEqual([call.args[1] for call in self.build.call_args_list], [None, self.cached_mirror])
        self.create.assert_called_once_with(self.cached_mirror, SNAPSHOT, BASE, ["adduser"])

    def test_auto_mirror_reuses_existing_cache(self):
        (self.cached_mirror / SNAPSHOT).mkdir(parents=True)
        self.build.return_value = (0, False)
        self.assertEqual(self.run_main("--auto-mirror"), 0)
        self.assertEqual([call.args[1] for call in self.build.call_args_list], [self.cached_mirror])
        self.create.assert_not_called()

    def test_auto_mirror_does_not_retry_other_build_failures(self):
        self.build.return_value = (1, False)
        self.assertEqual(self.run_main("--auto-mirror"), 1)
        self.assertEqual([call.args[1] for call in self.build.call_args_list], [None])
        self.create.assert_not_called()
