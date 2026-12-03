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
# The registry credential is kept separate from the release-asset one even
# though one token currently fills both, so the registry half can move off a
# PAT later without touching the other. GHCR_TOKEN_FILE carries it; absent, the
# release-asset token is used.
#
# Either way it has to be a CLASSIC PAT with read:packages - a fine-grained PAT
# cannot read ghcr at all. The build's own GITHUB_TOKEN would be cheaper, but
# it cannot work here: the five packages were pushed by swarm-cloud's workflows
# and inherit that repository's access, and GitHub offers no per-repository
# grant while inheritance is on - turning it off would overwrite the access
# swarm-cloud's own builds and every user and team get today (SUP-983).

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
# All whitespace, not just newlines: see fetch_private_releases.sh.
if ! tr -d '[:space:]' < "$registry_token_file" \
        | skopeo login --authfile "$authfile" --username oauth2 --password-stdin ghcr.io; then
    echo "skopeo could not log in to ghcr.io: ${registry_token_source} was rejected." >&2
    echo "The username is a constant and need not match the token owner, so this" >&2
    echo "is the token string itself - check it was stored whole:" >&2
    raw="$(cat "$registry_token_file")"
    value="$(tr -d '[:space:]' < "$registry_token_file")"
    if [ "${#raw}" -ne "${#value}" ]; then
        echo "  the stored secret carries $(( ${#raw} - ${#value} )) whitespace character(s) around it - strip them where it is stored" >&2
    fi
    case "$value" in
        ghp_*)        echo "  ${#value} characters, classic PAT (ghp_)" >&2 ;;
        github_pat_*) echo "  ${#value} characters, fine-grained PAT - CANNOT read ghcr" >&2 ;;
        ghs_*)        echo "  ${#value} characters, Actions GITHUB_TOKEN - cannot read these packages" >&2 ;;
        *_*)          echo "  ${#value} characters, unrecognised scheme ${value%%_*}_" >&2 ;;
        *)            echo "  ${#value} characters, no scheme prefix - not a GitHub token" >&2 ;;
    esac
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
    echo "EVERY package above has to be readable by the registry credential." >&2
    echo "It must be a CLASSIC PAT carrying read:packages, on an account with" >&2
    echo "read access to Super-Protocol/swarm-cloud: a fine-grained PAT cannot" >&2
    echo "read ghcr at all, and this job's own GITHUB_TOKEN cannot either -" >&2
    echo "these packages inherit swarm-cloud's access, so GitHub offers no" >&2
    echo "per-repository grant for them (SUP-983)." >&2
    exit 1
fi

echo "all baked container images copied into ${OUTPUT_DIR}/${BAKED_IMAGE_LAYOUT}"
du -sh "${OUTPUT_DIR}/${BAKED_IMAGE_LAYOUT}" 2>/dev/null || true
