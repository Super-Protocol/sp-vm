"""SUP-1041: the release tag must name the commit the image was built from.

`sp_vm_commit` is the provenance a customer is told to check out, and the three
places that decide it are three workflow files - so the contract between them
is asserted here rather than discovered on the next branch-dispatched build:

  * build-sp-vm.yml creates the tag at `github.sha`, the ref being built;
  * the reference-values action records `github.sha` by default, so the tag and
    the manifest name the same commit;
  * reference-values.yml recovers the commit from the tag on a re-publication,
    and refuses to publish when it contradicts the manifest already published.

Needs PyYAML, which the "Reference Values tests" workflow installs.
"""

import os
import unittest

import yaml

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
WORKFLOWS = os.path.join(REPO, ".github", "workflows")
ACTION = os.path.join(REPO, ".github", "actions", "reference-values", "action.yml")

GH_RELEASE = "softprops/action-gh-release"


def load(path):
    with open(path, "r", encoding="utf-8") as handle:
        return yaml.safe_load(handle)


def dispatch_inputs(workflow):
    # YAML 1.1 reads an unquoted `on` as the boolean True, which is the key
    # PyYAML gives back for a workflow trigger block.
    workflow = load(os.path.join(WORKFLOWS, workflow))
    triggers = workflow.get("on", workflow.get(True))
    return triggers["workflow_dispatch"]["inputs"]


def steps(workflow, job):
    return load(os.path.join(WORKFLOWS, workflow))["jobs"][job]["steps"]


def release_steps(all_steps):
    return [step for step in all_steps if GH_RELEASE in step.get("uses", "")]


class BuildWorkflowTest(unittest.TestCase):
    def setUp(self):
        self.steps = steps("build-sp-vm.yml", "build-asset")

    def test_the_release_is_tagged_at_the_commit_that_was_built(self):
        # Without this the GitHub API creates the tag on the default branch,
        # whatever ref the build was dispatched against.
        created = release_steps(self.steps)
        self.assertEqual(len(created), 1, "expected exactly one release-creating step")
        self.assertEqual(created[0]["with"].get("target_commitish"), "${{ github.sha }}")

    def test_the_tag_and_the_manifest_name_the_same_commit(self):
        # The action defaults sp-vm-commit to github.sha; overriding it here
        # would decouple the manifest from the tag again.
        generators = [
            step for step in self.steps if step.get("uses", "").endswith("actions/reference-values")
        ]
        self.assertEqual(len(generators), 1)
        self.assertNotIn("sp-vm-commit", generators[0].get("with", {}))
        self.assertEqual(
            load(ACTION)["inputs"]["sp-vm-commit"]["default"], "${{ github.sha }}"
        )


class RepublishWorkflowTest(unittest.TestCase):
    def setUp(self):
        self.steps = steps("reference-values.yml", "reference-values")
        self.names = [step.get("name", "") for step in self.steps]

    def test_a_contradicting_commit_is_refused_before_anything_is_published(self):
        guards = [
            index
            for index, step in enumerate(self.steps)
            if "spref check-provenance" in step.get("run", "")
        ]
        self.assertEqual(len(guards), 1, f"no provenance guard among {self.names}")
        self.assertIn("${SP_VM_COMMIT}", self.steps[guards[0]]["run"])

        published = [
            index
            for index, step in enumerate(self.steps)
            if GH_RELEASE in step.get("uses", "") or "upload-artifact" in step.get("uses", "")
        ]
        self.assertTrue(published, "the re-publish workflow publishes nothing")
        self.assertLess(
            guards[0],
            min(published),
            "the guard must run before the reference values leave the runner",
        )

    def test_the_commit_can_be_given_by_hand_for_a_release_tagged_before_the_fix(self):
        inputs = dispatch_inputs("reference-values.yml")
        self.assertIn("sp-vm-commit", inputs)
        self.assertFalse(inputs["sp-vm-commit"]["required"])

    def test_the_commit_given_by_hand_must_be_a_full_sha(self):
        # An abbreviation would be published in place of the 40-character
        # commit the build recorded. spref refuses it too; this is the early,
        # legible failure. The guard below keeps the two in step.
        resolve = [
            step for step in self.steps if step.get("name", "").startswith("Resolve the commit")
        ]
        self.assertEqual(len(resolve), 1)
        self.assertIn("^[0-9a-f]{40}$", resolve[0]["run"])


class InterpolationTest(unittest.TestCase):
    """A dispatch input is data, not shell.

    `build` and `sp-vm-commit` are free-form `type: string` inputs that end up
    in a `run:` block; interpolating them with ${{ }} pastes their value into
    the script the runner executes. They go through `env:` instead, and this
    keeps them there (SUP-1041 review).
    """

    def run_blocks(self):
        blocks = {}
        for step in steps("reference-values.yml", "reference-values"):
            if step.get("run"):
                blocks[f"reference-values.yml: {step.get('name')}"] = step["run"]
        for step in load(ACTION)["runs"]["steps"]:
            if step.get("run"):
                blocks[f"action.yml: {step.get('name')}"] = step["run"]
        return blocks

    def test_no_input_is_interpolated_into_a_shell_script(self):
        self.assertTrue(self.run_blocks())
        for where, script in self.run_blocks().items():
            self.assertNotIn("${{ inputs.", script, where)
            self.assertNotIn("${{inputs.", script, where)


if __name__ == "__main__":
    unittest.main()
