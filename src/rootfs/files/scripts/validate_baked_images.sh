#!/bin/bash

# SUP-983: verify every image in the shared oci: layout against its pinned
# amd64 manifest digest. `skopeo inspect --raw` returns the manifest bytes a
# ref resolves to, whose SHA-256 is that digest by definition - so this is the
# same pin the registry answered to, re-checked offline. Runs on whatever is in
# /images, including a directory handed in through the swarm_baked_images build
# context, so an override is held to the same pins as a fetch.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
INPUT_DIR="${INPUT_DIR:-/images}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

layout="${INPUT_DIR}/${BAKED_IMAGE_LAYOUT}"
for required in index.json oci-layout blobs; do
    test -e "${layout}/${required}" \
        || { echo "${layout} is not an OCI layout: ${required} is missing" >&2; exit 1; }
done

while read -r name digest; do
    [ -n "${name:-}" ] || continue
    baked_assert_manifest_pin "$digest" "$name"
    got="sha256:$(skopeo inspect --raw "oci:${layout}:${name}" | sha256sum | cut -d' ' -f1)"
    [ "$got" = "$digest" ] \
        || { echo "${layout}:${name} holds ${got}, pinned ${digest}" >&2; exit 1; }
    echo "verified ${name} ${digest}"
done <<< "$BAKED_IMAGES"

# The layout is the whole export; anything beside it is a leftover that would
# ship in the rootfs unmeasured by the pins above.
unexpected="$(find "$INPUT_DIR" -mindepth 1 -maxdepth 1 ! -name "$BAKED_IMAGE_LAYOUT" -print -quit)"
[ -z "$unexpected" ] \
    || { echo "baked image export must hold only ${BAKED_IMAGE_LAYOUT}/, found: $unexpected" >&2; exit 1; }

echo "shared layout verified: $(du -sh "$layout" | cut -f1) for $(grep -c . <<< "$BAKED_IMAGES") image(s)"
