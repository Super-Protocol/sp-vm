#!/bin/bash
# Select the TDX collateral source before quote generation or verification.
# online starts the in-guest PCCS. offline stops it and gives QPL the site
# CA without installing that CA into the guest system trust store.
# The QPL shipped in this image is linked against its own OpenSSL and reads
# the CA from the cert.pem path compiled into that library. CURL_CA_BUNDLE
# alone does not reach it. SSL_CERT_FILE covers a QPL that uses the default
# OpenSSL lookup.

set -euo pipefail

helper="${SP_TDX_COLLATERAL_HELPER:-/usr/local/bin/pki-authority/pki_configure_helper.py}"
config="${SP_TDX_COLLATERAL_CONFIG:-/sp/swarm/config.yaml}"
qcnl="${SP_TDX_COLLATERAL_QCNL:-/etc/sgx_default_qcnl.conf}"
# Not under /usr/local/share/ca-certificates. The guest system trust store
# must not gain the site CA; QPL receives this file by the paths below.
ca="${SP_TDX_COLLATERAL_CA:-/etc/swarm/pccs-site-ca.pem}"
qpl_env="${SP_TDX_COLLATERAL_QPL_ENV:-/etc/swarm/pccs-qpl.env}"
legacy_ca="${SP_TDX_COLLATERAL_LEGACY_CA:-/usr/local/share/ca-certificates/pccs-site.crt}"
mode_file="${SP_TDX_COLLATERAL_MODE:-/etc/swarm/tdx-collateral-mode}"

python3 "$helper" apply-tdx-collateral \
    --config "$config" \
    --qcnl "$qcnl" \
    --ca "$ca" \
    --mode-out "$mode_file"

qpl_lib="${SP_TDX_COLLATERAL_QPL:-/lib/x86_64-linux-gnu/libsgx_default_qcnl_wrapper.so.1}"
qpl_ca_link="${SP_TDX_COLLATERAL_QPL_CA_LINK:-/etc/swarm/pccs-qpl-ca-path}"

qpl_compiled_ca() {
    [[ -r "$qpl_lib" ]] || return 0
    strings "$qpl_lib" 2>/dev/null | grep -E '/ssl/cert\.pem$' | head -n 1 || true
}

mode="$(tr -d '[:space:]' < "$mode_file")"
compiled="$(qpl_compiled_ca)"
if [[ "$mode" == "online" ]]; then
    rm -f "$qpl_env"
    if [[ -n "$compiled" ]]; then
        rm -f "$compiled"
    fi
    rm -f "$qpl_ca_link"
    systemctl start pccs.service
    systemctl is-active --quiet pccs.service
else
    printf 'CURL_CA_BUNDLE=%s\nSSL_CERT_FILE=%s\n' "$ca" "$ca" > "$qpl_env"
    if [[ -n "$compiled" ]]; then
        mkdir -p "$(dirname "$compiled")"
        cp "$ca" "$compiled"
        printf '%s\n' "$compiled" > "$qpl_ca_link"
    fi
    if systemctl cat pccs.service >/dev/null 2>&1; then
        systemctl disable --now pccs.service
        if systemctl is-active --quiet pccs.service; then
            echo "offline attestation left pccs.service running" >&2
            exit 1
        fi
    fi
fi

# A build that installed the site CA into the system store leaves it trusted
# until the source file is removed and the store is rebuilt.
if [[ -f "$legacy_ca" ]]; then
    rm -f "$legacy_ca"
    if command -v update-ca-certificates >/dev/null 2>&1; then
        update-ca-certificates
    fi
fi
