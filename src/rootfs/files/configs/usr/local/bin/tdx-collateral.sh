#!/bin/bash
# Retain the guest QCNL setup pending a hardware test without QPL.
# WASM clients select their endpoints independently.

set -euo pipefail

helper="${SP_TDX_COLLATERAL_HELPER:-/usr/local/bin/pki-authority/pki_configure_helper.py}"
config="${SP_TDX_COLLATERAL_CONFIG:-/sp/swarm/config.yaml}"
qcnl="${SP_TDX_COLLATERAL_QCNL:-/etc/sgx_default_qcnl.conf}"
# Not under /usr/local/share/ca-certificates. The guest system trust store
# must not gain the site CA; QPL receives this file by the paths below.
ca="${SP_TDX_COLLATERAL_CA:-/etc/swarm/pccs-site-ca.pem}"
qpl_env="${SP_TDX_COLLATERAL_QPL_ENV:-/etc/swarm/pccs-qpl.env}"
legacy_ca="${SP_TDX_COLLATERAL_LEGACY_CA:-/usr/local/share/ca-certificates/pccs-site.crt}"
source_kind="$(python3 "$helper" apply-tdx-collateral \
    --config "$config" --qcnl "$qcnl" --ca "$ca")"
[[ "$source_kind" == local || "$source_kind" == site ]] || exit 1

qpl_bundle="${SP_TDX_COLLATERAL_QPL_BUNDLE:-/etc/swarm/pccs-qpl-bundle.pem}"
system_bundle="${SP_TDX_COLLATERAL_SYSTEM_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"

if [[ "$source_kind" == local ]]; then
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
            echo "Site PCCS configuration left pccs.service running" >&2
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
