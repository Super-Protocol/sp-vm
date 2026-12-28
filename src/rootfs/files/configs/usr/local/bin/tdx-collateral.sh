#!/bin/bash
# Retain the guest QCNL setup pending a hardware test without QPL.
# Publish only the public TLS certificate to guest WASM clients.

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

local_ca="${SP_TDX_COLLATERAL_LOCAL_CA:-/etc/swarm/pccs-local-ca.pem}"
if [[ "$source_kind" == local ]]; then
    rm -f "$qpl_env" "$qpl_bundle"
    systemctl start pccs.service
    systemctl is-active --quiet pccs.service
    # Export just the leaf, never the private key or additional trust anchors.
    mkdir -p "$(dirname "$local_ca")"
    staged="$(mktemp "$local_ca.XXXXXXXX")"
    trap 'rm -f "$staged"' EXIT
    openssl x509 -in "${PCCS_DIR:-/opt/intel/sgx-dcap-pccs}/ssl_key/file.crt" -out "$staged"
    # The base path may return HTTP 404. Only require a verified HTTPS response.
    pin="$(openssl x509 -in "$staged" -pubkey -noout | openssl pkey -pubin -outform DER |
        openssl dgst -sha256 -binary | openssl base64 -A)"
    curl -q --silent --show-error --noproxy '*' --cacert "$staged" --pinnedpubkey "sha256//$pin" \
        --retry 20 --retry-delay 1 --retry-connrefused --retry-max-time 45 \
        --connect-timeout 2 --max-time 5 --output /dev/null https://127.0.0.1:8081/
    chmod 0644 "$staged"
    mv -f "$staged" "$local_ca"
else
    rm -f "$local_ca"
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
