#!/bin/bash

# SUP-983: the single list of the private runtime artifacts that get built into
# the image, shared by every build step that touches them.
#
# A one-click Azure deployment must form a cluster from a provider config that
# carries no Super Protocol credential (docs/09-self-assembly.md D4), so these
# are fetched at image-build time and installed into the rootfs. The build
# holds the credential; the running node never does. Nothing is published:
# swarm-cloud and swarm-db stay internal and the ghcr packages stay private.
#
# Every entry is pinned. Release assets by the SHA-256 of the asset; container
# images by the amd64 manifest digest, which is both the pin and the platform
# selection. A moving tag such as host-agent-develop cannot be baked into a
# measured image, which is why the host-agent and SDK pins are the immutable
# snapshots swarm-cloud publishes for this purpose.
#
# public, required by the callers:
#   RELEASE_ASSETS   one "owner/repo release asset sha256" record per line
#   BAKED_IMAGES     one "name manifest-digest" record per line

set -euo pipefail

# The swarm-db version the production cloud runs (swarm-cloud
# tools/spvm/spvm_cloud.py), not the newest release: a baked default that
# nobody has run a cluster on is not a default.
SWARM_DB_RELEASE="${SWARM_DB_RELEASE:-v1.1.4}"
SWARM_DB_ASSET="${SWARM_DB_ASSET:-swarm-db-${SWARM_DB_RELEASE}-linux-amd64.tar.gz}"
SWARM_DB_ASSET_SHA256="${SWARM_DB_ASSET_SHA256:-63ffdc387823b5f8409971566c1c5924d42ef1acfcb84cb0b79c9c15265d14f4}"

HOST_AGENT_RELEASE="${HOST_AGENT_RELEASE:-release-pin-7bb0838c}"
HOST_AGENT_ASSET="${HOST_AGENT_ASSET:-swarm-host-agent-${HOST_AGENT_RELEASE}-linux-amd64.tar.gz}"
HOST_AGENT_ASSET_SHA256="${HOST_AGENT_ASSET_SHA256:-f67f587f4c723eeb6fc17ff085b72cef3e64c194c5aaab37411d939321f0ecc6}"

SDK_RELEASE="${SDK_RELEASE:-sdk-pin-7bb0838c}"
SDK_ASSET="${SDK_ASSET:-provision_plugin_sdk-1.0.0-py3-none-any.whl}"
SDK_ASSET_SHA256="${SDK_ASSET_SHA256:-37d7c23b92760c41d329552317a5ea0bb3cd96f30ca5d56e0d89523bdd81e437}"

# All five images are the same swarm-cloud revision (8de4e181), which is what
# the tag records. They are separate ghcr packages with almost no shared
# layers, so the archives cost what their own sizes say they cost.
SWARM_IMAGE_REPOSITORY="${SWARM_IMAGE_REPOSITORY:-ghcr.io/super-protocol/swarm-cloud}"
BAKED_IMAGE_TAG="${BAKED_IMAGE_TAG:-pin-8de4e181}"
SWARM_NODE_IMAGE_DIGEST="${SWARM_NODE_IMAGE_DIGEST:-sha256:06749b93b079c07c198cfbd1487fdf86f2fb815b10c2612aec364c3162d1c514}"
SWARM_GATEKEEPER_IMAGE_DIGEST="${SWARM_GATEKEEPER_IMAGE_DIGEST:-sha256:bcc53bfae230f621d31efc34d7ac200c17a0c71465a2e9ab9abf664c4d316b6d}"
SWARM_CLOUD_BACKEND_IMAGE_DIGEST="${SWARM_CLOUD_BACKEND_IMAGE_DIGEST:-sha256:ddff907308c3a10b655a33d8a8810b79b2056560aafab58f56e8f648056f5e83}"
SWARM_CLOUD_UI_IMAGE_DIGEST="${SWARM_CLOUD_UI_IMAGE_DIGEST:-sha256:73511b30b35aa24e6de01c60de3efa719b999891ee46b0d9022ab8b59f5b85d6}"
AUTH_SERVICE_IMAGE_DIGEST="${AUTH_SERVICE_IMAGE_DIGEST:-sha256:1f4d85957db64d9e0807c6034f94bbe7faab5804c5d027336bde85117560004a}"

# tags.pki_authority has advertised a "built-in default" that did not exist.
# This is it, and it needs no baking and no credential: the PKI authority is
# the one swarm-cloud component in a PUBLIC ghcr package
# (ghcr.io/super-protocol/tee-pki-authority-service, anonymous pull 200), and
# it is not under ghcr.io/super-protocol/swarm-cloud at all.
BAKED_PKI_AUTHORITY_VERSION="${BAKED_PKI_AUTHORITY_VERSION:-v5.1.0}"

RELEASE_ASSETS="$(cat <<RECORDS
Super-Protocol/swarm-db ${SWARM_DB_RELEASE} ${SWARM_DB_ASSET} ${SWARM_DB_ASSET_SHA256}
Super-Protocol/swarm-cloud ${HOST_AGENT_RELEASE} ${HOST_AGENT_ASSET} ${HOST_AGENT_ASSET_SHA256}
Super-Protocol/swarm-cloud ${SDK_RELEASE} ${SDK_ASSET} ${SDK_ASSET_SHA256}
RECORDS
)"

BAKED_IMAGES="$(cat <<RECORDS
swarm-node ${SWARM_NODE_IMAGE_DIGEST}
swarm-gatekeeper ${SWARM_GATEKEEPER_IMAGE_DIGEST}
swarm-cloud-backend ${SWARM_CLOUD_BACKEND_IMAGE_DIGEST}
swarm-cloud-ui ${SWARM_CLOUD_UI_IMAGE_DIGEST}
auth-service ${AUTH_SERVICE_IMAGE_DIGEST}
RECORDS
)"

baked_assert_sha256_pin() {
    local pin="$1" what="$2"
    [[ "$pin" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "pin for ${what} is not a SHA-256 hex digest: ${pin}" >&2; return 1; }
}

baked_assert_manifest_pin() {
    local pin="$1" what="$2"
    [[ "$pin" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || { echo "pin for ${what} is not a sha256 manifest digest: ${pin}" >&2; return 1; }
}
