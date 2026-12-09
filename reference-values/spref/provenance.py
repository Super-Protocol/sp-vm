"""Guard on the one manifest field that is not computed from the build output.

`sp_vm_commit` is provenance, not a measurement: it names the commit the image
was built from, and reference-values/README.md tells a customer to check it out
to reproduce everything else. The build workflow records it from `github.sha`,
so it is right by construction. A re-publication has to recover it instead, and
the only durable record of it is the release tag.

Before SUP-1041 the release tag was created at the default branch rather than
at the built commit, so for a release built from a feature branch the tag named
the wrong tree - and re-publishing would have replaced a correct
`sp_vm_commit` with that wrong commit, silently. The tag is fixed at the source
now; this guard is what makes a re-publication refuse to publish rather than
overwrite if the two ever disagree again.

A commit id here is always the full 40 characters `git rev-parse` prints.
Abbreviations are rejected rather than resolved: this module never has a
repository to resolve them against, and recording `fcdcd76` where the build
recorded `fcdcd7656853...` would change the published provenance - the exact
thing the guard exists to prevent - while looking like a match.
"""

import json
import re

_COMMIT_RE = re.compile(r"\A[0-9a-f]{40}\Z")


class ProvenanceError(Exception):
    pass


def parse_commit(value, label="commit"):
    """Normalise a full git commit id, or raise ProvenanceError."""
    if not isinstance(value, str):
        raise ProvenanceError(f"{label}: expected a commit id, got {type(value).__name__}")
    commit = value.strip().lower()
    if not _COMMIT_RE.match(commit):
        raise ProvenanceError(
            f"{label}: expected a full 40-character git commit id, got {value!r}"
        )
    return commit


def published_commit(path):
    """Return `sp_vm_commit` of an already published manifest, or None.

    None means the release predates the field: there is nothing to compare
    against, which is not an error.
    """
    try:
        with open(path, "r", encoding="utf-8") as handle:
            manifest = json.load(handle)
    except (OSError, ValueError) as exc:
        raise ProvenanceError(f"cannot read the published manifest {path}: {exc}") from exc
    if not isinstance(manifest, dict):
        raise ProvenanceError(f"{path} is not a reference-values manifest")
    commit = manifest.get("sp_vm_commit")
    if commit is None:
        return None
    return parse_commit(commit, f"{path}: sp_vm_commit")


def same_commit(left, right):
    """True when the two commit ids name the same commit."""
    return parse_commit(left) == parse_commit(right)


def check(commit, published_path, build=None):
    """Fail unless `commit` agrees with the manifest already published.

    Returns the commit already published (None when the release has none).
    """
    commit = parse_commit(commit, "the commit to record")
    published = published_commit(published_path)
    if published is None:
        return None
    if commit != published:
        where = f" of {build}" if build else ""
        raise ProvenanceError(
            f"the commit this run would record ({commit}) is not the commit the published "
            f"reference values{where} were built from ({published}).\n"
            "Publishing would replace a correct provenance with a wrong one, so it is "
            "refused. Either point the release tag at the commit the image was built "
            "from, or re-dispatch this workflow with sp-vm-commit set to that commit."
        )
    return published
