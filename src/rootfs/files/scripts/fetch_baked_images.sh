#!/bin/bash

# SUP-983: copy the private swarm-cloud container images into one shared oci:
# layout under /images, using the build-time token.
#
# Each image is addressed by its amd64 manifest digest. skopeo verifies that
# digest against the registry and writes the same manifest bytes into the
# layout, so validate_baked_images.sh can re-check the identical pin with no
# network and no credential. Addressing the digest also pins the platform: the
# registry tags are multi-arch indexes.
#
# The layer blobs are copied as the registry stores them, so the layout weighs
# what the registry's compressed images weigh - minus everything they share,
# because one layout has one content-addressed blob store (SUP-987).
#
# Like fetch_private_releases.sh, every image is attempted before the script
# gives up: ghcr grants are per package, and learning about one missing grant
# per build is an hour per grant.
#
# The registry credential is separate from the release-asset one, because the
# cheapest way to read these packages is not a token anyone has to issue: each
# package can grant Actions access to Super-Protocol/sp-vm, after which the
# build's own short-lived GITHUB_TOKEN can pull them - nothing to rotate and
# nothing to leak. GHCR_TOKEN_FILE carries that. When it is absent the
# release-asset token is used instead, which then has to be a CLASSIC PAT with
# read:packages, since a fine-grained PAT cannot read ghcr at all.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
TOKEN_FILE="${TOKEN_FILE:-/run/secrets/github_token}"
GHCR_TOKEN_FILE="${GHCR_TOKEN_FILE:-/run/secrets/ghcr_token}"
OUTPUT_DIR="${OUTPUT_DIR:-/images}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

if [ -s "$GHCR_TOKEN_FILE" ]; then
    registry_token_file="$GHCR_TOKEN_FILE"
    registry_token_source="the build job's own GITHUB_TOKEN"
elif [ -s "$TOKEN_FILE" ]; then
    registry_token_file="$TOKEN_FILE"
    registry_token_source="the release-asset build token"
else
    echo "no registry token: pass --secret id=ghcr_token (preferred) or --secret id=github_token" >&2
    exit 1
fi

mkdir -p "$OUTPUT_DIR"
authfile="$(mktemp)"
trap 'rm -f "$authfile"' EXIT

# ghcr accepts any username with the token as the password, and it validates
# only the token - not what the token may read. So a login that succeeds says
# nothing about package access, and the per-image failures below are where a
# missing grant actually shows up.
echo "logging in to ghcr.io with ${registry_token_source}"
if ! tr -d '\r\n' < "$registry_token_file" \
        | skopeo login --authfile "$authfile" --username oauth2 --password-stdin ghcr.io; then
    echo "skopeo could not log in to ghcr.io: ${registry_token_source} is invalid or expired" >&2
    exit 1
fi

declare -a failures=()

while read -r name digest; do
    [ -n "${name:-}" ] || continue
    baked_assert_manifest_pin "$digest" "$name"
    ref="${SWARM_IMAGE_REPOSITORY}/${name}@${digest}"
    echo "copying ${ref}"
    # The ref inside the layout is the package name: it is what the node
    # composes its image reference from, and two names may share one digest.
    if skopeo copy --authfile "$authfile" \
            "docker://${ref}" \
            "oci:${OUTPUT_DIR}/${BAKED_IMAGE_LAYOUT}:${name}"; then
        continue
    fi
    # A package the credential cannot read answers 403 on the token exchange,
    # which skopeo reports as unauthorized - indistinguishable from a package
    # that does not exist, so name both.
    failures+=("${SWARM_IMAGE_REPOSITORY}/${name}: not readable by ${registry_token_source}, or ${digest} is not in that package")
    echo "FAILED: ${failures[-1]}" >&2
done <<< "$BAKED_IMAGES"

if [ "${#failures[@]}" -gt 0 ]; then
    # A partial layout is not a usable one, and leaving it behind would let a
    # local build's cache look populated.
    rm -rf "${OUTPUT_DIR}/${BAKED_IMAGE_LAYOUT}"
    echo >&2
    echo "${#failures[@]} baked container image(s) could not be copied:" >&2
    printf '  - %s\n' "${failures[@]}" >&2
    echo >&2
    echo "EVERY package above has to be readable. Either grant each one Actions" >&2
    echo "access to this repository (package settings -> Manage Actions access" >&2
    echo "-> add Super-Protocol/sp-vm with role Read), which is what lets the" >&2
    echo "job's own GITHUB_TOKEN pull it, or supply a CLASSIC PAT with" >&2
    echo "read:packages - a fine-grained PAT cannot read ghcr." >&2
    exit 1
fi

echo "all baked container images copied into ${OUTPUT_DIR}/${BAKED_IMAGE_LAYOUT}"
du -sh "${OUTPUT_DIR}/${BAKED_IMAGE_LAYOUT}" 2>/dev/null || true
