#!/bin/bash

# SUP-983: copy the private swarm-cloud container images into /images as
# oci-archives, using the build-time token at /run/secrets/github_token.
#
# Each image is addressed by its amd64 manifest digest. skopeo verifies that
# digest against the registry and writes the same manifest bytes into the
# archive, so validate_baked_images.sh can re-check the identical pin with no
# network and no credential. Addressing the digest also pins the platform: the
# registry tags are multi-arch indexes.
#
# The layer blobs are copied as they are stored in the registry, so an archive
# weighs what the registry's compressed image weighs.
#
# Like fetch_private_releases.sh, every image is attempted before the script
# gives up: ghcr grants are per package, and learning about one missing grant
# per build is an hour per grant.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
TOKEN_FILE="${TOKEN_FILE:-/run/secrets/github_token}"
OUTPUT_DIR="${OUTPUT_DIR:-/images}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

[ -s "$TOKEN_FILE" ] \
    || { echo "no build token at $TOKEN_FILE: pass --secret id=github_token" >&2; exit 1; }

mkdir -p "$OUTPUT_DIR"
authfile="$(mktemp)"
trap 'rm -f "$authfile"' EXIT

# ghcr accepts any username with a token as the password; a failure here is the
# token, not a package grant, so it is worth separating from the copies below.
if ! tr -d '\r\n' < "$TOKEN_FILE" \
        | skopeo login --authfile "$authfile" --username oauth2 --password-stdin ghcr.io; then
    echo "skopeo could not log in to ghcr.io: the build token is invalid or expired" >&2
    exit 1
fi

declare -a failures=()

while read -r name digest; do
    [ -n "${name:-}" ] || continue
    baked_assert_manifest_pin "$digest" "$name"
    ref="${SWARM_IMAGE_REPOSITORY}/${name}@${digest}"
    echo "copying ${ref}"
    if skopeo copy --authfile "$authfile" \
            "docker://${ref}" \
            "oci-archive:${OUTPUT_DIR}/${name}.tar:${BAKED_IMAGE_TAG}"; then
        continue
    fi
    rm -f "${OUTPUT_DIR}/${name}.tar"
    # A package the token cannot read answers 403 on the token exchange, which
    # skopeo reports as unauthorized - indistinguishable from a package that
    # does not exist, so name both.
    failures+=("${name}: the build token has no read:packages grant on ${SWARM_IMAGE_REPOSITORY}/${name}, or that digest is not in the package")
    echo "FAILED: ${failures[-1]}" >&2
done <<< "$BAKED_IMAGES"

if [ "${#failures[@]}" -gt 0 ]; then
    echo >&2
    echo "${#failures[@]} baked container image(s) could not be copied:" >&2
    printf '  - %s\n' "${failures[@]}" >&2
    echo >&2
    echo "The build token needs read:packages on EVERY package above." >&2
    exit 1
fi

echo "all baked container images copied"
