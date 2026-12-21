#!/bin/bash
set -euo pipefail

CONFIG="${CONFIG:-/sp/swarm/config.yaml}"
VM_MODE_FILE="${VM_MODE_FILE:-/etc/swarm/swarm-vm-mode}"

# True on the node that creates the swarm's cluster-wide secrets - and, since
# SUP-1186, on the node that restores them. A restore boot still has to run
# every write below: the writes are create-only, so a restored row is kept and
# anything the payload did not carry is seeded exactly as on a fresh swarm. It
# also has to reach the `rm -rf "$SWARM_INIT_CERTS_DIR"` at the end, because on a
# restore that directory holds the swarm's RESTORED private keys and must not
# survive the boot.
is_swarm_init_mode() {
  [ -f "$VM_MODE_FILE" ] || return 1
  case "$(head -n1 "$VM_MODE_FILE" | tr -d '[:space:]')" in
    init | restore) return 0 ;;
    *) return 1 ;;
  esac
}

cfg() {
  python3 -c "
import yaml
c = yaml.safe_load(open('$CONFIG')) or {}
v = c
for k in '$1'.split('.'):
    v = v.get(k) if isinstance(v, dict) else None
print('' if v is None else v)"
}

DB_HOST=${DB_HOST:-127.0.0.1}
DB_PORT=${DB_PORT:-3306}
DB_USER=${DB_USER:-root}
DB_NAME=${DB_NAME:-swarmdb}

POWERDNS_API_URL=$(cfg "powerdns_api_url")
POWERDNS_API_KEY=$(cfg "powerdns_api_key")
BASE_DOMAIN=$(cfg "base_domain")
SWARM_DOMAIN=$(cfg "swarm_domain")
PKI_DOMAIN=$(cfg "pki_domain")
GATEWAY_HOSTNAME=$(cfg "gateway_hostname")
GLOBAL_ID=$(cfg "global_id")

AUTH_SERVICE_YAML=""
AUTH_SERVICE_YAML_PATH="/sp/swarm/auth-service.yaml"
[ -f "$AUTH_SERVICE_YAML_PATH" ] && AUTH_SERVICE_YAML=$(cat "$AUTH_SERVICE_YAML_PATH")

# OIDC provider fragment and the resource-server credentials that open /api/v1.
# Names match the SwarmSecrets read by auth-service and swarm-cloud-api.
AUTH_SERVICE_OIDC_YAML=""
AUTH_SERVICE_OIDC_YAML_PATH="/sp/swarm/auth-service-oidc.yaml"
[ -f "$AUTH_SERVICE_OIDC_YAML_PATH" ] && AUTH_SERVICE_OIDC_YAML=$(cat "$AUTH_SERVICE_OIDC_YAML_PATH")

API_INTROSPECTION_CLIENT_ID=""
API_INTROSPECTION_CLIENT_ID_PATH="/sp/swarm/api-introspection-client-id"
[ -f "$API_INTROSPECTION_CLIENT_ID_PATH" ] && API_INTROSPECTION_CLIENT_ID=$(cat "$API_INTROSPECTION_CLIENT_ID_PATH")

API_INTROSPECTION_CLIENT_SECRET=""
API_INTROSPECTION_CLIENT_SECRET_PATH="/sp/swarm/api-introspection-client-secret"
[ -f "$API_INTROSPECTION_CLIENT_SECRET_PATH" ] && API_INTROSPECTION_CLIENT_SECRET=$(cat "$API_INTROSPECTION_CLIENT_SECRET_PATH")

SWARM_INIT_CERTS_DIR=${SWARM_INIT_CERTS_DIR:-/etc/super/certs/swarm-init}
SWARM_KEY_FILE=${SWARM_KEY_FILE:-/etc/swarm/swarm.key}
EVIDENCE_SIGN_KEY=""

SWARM_INIT_CERT_SECRET_KEYS=(
  "root_basic_cert"
  "root_basic_key"
  "root_lite_cert"
  "root_lite_key"
  "subroot_device_basic_cert"
  "subroot_device_basic_key"
  "subroot_device_lite_cert"
  "subroot_device_lite_key"
  "subroot_evidence_basic_cert"
  "subroot_evidence_basic_key"
  "subroot_evidence_lite_cert"
  "subroot_evidence_lite_key"
)

secret_exists() {
  local key="$1"

  DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
    python3 "$(dirname "$0")/swarm-cli.py" get SwarmSecrets "$key" >/dev/null 2>&1
}

ensure_secret() {
  local key="$1"
  local value="$2"
  [ -n "$value" ] || return 0

  if secret_exists "$key"; then
    echo "SwarmSecret '$key' already exists, skipping creation."
    return 0
  fi

  DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
    python3 "$(dirname "$0")/swarm-cli.py" create SwarmSecrets "$key" --value "$value" >/dev/null
}

# Like ensure_secret, but the value is minted only when the swarm does not
# already hold one. This script runs on every boot of the swarm-init node, so
# generating first and leaving it to the write to decide costs the swarm its
# key the moment a guard fails open — which is how the RKE2 join token ended
# up rotating under a running cluster (SUP-700).
ensure_generated_secret() {
  local key="$1"
  shift

  if secret_exists "$key"; then
    echo "SwarmSecret '$key' already exists, skipping generation."
    return 0
  fi

  ensure_secret "$key" "$("$@")"
}

ensure_global_id_pointer() {
  local value="$1"
  [ -n "$value" ] || return 0

  if DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
    python3 "$(dirname "$0")/swarm-cli.py" get SwarmIdPointer "global_id" >/dev/null 2>&1; then
    echo "SwarmIdPointer 'global_id' already exists, skipping creation."
    return 0
  fi

  DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" DB_USER="$DB_USER" DB_NAME="$DB_NAME" \
    python3 "$(dirname "$0")/swarm-cli.py" create SwarmIdPointer "global_id" --value "$value" >/dev/null
}

ensure_rke2_join_token_secret() {
  if ! is_swarm_init_mode; then
    echo "INFO: skip rke2 join token initialization, vm_mode is not swarm-init" >&2
    return 0
  fi

  # The token that lets a node join the swarm's RKE2 cluster. It used to be a
  # default baked into swarm-cloud services/rke2/main.py; it is now generated
  # here, once, and every node reads the replicated row (SUP-652). Hex, not
  # base64: the plugin writes the value into RKE2's YAML config unquoted, and
  # `openssl rand -base64` wraps its output across lines.
  #
  # Once is literal: a cluster's etcd bootstrap data is sealed with the token it
  # was created with, so replacing the row leaves the running nodes healthy and
  # every node that joins afterwards rejected (SUP-700).
  ensure_generated_secret "rke2_join_token" openssl rand -hex 32
}

ensure_swarm_init_cert_secrets() {
  local secret_key
  local prefixed_secret_key
  local cert_file
  local cert_path
  local secret_value
  local swarm_key

  if ! is_swarm_init_mode; then
    echo "INFO: skip pki cert secrets initialization, vm_mode is not swarm-init" >&2
    return 0
  fi

  ensure_generated_secret "pki_auth_token" openssl rand -base64 64

  # The swarm key is generated in this node's /etc/swarm/swarm.key, which the
  # next boot wipes along with the rest of the state disk. Store it with the
  # rest of the PKI material so the PKI Authority serves the swarm's own key
  # from shared state wherever it runs, instead of whatever its local file
  # happens to hold (SUP-655).
  if [ -s "$SWARM_KEY_FILE" ]; then
    swarm_key="$(tr -d '[:space:]' < "$SWARM_KEY_FILE")"
    ensure_secret "pki_swarm_key" "$swarm_key"
  else
    echo "ERROR: required swarm key file is missing or empty: $SWARM_KEY_FILE" >&2
    return 1
  fi

  for secret_key in "${SWARM_INIT_CERT_SECRET_KEYS[@]}"; do
    cert_file="${secret_key}.pem"
    cert_path="${SWARM_INIT_CERTS_DIR}/${cert_file}"

    if [ ! -f "$cert_path" ]; then
      echo "ERROR: required cert file is missing: $cert_path" >&2
      return 1
    fi

    prefixed_secret_key="pki_${secret_key}"
    secret_value="$(cat "$cert_path")"
    ensure_secret "$prefixed_secret_key" "$secret_value"

    [ "$secret_key" = "subroot_evidence_basic_key" ] && EVIDENCE_SIGN_KEY="$secret_value"
  done

  if [ -z "$SWARM_INIT_CERTS_DIR" ] || [ "$SWARM_INIT_CERTS_DIR" = "/" ]; then
    echo "ERROR: unsafe SWARM_INIT_CERTS_DIR value: '$SWARM_INIT_CERTS_DIR'" >&2
    return 1
  fi

  if [ ! -d "$SWARM_INIT_CERTS_DIR" ]; then
    echo "ERROR: SWARM_INIT_CERTS_DIR is not a directory: $SWARM_INIT_CERTS_DIR" >&2
    return 1
  fi

  rm -rf "$SWARM_INIT_CERTS_DIR"
}

ensure_secret "powerdns_api_url" "$POWERDNS_API_URL"
ensure_secret "powerdns_api_key" "$POWERDNS_API_KEY"
ensure_secret "base_domain" "$BASE_DOMAIN"
ensure_secret "swarm_domain" "$SWARM_DOMAIN"
ensure_secret "pki_domain" "$PKI_DOMAIN"
ensure_secret "gateway_hostname" "$GATEWAY_HOSTNAME"
ensure_global_id_pointer "$GLOBAL_ID"
ensure_secret "auth_service_yaml" "$AUTH_SERVICE_YAML"
ensure_secret "auth_service_oidc_yaml" "$AUTH_SERVICE_OIDC_YAML"
ensure_secret "api_introspection_client_id" "$API_INTROSPECTION_CLIENT_ID"
ensure_secret "api_introspection_client_secret" "$API_INTROSPECTION_CLIENT_SECRET"
ensure_rke2_join_token_secret
ensure_swarm_init_cert_secrets
ensure_secret "evidence_sign_key" "$EVIDENCE_SIGN_KEY"
