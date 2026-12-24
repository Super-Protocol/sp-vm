#!/bin/bash
set -euo pipefail

# Registers the rook-ceph ClusterService on the existing rke2 policy.
# Run it INSIDE the guest. Plugin files are published with swarm-cloud services
# and unpacked to /etc/swarm-services/rook-ceph; this script only writes SwarmDB
# rows. Rook-Ceph always installs with rke2; there is no provider-config flag
# that can skip it.

DB_HOST=${DB_HOST:-127.0.0.1}
DB_PORT=${DB_PORT:-3306}
DB_USER=${DB_USER:-root}
DB_NAME=${DB_NAME:-swarmdb}

SERVICE_NAME=${SERVICE_NAME:-rook-ceph}
SERVICE_VERSION=${SERVICE_VERSION:-1.0.1}
CLUSTER_POLICY=${CLUSTER_POLICY:-rke2}

LOCATION_PATH=${LOCATION_PATH:-/etc/swarm-services/${SERVICE_NAME}}
MANIFEST_PATH=${MANIFEST_PATH:-${LOCATION_PATH}/manifest.yaml}
SERVICE_PK="${CLUSTER_POLICY}:${SERVICE_NAME}"

if [ ! -f "$MANIFEST_PATH" ]; then
  echo "ERROR: rook-ceph plugin bundle is missing at $MANIFEST_PATH." >&2
  echo "ERROR: always-on rook-ceph needs a swarm-services release that includes /etc/swarm-services/rook-ceph." >&2
  echo "ERROR: skipping ClusterService registration so later swarm-service launchers can still run." >&2
  exit 0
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
