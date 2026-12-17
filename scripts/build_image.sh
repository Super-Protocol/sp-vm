#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

SWARM_CLOUD_DIR="../swarm-cloud"
SCHEMA_SRC="${SWARM_CLOUD_DIR}/apps/swarm-node-e2e/fixtures/schema.yaml"
SCHEMA_SHA256="cf20aa0329c0738c5995a7e3e36b1cc16f6714dfcd94ec795954e19430c76715"

# SUP-983: the private runtime artifacts baked into the image. The build can
# fetch them itself from a BuildKit secret, but a local build would then
# re-download ~2.5 GB on every cache miss, so this script stages them once into
# a cache directory and hands them in as named build contexts. Override the
# location to share one cache between worktrees.
BAKED_CACHE="${SP_VM_BAKED_CACHE:-$PWD/.baked-cache}"

if [[ ! -d "$SWARM_CLOUD_DIR" ]]; then
  echo "Directory ${SWARM_CLOUD_DIR} not found." >&2
  echo "Clone swarm-cloud next to this repository:" >&2
  echo "  git clone git@github.com:Super-Protocol/swarm-cloud.git ${SWARM_CLOUD_DIR}" >&2
  exit 1
fi

if [[ ! -f "$SCHEMA_SRC" ]]; then
  echo "File ${SCHEMA_SRC} not found." >&2
  exit 1
fi

mkdir -p swarm-db-schema
cp "$SCHEMA_SRC" swarm-db-schema/schema.yaml
printf '%s  %s\n' "$SCHEMA_SHA256" swarm-db-schema/schema.yaml | shasum -a 256 -c

# The token never reaches a layer or a build arg; it is read here only to fill
# the cache, exactly as the CI secret is used inside the build.
if [[ -z "${GITHUB_TOKEN:-}" ]]; then
  if command -v gh >/dev/null 2>&1; then
    GITHUB_TOKEN="$(gh auth token)"
  else
    echo "Set GITHUB_TOKEN (repo read on swarm-cloud/swarm-db plus read:packages)" >&2
    echo "or install the gh CLI, so the baked private artifacts can be staged." >&2
    exit 1
  fi
fi

for tool in curl jq skopeo; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "${tool} is required to stage the baked private artifacts" >&2; exit 1; }
done

token_file="$(mktemp)"
trap 'rm -f "$token_file"' EXIT
printf '%s' "$GITHUB_TOKEN" > "$token_file"

mkdir -p "$BAKED_CACHE/releases" "$BAKED_CACHE/images"
BUILDROOT="$PWD/src/rootfs" \
TOKEN_FILE="$token_file" \
OUTPUT_DIR="$BAKED_CACHE/releases" \
  bash src/rootfs/files/scripts/fetch_private_releases.sh
# One credential locally, two in CI - see the comment on the credentials step
# in .github/workflows/build-sp-vm.yml for why they stay separate. Either way
# the token needs read:packages, which only a CLASSIC PAT can carry: a
# fine-grained PAT cannot read ghcr at all.
BUILDROOT="$PWD/src/rootfs" \
TOKEN_FILE="$token_file" \
GHCR_TOKEN_FILE="$token_file" \
OUTPUT_DIR="$BAKED_CACHE/images" \
  bash src/rootfs/files/scripts/fetch_baked_images.sh

if ! docker buildx inspect insecure-builder >/dev/null 2>&1; then
  docker buildx create --use --name insecure-builder \
    --buildkitd-flags '--allow-insecure-entitlement security.insecure'
else
  docker buildx use insecure-builder
fi

mirror_args=()
if [[ -n "${SP_VM_APT_SNAPSHOT_SEED:-}" ]]; then
  mirror_args+=(--seed-mirror "$SP_VM_APT_SNAPSHOT_SEED")
fi

python3 scripts/build_with_snapshot_fallback.py "${mirror_args[@]}" -- docker buildx build \
  -t sp-vm \
  --progress plain \
  --platform linux/amd64 \
  --allow security.insecure \
  --build-context swarm_db_schema="$(pwd)/swarm-db-schema" \
  --build-context swarm_private_releases="$BAKED_CACHE/releases" \
  --build-context swarm_baked_images="$BAKED_CACHE/images" \
  --build-arg SP_VM_BUILD_TYPE=debug \
  --build-arg SP_VM_IMAGE_VERSION=local-schema-test \
  --build-arg S3_BUCKET=local \
  --output type=local,dest=./out \
  src
