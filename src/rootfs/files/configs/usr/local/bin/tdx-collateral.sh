#!/bin/bash
# Select the TDX collateral source before quote generation or verification.
# online starts the in-guest PCCS. offline stops it and builds a CA bundle
# for QPL only. libcurl inside QPL reads /etc/ssl/certs/ca-certificates.crt
# and ignores CURL_CA_BUNDLE. pki-cert-init bind-mounts the bundle over that
# file in its own mount namespace, so the rest of the guest keeps the
# public trust store.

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

qpl_bundle="${SP_TDX_COLLATERAL_QPL_BUNDLE:-/etc/swarm/pccs-qpl-bundle.pem}"
system_bundle="${SP_TDX_COLLATERAL_SYSTEM_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"

mode="$(tr -d '[:space:]' < "$mode_file")"
if [[ "$mode" == "online" ]]; then
    rm -f "$qpl_env" "$qpl_bundle"
    systemctl start pccs.service
    systemctl is-active --quiet pccs.service
else
    if [[ -s "$ca" ]]; then
        cat "$system_bundle" "$ca" > "$qpl_bundle"
    else
        rm -f "$qpl_bundle"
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
