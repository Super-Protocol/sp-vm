#!/bin/bash
# Start the authority container. In offline mode QPL's libcurl sees a bundle
# of the public CAs plus the site PCCS CA. The mount replaces that file only
# inside the container. Node keeps its own CA store.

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

bundle="/etc/swarm/pccs-qpl-bundle.pem"
if [[ -s "$bundle" ]]; then
    args+=(-v "${bundle}:/etc/ssl/certs/ca-certificates.crt:ro")
fi

args+=("$PKI_CONTAINER_IMAGE")
exec "${args[@]}"
