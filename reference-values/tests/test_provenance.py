"""SUP-1041: a re-publication must not overwrite a correct sp_vm_commit."""

import contextlib
import io
import json
import os
import tempfile
import unittest

from spref import cli, manifest, provenance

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


def published_manifest(commit=None):
    payload = {"schema": "x", "build": "build-518-release", "platforms": {}}
    if commit is not None:
        payload["sp_vm_commit"] = commit
    return ManifestFile(payload)


class PublishedCommitTest(unittest.TestCase):
    def test_reads_the_published_commit(self):
        with published_manifest(BUILD_COMMIT) as path:
            self.assertEqual(provenance.published_commit(path), BUILD_COMMIT)

    def test_a_release_without_the_field_has_nothing_to_compare(self):
        with published_manifest() as path:
            self.assertIsNone(provenance.published_commit(path))

    def test_normalises_case_and_whitespace(self):
        with published_manifest(f"  {BUILD_COMMIT.upper()}\n") as path:
            self.assertEqual(provenance.published_commit(path), BUILD_COMMIT)

    def test_rejects_a_value_that_is_not_a_commit(self):
        with published_manifest("main") as path:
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


class ParseCommitTest(unittest.TestCase):
    def test_a_full_commit_id(self):
        self.assertEqual(provenance.parse_commit(BUILD_COMMIT), BUILD_COMMIT)

    def test_normalises_case_and_whitespace(self):
        self.assertEqual(provenance.parse_commit(f" {BUILD_COMMIT.upper()}\n"), BUILD_COMMIT)

    def test_an_abbreviation_is_not_a_commit_id(self):
        # Resolving it is impossible here and recording it would replace the
        # published 40-character provenance with a shorter string.
        for short in (BUILD_COMMIT[:7], BUILD_COMMIT[:12], BUILD_COMMIT[:39]):
            with self.assertRaises(provenance.ProvenanceError):
                provenance.parse_commit(short)

    def test_a_ref_name_is_not_a_commit_id(self):
        for value in ("main", "refs/heads/main", "", "$(id)", BUILD_COMMIT + "0", None):
            with self.assertRaises(provenance.ProvenanceError):
                provenance.parse_commit(value)


class SameCommitTest(unittest.TestCase):
    def test_identical(self):
        self.assertTrue(provenance.same_commit(BUILD_COMMIT, BUILD_COMMIT.upper()))

    def test_different_commits(self):
        self.assertFalse(provenance.same_commit(BUILD_COMMIT, MAIN_COMMIT))

    def test_an_abbreviation_of_the_same_commit_is_refused(self):
        with self.assertRaises(provenance.ProvenanceError):
            provenance.same_commit(BUILD_COMMIT[:9], BUILD_COMMIT)

    def test_not_a_commit_at_all(self):
        with self.assertRaises(provenance.ProvenanceError):
            provenance.same_commit("refs/heads/main", BUILD_COMMIT)


class CheckTest(unittest.TestCase):
    def test_agreeing_commits_pass(self):
        with published_manifest(BUILD_COMMIT) as path:
            self.assertEqual(provenance.check(BUILD_COMMIT, path), BUILD_COMMIT)

    def test_the_tag_pointing_at_main_is_refused(self):
        # build-518-release as it stood on 2026-12-07: image built from
        # fcdcd76 on a feature branch, tag created on main.
        with published_manifest(BUILD_COMMIT) as path:
            with self.assertRaises(provenance.ProvenanceError) as caught:
                provenance.check(MAIN_COMMIT, path, build="build-518-release")
        message = str(caught.exception)
        self.assertIn(MAIN_COMMIT, message)
        self.assertIn(BUILD_COMMIT, message)
        self.assertIn("build-518-release", message)

    def test_a_release_without_provenance_is_not_blocked(self):
        with published_manifest() as path:
            self.assertIsNone(provenance.check(MAIN_COMMIT, path))

    def test_an_abbreviated_commit_is_refused_even_when_it_is_a_prefix(self):
        # The sp-vm-commit dispatch input ends up here. Accepting fcdcd76
        # against a published fcdcd7656853... would re-publish the release
        # under a shorter sp_vm_commit than the build recorded.
        with published_manifest(BUILD_COMMIT) as path:
            with self.assertRaises(provenance.ProvenanceError):
                provenance.check(BUILD_COMMIT[:7], path, build="build-518-release")

    def test_an_abbreviated_commit_is_refused_with_nothing_to_compare(self):
        with published_manifest() as path:
            with self.assertRaises(provenance.ProvenanceError):
                provenance.check(BUILD_COMMIT[:7], path)


class CliTest(unittest.TestCase):
    def run_cli(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.main(list(argv))
        return code, out.getvalue() + err.getvalue()

    def test_exit_code_zero_when_the_commits_agree(self):
        with published_manifest(BUILD_COMMIT) as path:
            code, output = self.run_cli(
                "check-provenance", "--commit", BUILD_COMMIT, "--published", path
            )
        self.assertEqual(code, 0)
        self.assertIn(BUILD_COMMIT, output)

    def test_exit_code_one_on_a_mismatch(self):
        with published_manifest(BUILD_COMMIT) as path:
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


class RecordedCommitTest(unittest.TestCase):
    """`spref generate` is the step that writes sp_vm_commit into the manifest."""

    def test_an_abbreviation_never_reaches_the_manifest(self):
        with self.assertRaises(manifest.ManifestError) as caught:
            manifest.build("build-518-release", "unused", sp_vm_commit=BUILD_COMMIT[:7])
        self.assertIn("40-character", str(caught.exception))

    def test_a_ref_name_never_reaches_the_manifest(self):
        with self.assertRaises(manifest.ManifestError):
            manifest.build("build-518-release", "unused", sp_vm_commit="main")


if __name__ == "__main__":
    unittest.main()
