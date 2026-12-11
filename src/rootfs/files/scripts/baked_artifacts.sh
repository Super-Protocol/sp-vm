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

# All five images are one swarm-cloud revision (077ba74c), which is what the
# tag records.
#
# They go into ONE shared oci: layout rather than an archive each (SUP-987).
# The blob store is content-addressed, so a layer that two images share is
# written once: after SUP-987 the three backend images are 17 identical layers
# behind three manifests, and swarm-node and swarm-cloud-backend resolve to the
# SAME manifest digest - one image under two package names. Five separate
# archives would still weigh the sum of all five and the saving would never
# reach the rootfs.
#
# A repeated digest in the table below is therefore expected, not a mistake:
# the record is per package name, because the name is what the node composes
# its image reference from, and the second ref costs the index entry alone.
SWARM_IMAGE_REPOSITORY="${SWARM_IMAGE_REPOSITORY:-ghcr.io/super-protocol/swarm-cloud}"
BAKED_IMAGE_TAG="${BAKED_IMAGE_TAG:-pin-077ba74c}"
# Subdirectory of the images export holding the shared layout. Every script
# that touches it agrees through this name; the ref of each image inside it is
# its package name.
BAKED_IMAGE_LAYOUT="${BAKED_IMAGE_LAYOUT:-store}"
SWARM_NODE_IMAGE_DIGEST="${SWARM_NODE_IMAGE_DIGEST:-sha256:9ded20e63e772111ba2e5dc9d2ca9c11ba53354cf91897cb2b29290d308cd549}"
SWARM_GATEKEEPER_IMAGE_DIGEST="${SWARM_GATEKEEPER_IMAGE_DIGEST:-sha256:0742869739bbbf4153b1abd51fc35e8cc4884f27b079c5bda34a7ffc46837096}"
SWARM_CLOUD_BACKEND_IMAGE_DIGEST="${SWARM_CLOUD_BACKEND_IMAGE_DIGEST:-sha256:9ded20e63e772111ba2e5dc9d2ca9c11ba53354cf91897cb2b29290d308cd549}"
SWARM_CLOUD_UI_IMAGE_DIGEST="${SWARM_CLOUD_UI_IMAGE_DIGEST:-sha256:40b16a5eabdc2275fa273cb3eab39472db35e2a3a711717664599c0b751d1b21}"
AUTH_SERVICE_IMAGE_DIGEST="${AUTH_SERVICE_IMAGE_DIGEST:-sha256:85e141cc0459a2fb03665199123a8b687657aa72644f100e96a8a8774198c2e4}"

# tags.pki_authority has advertised a "built-in default" that did not exist.
# This is it, and it needs no baking and no credential: the PKI authority is
# the one swarm-cloud component in a PUBLIC ghcr package
# (ghcr.io/super-protocol/tee-pki-authority-service, anonymous pull 200), and
# it is not under ghcr.io/super-protocol/swarm-cloud at all.
# v5.1.0 has no attestationMode field. The sync client always sends one, and
# that image rejects the challenge. v5.3.2 is the authority image that checks
# the mode and carries the joiner pccsUrl fix.
BAKED_PKI_AUTHORITY_VERSION="${BAKED_PKI_AUTHORITY_VERSION:-v5.3.2}"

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
