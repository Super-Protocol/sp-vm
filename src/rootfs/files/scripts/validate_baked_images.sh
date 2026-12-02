#!/bin/bash

# SUP-983: verify every oci-archive in /images against its pinned amd64
# manifest digest. `skopeo inspect --raw` returns the archive's manifest bytes,
# whose SHA-256 is that digest by definition - so this is the same pin the
# registry answered to, re-checked offline. Runs on whatever is in /images,
# including a directory handed in through the swarm_baked_images build context.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
INPUT_DIR="${INPUT_DIR:-/images}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

while read -r name digest; do
    [ -n "${name:-}" ] || continue
    baked_assert_manifest_pin "$digest" "$name"
    archive="${INPUT_DIR}/${name}.tar"
    test -s "$archive" || { echo "missing baked image archive: $archive" >&2; exit 1; }
    got="sha256:$(skopeo inspect --raw "oci-archive:${archive}" | sha256sum | cut -d' ' -f1)"
    [ "$got" = "$digest" ] \
        || { echo "${archive} holds ${got}, pinned ${digest}" >&2; exit 1; }
    echo "verified ${name}.tar ${digest}"
done <<< "$BAKED_IMAGES"

unexpected="$(find "$INPUT_DIR" -mindepth 1 ! -name '*.tar' -print -quit)"
[ -z "$unexpected" ] \
    || { echo "baked image export must hold only oci-archive tars, found: $unexpected" >&2; exit 1; }
