#!/bin/bash
set -euo pipefail

# Paths are overridable so the suite in src/rootfs/tests can run this script
# against a fixture tree. On a node every default is the real location.
CONFIG="${SWARM_INIT_CONFIG:-/sp/swarm/config.yaml}"
BIN_DIR="${SWARM_INIT_BIN_DIR:-/usr/local/bin}"
ETC_SWARM="${SWARM_INIT_ETC_SWARM:-/etc/swarm}"
SERVICES_DIR="${SWARM_INIT_SERVICES_DIR:-/etc/swarm-services}"
# SUP-983: the private runtime artifacts built into the image, and the record
# of which versions they are. Absent in an image built without them, in which
# case every tags.* entry is required exactly as it was before.
BAKED_ROOT="${SWARM_INIT_BAKED_ROOT:-/usr/local/lib/swarm-baked}"
BAKED_IMAGE_LIST="${SWARM_INIT_BAKED_IMAGE_LIST:-$ETC_SWARM/baked-images}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [swarm-init] $*"; }

log "starting swarm initialization"

BAKED_SWARM_DB_VERSION=""
BAKED_HOST_AGENT_VERSION=""
BAKED_SDK_VERSION=""
BAKED_IMAGE_TAG=""
BAKED_PKI_AUTHORITY_VERSION=""
if [ -r "$BAKED_ROOT/versions.env" ]; then
    # shellcheck source=/dev/null
    . "$BAKED_ROOT/versions.env"
    log "image carries built-in components: swarm-db ${BAKED_SWARM_DB_VERSION}, host-agent ${BAKED_HOST_AGENT_VERSION}, sdk ${BAKED_SDK_VERSION}, images ${BAKED_IMAGE_TAG}"
fi

# Claims the built-in copy of one container image: sets BAKED_TAG to the tag it
# will be imported under and records its name for swarm-images-load.service.
# Returns non-zero when the image is not built into this release, so each
# default is gated on the shared layout really holding that ref rather than on
# the version record alone.
#
# Only the images a tags.* entry did NOT override are recorded. An operator
# config that pins its own tags keeps paying for a registry pull and nothing
# else; importing images it will never run would add minutes of disk work to
# every boot of every existing cluster.
BAKED_IMAGE_LAYOUT_DIR="${SWARM_INIT_BAKED_LAYOUT:-$BAKED_ROOT/images/store}"
declare -a BAKED_IMAGES_TO_LOAD=()
BAKED_TAG=""
use_baked_image() {
    local name="$1" recorded
    BAKED_TAG=""
    [ -n "$BAKED_IMAGE_TAG" ] || return 1
    [ -s "$BAKED_IMAGE_LAYOUT_DIR/index.json" ] || return 1
    # The images share one OCI layout, so presence is a ref in its index
    # rather than a file of its own.
    python3 - "$BAKED_IMAGE_LAYOUT_DIR/index.json" "$name" <<'PYEOF' || return 1
import json, sys
index, want = sys.argv[1], sys.argv[2]
try:
    manifests = json.load(open(index)).get("manifests", [])
except (OSError, ValueError):
    raise SystemExit(1)
refs = {m.get("annotations", {}).get("org.opencontainers.image.ref.name") for m in manifests}
raise SystemExit(0 if want in refs else 1)
PYEOF
    BAKED_TAG="$BAKED_IMAGE_TAG"
    # Two tags can name one image: the gatekeeper flavours share a ref.
    for recorded in ${BAKED_IMAGES_TO_LOAD[@]+"${BAKED_IMAGES_TO_LOAD[@]}"}; do
        [ "$recorded" = "$name" ] && return 0
    done
    BAKED_IMAGES_TO_LOAD+=("$name")
}

# Read a scalar value from /sp/swarm/config.yaml via python3+pyyaml
cfg() {
    python3 -c "
import yaml
c = yaml.safe_load(open('$CONFIG')) or {}
v = c
for k in '$1'.split('.'):
    v = v.get(k) if isinstance(v, dict) else None
print('' if v is None else v)"
}

GITHUB_TOKEN=$(cfg "github.token")
SWARM_DB_TAG=$(cfg "tags.swarm_db")
HOST_AGENT_TAG=$(cfg "tags.host_agent")
SWARM_NODE_TAG=$(cfg "tags.swarm_node")
SDK_TAG=$(cfg "tags.sdk")
SERVICES_TAG=$(cfg "tags.services")
SWARM_CLOUD_API_TAG=$(cfg "tags.swarm_cloud_api")
SWARM_CLOUD_UI_TAG=$(cfg "tags.swarm_cloud_ui")
AUTH_SERVICE_TAG=$(cfg "tags.auth_service")
PKI_AUTHORITY_TAG=$(cfg "tags.pki_authority")
GATEKEEPER_S3_IMAGE=$(cfg "tags.gatekeeper_s3_image")
GATEKEEPER_HARBOR_IMAGE=$(cfg "tags.gatekeeper_harbor_image")

# Download a GitHub release asset to a local file path
# Usage: download_github_asset <owner> <repo> <tag> <filename> <dest>
download_github_asset() {
    local owner="$1" repo="$2" tag="$3" filename="$4" dest="$5"
    local auth_args=()
    [ -n "$GITHUB_TOKEN" ] && auth_args=(-H "Authorization: token $GITHUB_TOKEN")

    local rel_file; rel_file=$(mktemp)
    if ! curl -sf "${auth_args[@]}" \
            "https://api.github.com/repos/$owner/$repo/releases/tags/$tag" \
            -o "$rel_file"; then
        rm -f "$rel_file"
        if [ "${DOWNLOAD_GITHUB_ASSET_QUIET:-0}" != "1" ]; then
            log "ERROR: failed to fetch release info for $owner/$repo@$tag"
        fi
        return 1
    fi

    local asset_id
    asset_id=$(python3 -c "
import json
with open('$rel_file') as f:
    data = json.load(f)
for a in data.get('assets', []):
    if a['name'] == '$filename':
        print(a['id']); break
" 2>/dev/null || true)
    rm -f "$rel_file"

    if [ -z "$asset_id" ]; then
        log "ERROR: asset '$filename' not found in $owner/$repo@$tag"
        return 1
    fi

    curl -sfL "${auth_args[@]}" \
        -H "Accept: application/octet-stream" \
        -o "$dest" \
        "https://api.github.com/repos/$owner/$repo/releases/assets/$asset_id"
}

# Install swarm-db binary from GitHub Releases (idempotent: skip if already
# installed), or from the copy built into the image when tags.swarm_db is empty.
if [ -n "$SWARM_DB_TAG" ]; then
    if [ -f "$BIN_DIR/swarm-db-linux-amd64" ]; then
        log "swarm-db already installed, skipping"
    else
        log "installing swarm-db $SWARM_DB_TAG..."
        FILENAME="swarm-db-${SWARM_DB_TAG}-linux-amd64.tar.gz"
        TMP=$(mktemp -d)
        download_github_asset "Super-Protocol" "swarm-db" "$SWARM_DB_TAG" "$FILENAME" "$TMP/swarm-db.tar.gz"
        tar xzf "$TMP/swarm-db.tar.gz" -C "$TMP"
        install -m 755 "$TMP/swarm-db" "$BIN_DIR/swarm-db-linux-amd64"
        rm -rf "$TMP"
        log "swarm-db $SWARM_DB_TAG installed"
    fi
elif [ -x "$BAKED_ROOT/bin/swarm-db-linux-amd64" ]; then
    # swarm-db.service is ConditionPathExists on this file and silently skips
    # the unit when it is missing, which is how an image that promised a
    # built-in binary it did not have produced a node with no database and no
    # error (SUP-983).
    log "tags.swarm_db not set, installing built-in swarm-db $BAKED_SWARM_DB_VERSION"
    install -m 755 "$BAKED_ROOT/bin/swarm-db-linux-amd64" "$BIN_DIR/swarm-db-linux-amd64"
else
    log "ERROR: tags.swarm_db is not set and this image has no built-in swarm-db binary"
    exit 1
fi

# Install provision-plugin-sdk from GitHub Releases (pip install is idempotent)
if [ -n "$SDK_TAG" ]; then
    log "installing provision-plugin-sdk $SDK_TAG..."
    SDK_RELEASE_TAG="sdk-${SDK_TAG}"
    FILENAME="provision-plugin-sdk-${SDK_TAG}.tar.gz"
    TMP=$(mktemp -d)
    download_github_asset "Super-Protocol" "swarm-cloud" "$SDK_RELEASE_TAG" "$FILENAME" "$TMP/sdk.tar.gz"
    tar xzf "$TMP/sdk.tar.gz" -C "$TMP"
    pip3 install --break-system-packages --quiet "$TMP"
    rm -rf "$TMP"
    log "provision-plugin-sdk $SDK_TAG installed"
elif [ -n "$BAKED_SDK_VERSION" ]; then
    # Installed into the rootfs at image-build time
    # (install_provision_plugin_sdk.sh), so there is nothing to do here.
    log "tags.sdk not set, using built-in provision-plugin-sdk $BAKED_SDK_VERSION"
else
    log "ERROR: tags.sdk is not set and this image has no built-in provision-plugin-sdk"
    exit 1
fi

# Download swarm-services from GitHub Pages into /etc/swarm-services (always overwrite)
# URL: https://super-protocol.github.io/swarm-cloud-services/<tags.services>/
if [ -n "$SERVICES_TAG" ]; then
    log "downloading swarm-services $SERVICES_TAG..."
    TMP=$(mktemp -d)
    INDEX_URL="https://super-protocol.github.io/swarm-cloud-services/${SERVICES_TAG}/index.json?v=$(date +%s)"
    INDEX_FILE="$TMP/index.json"

    if ! curl -sfL --retry 5 --retry-all-errors --retry-delay 2 "$INDEX_URL" -o "$INDEX_FILE"; then
        rm -rf "$TMP"
        log "ERROR: failed to fetch services index from $INDEX_URL"
        exit 1
    fi

    SERVICES_TAG="$SERVICES_TAG" INDEX_FILE="$INDEX_FILE" TMP_DIR="$TMP" \
    SERVICES_DIR="$SERVICES_DIR" \
    python3 - << 'PYEOF'
import hashlib, json, os, shutil, subprocess, zipfile

services_tag = os.environ['SERVICES_TAG']
index_file = os.environ['INDEX_FILE']
tmp_dir = os.environ['TMP_DIR']
services_dir = os.environ.get('SERVICES_DIR') or '/etc/swarm-services'
base_url = f'https://super-protocol.github.io/swarm-cloud-services/{services_tag}'

with open(index_file) as f:
    data = json.load(f)

services = data.get('services') or []
if not services:
    print('ERROR: services index has no entries', flush=True)
    raise SystemExit(1)

os.makedirs(services_dir, exist_ok=True)

for entry in services:
    service_name = entry['name']
    filename = entry['file']
    expected_sha = entry['sha256']
    dest = os.path.join(tmp_dir, filename)
    # ?v={sha} busts GitHub Pages cache (max-age=600) so a republish of the
    # same tag cannot pair a fresh index with a stale zip.
    url = f'{base_url}/{filename}?v={expected_sha}'

    subprocess.run(
        ['curl', '-sfL', '--retry', '5', '--retry-all-errors', '--retry-delay', '2', '-o', dest, url],
        check=True,
    )

    actual_sha = hashlib.sha256(open(dest, 'rb').read()).hexdigest()
    if actual_sha != expected_sha:
        print(
            f'ERROR: sha256 mismatch for {filename}: expected {expected_sha}, got {actual_sha}',
            flush=True,
        )
        raise SystemExit(1)

    svc_dir = os.path.join(services_dir, service_name)
    shutil.rmtree(svc_dir, ignore_errors=True)
    os.makedirs(svc_dir, exist_ok=True)
    with zipfile.ZipFile(dest, 'r') as zf:
        zf.extractall(svc_dir)

    if not os.path.exists(os.path.join(svc_dir, 'manifest.yaml')):
        print(f'ERROR: manifest.yaml not found in {service_name}', flush=True)
        raise SystemExit(1)

    main_py = os.path.join(svc_dir, 'main.py')
    if os.path.exists(main_py):
        os.chmod(main_py, 0o755)

    print(f'installed service: {service_name}', flush=True)
PYEOF
    rm -rf "$TMP"
    log "swarm-services $SERVICES_TAG installed"
else
    log "tags.services not set, skipping swarm-services download"
fi

# Install swarm-host-agent from GitHub Releases (idempotent: skip if already installed)
# Tag format: "host-agent-vX.Y.Z" → release tag "release-vX.Y.Z"
if [ -n "$HOST_AGENT_TAG" ]; then
    if [ -f "$BIN_DIR/swarm-host-agent" ]; then
        log "swarm-host-agent already installed, skipping"
    else
        log "installing swarm-host-agent $HOST_AGENT_TAG..."
        if [[ "$HOST_AGENT_TAG" == "develop" || "$HOST_AGENT_TAG" == "main" ]]; then
            RELEASE_TAG="host-agent-$HOST_AGENT_TAG"
            FILENAME="swarm-host-agent-${HOST_AGENT_TAG}-linux-amd64.tar.gz"
        elif [[ "$HOST_AGENT_TAG" == release-* ]]; then
            RELEASE_TAG="$HOST_AGENT_TAG"
            FILENAME="swarm-host-agent-${RELEASE_TAG}-linux-amd64.tar.gz"
        elif [[ "$HOST_AGENT_TAG" == host-agent-* ]]; then
            VERSION="${HOST_AGENT_TAG#host-agent-}"
            RELEASE_TAG="release-$VERSION"
            FILENAME="swarm-host-agent-${RELEASE_TAG}-linux-amd64.tar.gz"
        else
            RELEASE_TAG="release-$HOST_AGENT_TAG"
            FILENAME="swarm-host-agent-${RELEASE_TAG}-linux-amd64.tar.gz"
        fi
        TMP=$(mktemp -d)
        download_github_asset "Super-Protocol" "swarm-cloud" "$RELEASE_TAG" "$FILENAME" "$TMP/host-agent.tar.gz"
        tar xzf "$TMP/host-agent.tar.gz" -C "$TMP"
        EXTRACT_DIR=$(ls -1 "$TMP" | grep -v 'host-agent\.tar\.gz' | head -1)
        install -m 755 "$TMP/$EXTRACT_DIR/swarm-host-agent" "$BIN_DIR/swarm-host-agent"
        mkdir -p "$ETC_SWARM"
        cp "$TMP/$EXTRACT_DIR/host-agent.yaml" "$ETC_SWARM/host-agent.yaml"
        rm -rf "$TMP"
        log "swarm-host-agent $RELEASE_TAG installed"
        systemctl enable swarm-host-agent.service
    fi
elif [ -x "$BAKED_ROOT/bin/swarm-host-agent" ]; then
    log "tags.host_agent not set, installing built-in swarm-host-agent $BAKED_HOST_AGENT_VERSION"
    install -m 755 "$BAKED_ROOT/bin/swarm-host-agent" "$BIN_DIR/swarm-host-agent"
    mkdir -p "$ETC_SWARM"
    install -m 644 "$BAKED_ROOT/etc/host-agent.yaml" "$ETC_SWARM/host-agent.yaml"
    systemctl enable swarm-host-agent.service
else
    log "ERROR: tags.host_agent is not set and this image has no built-in swarm-host-agent"
    exit 1
fi

# Authenticate to ghcr.io for pulling container images (idempotent). A config
# that sets no tags.* needs no token: every private image it uses is built into
# this release and imported from disk by swarm-images-load.service.
if [ -n "$GITHUB_TOKEN" ]; then
    log "authenticating to ghcr.io..."
    echo "$GITHUB_TOKEN" | podman login ghcr.io -u oauth2 --password-stdin
    log "ghcr.io login successful"
else
    log "github.token not set, skipping ghcr.io login (private images come from the image, public ones need no login)"
fi

# SUP-983: container image tags. Each empty tags.* entry falls back to the
# version built into this image, which also records its archive for
# swarm-images-load.service. A tag the config DID set is left exactly as it
# was: it names a registry image and is pulled at runtime as before.
if [ -z "$SWARM_NODE_TAG" ] && use_baked_image swarm-node; then
    SWARM_NODE_TAG="$BAKED_TAG"
fi
if [ -z "$SWARM_CLOUD_API_TAG" ] && use_baked_image swarm-cloud-backend; then
    SWARM_CLOUD_API_TAG="$BAKED_TAG"
fi
if [ -z "$SWARM_CLOUD_UI_TAG" ] && use_baked_image swarm-cloud-ui; then
    SWARM_CLOUD_UI_TAG="$BAKED_TAG"
fi
if [ -z "$AUTH_SERVICE_TAG" ] && use_baked_image auth-service; then
    AUTH_SERVICE_TAG="$BAKED_TAG"
fi
if [ -z "$GATEKEEPER_S3_IMAGE" ] && use_baked_image swarm-gatekeeper; then
    GATEKEEPER_S3_IMAGE="$BAKED_TAG"
fi
if [ -z "$GATEKEEPER_HARBOR_IMAGE" ] && use_baked_image swarm-gatekeeper; then
    GATEKEEPER_HARBOR_IMAGE="$BAKED_TAG"
fi
# The PKI authority image is public, so its built-in default is a version to
# pull rather than an archive to import.
if [ -z "$PKI_AUTHORITY_TAG" ] && [ -n "$BAKED_PKI_AUTHORITY_VERSION" ]; then
    log "tags.pki_authority not set, using built-in default $BAKED_PKI_AUTHORITY_VERSION"
    PKI_AUTHORITY_TAG="$BAKED_PKI_AUTHORITY_VERSION"
fi

# The import list for swarm-images-load.service. Always rewritten, including to
# empty, so a boot never acts on the previous boot's list.
mkdir -p "$ETC_SWARM"
: > "$BAKED_IMAGE_LIST"
if [ "${#BAKED_IMAGES_TO_LOAD[@]}" -gt 0 ]; then
    printf '%s\n' "${BAKED_IMAGES_TO_LOAD[@]}" > "$BAKED_IMAGE_LIST"
    log "built-in images to import under tag ${BAKED_IMAGE_TAG} (${#BAKED_IMAGES_TO_LOAD[@]}): ${BAKED_IMAGES_TO_LOAD[*]}"
else
    log "no built-in images to import: every image tag comes from the config"
fi

# Generate swarm-node.env for swarm-node.service EnvironmentFile (idempotent)
log "generating $ETC_SWARM/swarm-node.env..."
mkdir -p "$ETC_SWARM"
cat > "$ETC_SWARM/swarm-node.env" << EOF
SWARM_NODE_TAG=${SWARM_NODE_TAG}
SWARM_CLOUD_API_TAG=${SWARM_CLOUD_API_TAG}
SWARM_CLOUD_UI_TAG=${SWARM_CLOUD_UI_TAG}
AUTH_SERVICE_TAG=${AUTH_SERVICE_TAG}
GATEKEEPER_S3_IMAGE=${GATEKEEPER_S3_IMAGE}
GATEKEEPER_HARBOR_IMAGE=${GATEKEEPER_HARBOR_IMAGE}
EOF

# Generate swarm-host-agent.env for swarm-host-agent.service EnvironmentFile (idempotent)
log "generating $ETC_SWARM/swarm-host-agent.env..."
cat > "$ETC_SWARM/swarm-host-agent.env" << EOF
SWARM_CLOUD_API_TAG=${SWARM_CLOUD_API_TAG}
SWARM_CLOUD_UI_TAG=${SWARM_CLOUD_UI_TAG}
AUTH_SERVICE_TAG=${AUTH_SERVICE_TAG}
PKI_AUTHORITY_TAG=${PKI_AUTHORITY_TAG}
GATEKEEPER_S3_IMAGE=${GATEKEEPER_S3_IMAGE}
GATEKEEPER_HARBOR_IMAGE=${GATEKEEPER_HARBOR_IMAGE}
EOF

log "swarm-init completed successfully"
