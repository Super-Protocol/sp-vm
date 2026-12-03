#!/bin/bash
# Start the authority container. In offline mode the site PCCS CA is mounted
# for QPL only. It is not added to the container's system trust store, and
# Node keeps using its own CA store. QPL 1.13 reads the OpenSSL default
# cert.pem compiled into the library; later builds honor SSL_CERT_FILE.

set -euo pipefail

if [[ -z "${PKI_CONTAINER_IMAGE:-}" ]]; then
    echo "PKI_CONTAINER_IMAGE is not set" >&2
    exit 1
fi

args=(
    /usr/bin/podman run
    --name pki-authority
    --rm
    --health-cmd='curl -fsS http://127.0.0.1:8000/healthcheck || exit 1'
    --health-interval=30s
    --health-timeout=10s
    --health-retries=3
    --health-start-period=60s
    --health-on-failure=stop
    --stop-timeout=30
    --network=host
    -v /etc/pki-authority/app-config.yaml:/app/conf/swarm.yaml:ro
    -v /etc/pki-authority/swarm-storage:/app/swarm-storage
    -v /etc/sgx_default_qcnl.conf:/etc/sgx_default_qcnl.conf:ro
    -v /etc/super/certs/vm:/app/vm-certs:ro
    --env-file /etc/pki-authority/env
)

ca="/etc/swarm/pccs-site-ca.pem"
if [[ -s "$ca" ]]; then
    args+=(
        -v "${ca}:${ca}:ro"
        -e "CURL_CA_BUNDLE=${ca}"
        -e "SSL_CERT_FILE=${ca}"
    )
    compiled=""
    if [[ -r /lib/x86_64-linux-gnu/libsgx_default_qcnl_wrapper.so.1 ]]; then
        compiled="$(strings /lib/x86_64-linux-gnu/libsgx_default_qcnl_wrapper.so.1 2>/dev/null | grep -E '/ssl/cert\.pem$' | head -n 1 || true)"
    fi
    if [[ -n "$compiled" && -s "$compiled" ]]; then
        args+=(-v "${compiled}:${compiled}:ro")
    fi
fi

args+=("$PKI_CONTAINER_IMAGE")
exec "${args[@]}"
