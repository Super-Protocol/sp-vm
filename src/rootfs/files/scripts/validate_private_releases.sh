#!/bin/bash

# SUP-983: verify the baked release assets in /releases against their pins and
# lay them out under /baked. Runs on whatever is in /releases, including a
# directory handed in through the swarm_private_releases build context, so a
# local build is held to the same pins as the CI build.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
INPUT_DIR="${INPUT_DIR:-/releases}"
BAKED_DIR="${BAKED_DIR:-/baked}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

while read -r owner_repo release asset sha256; do
    [ -n "${owner_repo:-}" ] || continue
    baked_assert_sha256_pin "$sha256" "$asset"
    test -s "${INPUT_DIR}/${asset}" \
        || { echo "missing baked release asset: ${INPUT_DIR}/${asset}" >&2; exit 1; }
    printf '%s  %s\n' "$sha256" "${INPUT_DIR}/${asset}" | sha256sum --check -
done <<< "$RELEASE_ASSETS"

mkdir -p "$BAKED_DIR/bin" "$BAKED_DIR/etc" "$BAKED_DIR/python"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# swarm-db ships the bare binary at the archive root.
tar xzf "${INPUT_DIR}/${SWARM_DB_ASSET}" -C "$tmp"
install -m 755 "$tmp/swarm-db" "$BAKED_DIR/bin/swarm-db-linux-amd64"
rm -rf "${tmp:?}"/*

# swarm-host-agent ships binary, host-agent.yaml and a README under one
# directory whose name follows the tag the assets were first built under, so
# the level is stripped rather than guessed.
tar xzf "${INPUT_DIR}/${HOST_AGENT_ASSET}" --strip-components=1 -C "$tmp"
install -m 755 "$tmp/swarm-host-agent" "$BAKED_DIR/bin/swarm-host-agent"
install -m 644 "$tmp/host-agent.yaml" "$BAKED_DIR/etc/host-agent.yaml"
rm -rf "${tmp:?}"/*

# The SDK is a dependency-free pure-Python wheel, installed into the rootfs by
# install_provision_plugin_sdk.sh.
install -m 644 "${INPUT_DIR}/${SDK_ASSET}" "$BAKED_DIR/python/${SDK_ASSET}"

echo "baked release assets verified and staged under ${BAKED_DIR}"
