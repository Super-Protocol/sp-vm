#!/bin/bash

# SUP-983: download the private GitHub release assets that get baked into the
# image, into /releases, using the build-time token at /run/secrets/github_token.
#
# The release-asset API rather than the browser download URL: an internal
# repository answers the latter with a login page instead of a 404, and a
# checksum then reports that as a corrupt archive.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
TOKEN_FILE="${TOKEN_FILE:-/run/secrets/github_token}"
OUTPUT_DIR="${OUTPUT_DIR:-/releases}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

[ -s "$TOKEN_FILE" ] \
    || { echo "no build token at $TOKEN_FILE: pass --secret id=github_token" >&2; exit 1; }
token="$(tr -d '\r\n' < "$TOKEN_FILE")"

mkdir -p "$OUTPUT_DIR"

while read -r owner_repo release asset sha256; do
    [ -n "${owner_repo:-}" ] || continue
    baked_assert_sha256_pin "$sha256" "$asset"
    echo "fetching ${asset} from ${owner_repo}@${release}"
    asset_id="$(curl -sfL \
        -H "Authorization: token ${token}" \
        -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/${owner_repo}/releases/tags/${release}" \
        | jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .id')"
    [ -n "$asset_id" ] && [ "$asset_id" != "null" ] \
        || { echo "asset ${asset} not found in ${owner_repo}@${release}" >&2; exit 1; }
    curl -sfL \
        -H "Authorization: token ${token}" \
        -H 'Accept: application/octet-stream' \
        -o "${OUTPUT_DIR}/${asset}" \
        "https://api.github.com/repos/${owner_repo}/releases/assets/${asset_id}"
    printf '%s  %s\n' "$sha256" "${OUTPUT_DIR}/${asset}" | sha256sum --check -
done <<< "$RELEASE_ASSETS"
