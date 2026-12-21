#!/bin/bash
set -euo pipefail

# Registers the optional rook-ceph ClusterService on the existing rke2 policy.
# Run it INSIDE the guest. Plugin files are published with swarm-cloud services
# and unpacked to /etc/swarm-services/rook-ceph; this script only writes SwarmDB
# rows, and only when the module is enabled in the node's provider config.
#
# Provider config is mounted at /sp. The flag lives in /sp/swarm/config.yaml:
#   rke2:
#     rook_ceph:
#       enabled: true
# Omitted or false keeps current clouds on local-path only.

CONFIG="${CONFIG:-/sp/swarm/config.yaml}"

DB_HOST=${DB_HOST:-127.0.0.1}
DB_PORT=${DB_PORT:-3306}
DB_USER=${DB_USER:-root}
DB_NAME=${DB_NAME:-swarmdb}

SERVICE_NAME=${SERVICE_NAME:-rook-ceph}
SERVICE_VERSION=${SERVICE_VERSION:-1.0.0}
CLUSTER_POLICY=${CLUSTER_POLICY:-rke2}

LOCATION_PATH=${LOCATION_PATH:-/etc/swarm-services/${SERVICE_NAME}}
MANIFEST_PATH=${MANIFEST_PATH:-${LOCATION_PATH}/manifest.yaml}
SERVICE_PK="${CLUSTER_POLICY}:${SERVICE_NAME}"

# Default OFF: a missing file, missing keys, or any value other than true
# leaves the module unregistered.
rook_ceph_enabled() {
  python3 -c '
import sys

path = sys.argv[1]
try:
    import yaml
except ImportError as error:
    print(f"PyYAML is required to read {path}: {error}", file=sys.stderr)
    raise SystemExit(1)

try:
    with open(path, "r", encoding="utf-8") as handle:
        config = yaml.safe_load(handle) or {}
except FileNotFoundError:
    print("false")
    raise SystemExit(0)
except Exception as error:
    print(f"Could not read {path}: {error}", file=sys.stderr)
    raise SystemExit(1)

if not isinstance(config, dict):
    print("false")
    raise SystemExit(0)

value = config
for key in ("rke2", "rook_ceph", "enabled"):
    value = value.get(key) if isinstance(value, dict) else None

if value is True:
    print("true")
elif isinstance(value, str) and value.strip().lower() in ("true", "yes", "1", "on"):
    print("true")
elif value == 1:
    print("true")
else:
    print("false")
' "$CONFIG"
}

if [ "$(rook_ceph_enabled)" != "true" ]; then
  echo "rook-ceph is disabled in ${CONFIG} (rke2.rook_ceph.enabled); skipping."
  exit 0
fi

if [ ! -f "$MANIFEST_PATH" ]; then
  echo "Manifest not found at: $MANIFEST_PATH" >&2
  exit 1
fi

echo "Ensuring ClusterPolicy '$CLUSTER_POLICY' already exists..."
if DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
  python3 "$(dirname "$0")/swarm-cli.py" get ClusterPolicies "$CLUSTER_POLICY" >/dev/null 2>&1; then
  echo "ClusterPolicy '$CLUSTER_POLICY' found."
else
  echo "ClusterPolicy '$CLUSTER_POLICY' not found; rook-ceph attaches to that policy and will not create a new one." >&2
  exit 1
fi

echo "Ensuring ClusterService '$SERVICE_PK'..."
if DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
  python3 "$(dirname "$0")/swarm-cli.py" get ClusterServices "$SERVICE_PK" >/dev/null 2>&1; then
  echo "ClusterService '$SERVICE_PK' already exists, skipping creation."
else
  echo "Creating ClusterService '$SERVICE_PK'..."
  DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
    python3 "$(dirname "$0")/swarm-cli.py" create ClusterServices "$SERVICE_PK" \
      --name="$SERVICE_NAME" \
      --cluster_policy="$CLUSTER_POLICY" \
      --version="$SERVICE_VERSION" \
      --location="$LOCATION_PATH"
fi

echo "Done. The provision worker will reconcile '$SERVICE_NAME' shortly."
