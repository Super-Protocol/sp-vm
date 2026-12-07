"""SUP-1041: a re-publication must not overwrite a correct sp_vm_commit."""

import contextlib
import io
import json
import os
import tempfile
import unittest

from spref import cli, provenance

BUILD_COMMIT = "fcdcd7656853d4a2026254d8764c01d0e38cc4b2"
MAIN_COMMIT = "7a8c733f9f752b317de6458d5804be22c81dd815"


class ManifestFile:
    def __init__(self, payload):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "reference-values.json")
        if payload is not None:
            with open(self.path, "w", encoding="utf-8") as handle:
                handle.write(payload if isinstance(payload, str) else json.dumps(payload))

    def __enter__(self):
        return self.path

    def __exit__(self, *_):
        self.dir.cleanup()


def manifest(commit=None):
    payload = {"schema": "x", "build": "build-518-release", "platforms": {}}
    if commit is not None:
        payload["sp_vm_commit"] = commit
    return ManifestFile(payload)


class PublishedCommitTest(unittest.TestCase):
    def test_reads_the_published_commit(self):
        with manifest(BUILD_COMMIT) as path:
            self.assertEqual(provenance.published_commit(path), BUILD_COMMIT)

    def test_a_release_without_the_field_has_nothing_to_compare(self):
        with manifest() as path:
            self.assertIsNone(provenance.published_commit(path))

    def test_normalises_case_and_whitespace(self):
        with manifest(f"  {BUILD_COMMIT.upper()}\n") as path:
            self.assertEqual(provenance.published_commit(path), BUILD_COMMIT)

    def test_rejects_a_value_that_is_not_a_commit(self):
        with manifest("main") as path:
            with self.assertRaises(provenance.ProvenanceError):
                provenance.published_commit(path)

    def test_rejects_a_manifest_that_is_not_json(self):
        with ManifestFile("<html>not found</html>") as path:
            with self.assertRaises(provenance.ProvenanceError):
                provenance.published_commit(path)

    def test_rejects_a_missing_manifest(self):
        with ManifestFile(None) as path:
            with self.assertRaises(provenance.ProvenanceError):
                provenance.published_commit(path)


class SameCommitTest(unittest.TestCase):
    def test_identical(self):
        self.assertTrue(provenance.same_commit(BUILD_COMMIT, BUILD_COMMIT))

    def test_an_abbreviation_of_the_same_commit(self):
        self.assertTrue(provenance.same_commit(BUILD_COMMIT[:9], BUILD_COMMIT))
        self.assertTrue(provenance.same_commit(BUILD_COMMIT, BUILD_COMMIT[:9]))

    def test_different_commits(self):
        self.assertFalse(provenance.same_commit(BUILD_COMMIT, MAIN_COMMIT))

    def test_an_abbreviation_too_short_to_mean_anything(self):
        with self.assertRaises(provenance.ProvenanceError):
            provenance.same_commit(BUILD_COMMIT[:4], BUILD_COMMIT)

    def test_not_a_commit_at_all(self):
        with self.assertRaises(provenance.ProvenanceError):
            provenance.same_commit("refs/heads/main", BUILD_COMMIT)


class CheckTest(unittest.TestCase):
    def test_agreeing_commits_pass(self):
        with manifest(BUILD_COMMIT) as path:
            self.assertEqual(provenance.check(BUILD_COMMIT, path), BUILD_COMMIT)

    def test_the_tag_pointing_at_main_is_refused(self):
        # build-518-release as it stood on 2026-12-07: image built from
        # fcdcd76 on a feature branch, tag created on main.
        with manifest(BUILD_COMMIT) as path:
            with self.assertRaises(provenance.ProvenanceError) as caught:
                provenance.check(MAIN_COMMIT, path, build="build-518-release")
        message = str(caught.exception)
        self.assertIn(MAIN_COMMIT, message)
        self.assertIn(BUILD_COMMIT, message)
        self.assertIn("build-518-release", message)

    def test_a_release_without_provenance_is_not_blocked(self):
        with manifest() as path:
            self.assertIsNone(provenance.check(MAIN_COMMIT, path))


class CliTest(unittest.TestCase):
    def run_cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.main(list(argv))
        return code, out.getvalue() + err.getvalue()

    def test_exit_code_zero_when_the_commits_agree(self):
        with manifest(BUILD_COMMIT) as path:
            code, output = self.run_cli(
                "check-provenance", "--commit", BUILD_COMMIT, "--published", path
            )
        self.assertEqual(code, 0)
        self.assertIn(BUILD_COMMIT, output)

    def test_exit_code_one_on_a_mismatch(self):
        with manifest(BUILD_COMMIT) as path:
            code, output = self.run_cli(
                "check-provenance",
                "--commit",
                MAIN_COMMIT,
                "--published",
                path,
                "--build",
                "build-518-release",
            )
        self.assertEqual(code, 1)
        self.assertIn("refused", output)


if __name__ == "__main__":
    unittest.main()
