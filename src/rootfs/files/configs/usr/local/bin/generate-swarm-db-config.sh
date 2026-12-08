#!/bin/bash
set -euo pipefail

# Renders /etc/swarm-db/config.yaml from /sp/swarm/config.yaml at every
# swarm-db.service start (ExecStartPre).
#
# SUP-988: memberlist.join_addresses is NOT read off the config directly any
# more. A self-assembly deployment (pki_authority.caDiscovery: peers) has no
# orchestrator to write swarm_db.join_addresses and lists its whole deployment
# in swarm_db.peers instead (docs/09-self-assembly.md), so a node rendering
# join_addresses from the legacy field alone came up with an empty gossip
# bootstrap list and formed a one-node cluster - the PKI chain assembled, the
# store did not. Which of the two surfaces answers is decided once, by the same
# caDiscovery gate that decides the vm-mode:
#
#   pki_configure_helper.py swarm-db-join-addresses
#
# SUP-984: that answer also depends on this node's vm-mode, so the word
# pki-vm-mode.service wrote is passed in. A SEED creating the swarm must join
# nothing - swarm-db treats a failed initial join as fatal, and on a cluster
# that does not exist yet none of its peers is listening, so a seed handed
# `peers` minus self exited and restarted every 5s and the deployment never
# assembled. The helper decides; this script only hands it the inputs.
#
# The paths below are overridable so the suite in src/rootfs/tests can run this
# script against a throwaway root; nothing in the image sets them.

CONFIG="${SP_SWARM_DB_SWARM_CONFIG:-/sp/swarm/config.yaml}"
SWARM_KEY_FILE="${SP_SWARM_DB_SWARM_KEY_FILE:-/etc/swarm/swarm.key}"
OUTPUT="${SP_SWARM_DB_OUTPUT:-/etc/swarm-db/config.yaml}"
DATA_DIR="${SP_SWARM_DB_DATA_DIR:-/var/lib/swarm-db}"
SCHEMA_FILE="${SP_SWARM_DB_SCHEMA_FILE:-/etc/swarm-db/schema.yaml}"
HELPER="${SP_SWARM_DB_HELPER:-/usr/local/bin/pki-authority/pki_configure_helper.py}"
VM_MODE_FILE="${SP_SWARM_DB_VM_MODE_FILE:-/etc/swarm/swarm-vm-mode}"
PYTHON_BIN="${SP_SWARM_DB_PYTHON:-python3}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [generate-swarm-db-config] $*"; }

cfg() {
    "$PYTHON_BIN" -c "
import yaml
c = yaml.safe_load(open('$CONFIG')) or {}
v = c
for k in '$1'.split('.'):
    v = v.get(k) if isinstance(v, dict) else None
print('' if v is None else v)"
}

NODE_NAME=$(cfg "swarm_db.node_name")
ADVERTISE_ADDR=$(cfg "swarm_db.advertise_addr")

[ -z "$NODE_NAME" ] && NODE_NAME=$(hostname)

SWARM_KEY=""
if [ -f "$SWARM_KEY_FILE" ]; then
    SWARM_KEY=$(tr -d '[:space:]' < "$SWARM_KEY_FILE")
    if [ -z "$SWARM_KEY" ]; then
        log "WARNING: $SWARM_KEY_FILE is empty, memberlist encryption is disabled"
    else
        log "loaded memberlist encryption key from $SWARM_KEY_FILE"
    fi
else
    log "WARNING: $SWARM_KEY_FILE not found, memberlist encryption is disabled"
fi

if [ -z "$ADVERTISE_ADDR" ]; then
    log "auto-detecting external IP..."
    ADVERTISE_ADDR=$(curl -sf --max-time 5 https://myip.wtf/json \
        | "$PYTHON_BIN" -c "import sys,json; print(json.load(sys.stdin).get('YourFuckingIPAddress',''))" 2>/dev/null || true)
    [ -z "$ADVERTISE_ADDR" ] && \
        ADVERTISE_ADDR=$(curl -sf --max-time 5 https://api.ipify.org 2>/dev/null || true)
    if [ -z "$ADVERTISE_ADDR" ]; then
        log "WARNING: could not detect external IP, using 127.0.0.1"
        ADVERTISE_ADDR="127.0.0.1"
    fi
    log "detected advertise_addr: $ADVERTISE_ADDR"
fi

# A failure here is deliberately fatal: a config the gate cannot read would
# otherwise start swarm-db with an empty bootstrap list, which is how a node
# silently becomes its own cluster.
JOIN_ADDRESSES=$("$PYTHON_BIN" "$HELPER" swarm-db-join-addresses \
    --config "$CONFIG" --vm-mode-file "$VM_MODE_FILE")
log "gossip bootstrap peers: $JOIN_ADDRESSES"

log "generating $OUTPUT (node=$NODE_NAME, advertise=$ADVERTISE_ADDR)..."
mkdir -p "$(dirname "$OUTPUT")" "$DATA_DIR"

NODE_NAME_VAL="$NODE_NAME" ADVERTISE_ADDR_VAL="$ADVERTISE_ADDR" SWARM_KEY_VAL="$SWARM_KEY" \
JOIN_ADDRESSES_VAL="$JOIN_ADDRESSES" OUTPUT_VAL="$OUTPUT" DATA_DIR_VAL="$DATA_DIR" \
SCHEMA_FILE_VAL="$SCHEMA_FILE" \
"$PYTHON_BIN" - << 'PYEOF'
import json, yaml, os

join_addresses = json.loads(os.environ['JOIN_ADDRESSES_VAL'])

config = {
    'node': {
        'name': os.environ['NODE_NAME_VAL'],
        'host': '0.0.0.0',
        'port': 8001,
        'data_dir': os.environ['DATA_DIR_VAL'],
        'schema_file': os.environ['SCHEMA_FILE_VAL'],
    },
    'memberlist': {
        'bind_addr': '0.0.0.0',
        'bind_port': 7946,
        'advertise_addr': os.environ['ADVERTISE_ADDR_VAL'],
        'advertise_port': 7946,
        'join_addresses': join_addresses,
        'gossip_interval': '200ms',
        'probe_interval': '1s',
        'probe_timeout': '500ms',
        'suspicion_max_time_multiplier': 6,
    },
    'sql': {
        'enabled': True,
        'host': '0.0.0.0',
        'port': 3306,
        'system_database': 'swarmdb',
    },
    'jq': {
        'enabled': True,
        'host': '0.0.0.0',
        'port': 8080,
    },
}

swarm_key = os.environ.get('SWARM_KEY_VAL', '')
if swarm_key:
    config['memberlist']['encryption'] = {
        'mode': 'static',
        'static_value': swarm_key,
    }

with open(os.environ['OUTPUT_VAL'], 'w') as f:
    yaml.dump(config, f, default_flow_style=False)
PYEOF

log "swarm-db config generated"
