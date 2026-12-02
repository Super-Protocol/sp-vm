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

tr -d '\r\n' < "$TOKEN_FILE" \
    | skopeo login --authfile "$authfile" --username oauth2 --password-stdin ghcr.io

while read -r name digest; do
    [ -n "${name:-}" ] || continue
    baked_assert_manifest_pin "$digest" "$name"
    echo "copying ${SWARM_IMAGE_REPOSITORY}/${name}@${digest}"
    skopeo copy --authfile "$authfile" \
        "docker://${SWARM_IMAGE_REPOSITORY}/${name}@${digest}" \
        "oci-archive:${OUTPUT_DIR}/${name}.tar:${BAKED_IMAGE_TAG}"
done <<< "$BAKED_IMAGES"
