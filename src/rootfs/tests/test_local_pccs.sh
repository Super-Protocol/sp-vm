#!/usr/bin/env bash
# Exercise boot identity migration and switching without touching host services.
set -euo pipefail
configs="$(cd "$(dirname "$0")/../files/configs" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PCCS_DIR="$tmp/pccs" PCCS_USER PCCS_GROUP
PCCS_USER="$(id -un)"
PCCS_GROUP="$(id -gn)"
keys="$PCCS_DIR/ssl_key"
mkdir -p "$keys"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -days 2 \
    -keyout "$keys/private.pem" -out "$keys/file.crt" 2>/dev/null
generate() { bash "$configs/pccs/pccs-generate-keys.sh"; }
generate
openssl verify -trusted "$keys/file.crt" -verify_ip 127.0.0.1 "$keys/file.crt"
openssl verify -trusted "$keys/file.crt" -verify_hostname localhost "$keys/file.crt"
cp "$keys/file.crt" "$tmp/first"
generate
cmp "$keys/file.crt" "$tmp/first"
openssl genrsa -out "$keys/private.pem" 2048
generate
if cmp -s "$keys/file.crt" "$tmp/first"; then exit 1; fi
[[ "$(stat -c %a "$keys/private.pem")" == 600 ]]

export SP_TDX_COLLATERAL_CONFIG="$tmp/config.yaml" SP_TDX_COLLATERAL_QCNL="$tmp/qcnl"
export SP_TDX_COLLATERAL_HELPER="$configs/pki-service/scripts/pki_configure_helper.py"
export SP_TDX_COLLATERAL_CA="$tmp/site" SP_TDX_COLLATERAL_LOCAL_CA="$tmp/local"
export SP_TDX_COLLATERAL_QPL_ENV="$tmp/env" SP_TDX_COLLATERAL_QPL_BUNDLE="$tmp/bundle"
export SP_TDX_COLLATERAL_LEGACY_CA="$tmp/legacy"
export STATE="$tmp/state"
systemctl() {
    case "$1" in
        start) touch "$STATE" ;;
        is-active) test -f "$STATE" ;;
        cat) return 0 ;;
        disable) rm -f "$STATE" ;;
        *) return 1 ;;
    esac
}
curl() {
    [[ "$*" == *"--cacert "* && "$*" == *"--pinnedpubkey sha256//"* &&
       "$*" == *"https://127.0.0.1:8081/"* && -z "${NOT_READY:-}" ]]
}
export -f systemctl curl
apply() { bash "$configs/usr/local/bin/tdx-collateral.sh"; }
echo '{}' > "$SP_TDX_COLLATERAL_CONFIG"
if NOT_READY=1 apply; then exit 1; fi
[[ ! -e "$tmp/local" ]]
apply
cmp "$keys/file.crt" "$tmp/local"
[[ -f "$STATE" ]]
grep -q 'localhost:8081' "$tmp/qcnl"
echo 'attestation: {tdx: {pccsUrl: "https://site.example"}}' > "$SP_TDX_COLLATERAL_CONFIG"
apply
[[ ! -e "$STATE" && ! -e "$tmp/local" ]]
grep -q 'site.example' "$tmp/qcnl"
echo 'attestation: {snp: {kdsUrl: "https://amd.example"}}' > "$SP_TDX_COLLATERAL_CONFIG"
apply
cmp "$keys/file.crt" "$tmp/local"
[[ -f "$STATE" && ! -e "$tmp/site" ]]
