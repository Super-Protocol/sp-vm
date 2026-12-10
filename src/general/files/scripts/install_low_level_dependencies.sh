#!/usr/bin/env bash
set -euo pipefail

: "${UBUNTU_SNAPSHOT_ID:?UBUNTU_SNAPSHOT_ID must be set}"

if (( $# == 0 )); then
    mapfile -t packages < "$(dirname "$0")/low-level-packages.txt"
    set -- "${packages[@]}"
fi

apt_options=(-o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20)
bootstrap_config=/etc/apt/apt.conf.d/00snapshot-ca-bootstrap
mirror="/opt/spvm-apt-mirror/$UBUNTU_SNAPSHOT_ID"

rm -f /etc/apt/sources.list.d/ubuntu.sources
printf 'APT::Snapshot "%s";\nAPT::Get::Always-Include-Phased-Updates "true";\nAcquire::Languages "none";\n' \
    "$UBUNTU_SNAPSHOT_ID" > /etc/apt/apt.conf.d/50snapshot

install_dependencies() {
    apt-get "${apt_options[@]}" -o APT::Update::Error-Mode=any update \
        && apt-get "${apt_options[@]}" -y --no-install-recommends install ca-certificates \
        && rm -f "$bootstrap_config" \
        && rm -rf /var/lib/apt/lists/* \
        && apt-get "${apt_options[@]}" -o APT::Update::Error-Mode=any update \
        && apt-get "${apt_options[@]}" -y --no-install-recommends install "$@"
}

install_from_canonical() {
    printf '%s\n' \
        'deb http://archive.ubuntu.com/ubuntu/ noble main universe' \
        'deb http://archive.ubuntu.com/ubuntu/ noble-updates main universe' \
        'deb http://security.ubuntu.com/ubuntu/ noble-security main universe' \
        > /etc/apt/sources.list \
        && printf 'Acquire::https::Verify-Peer "false";\n' > "$bootstrap_config" \
        && SNAPSHOT_PROBE_INSECURE_TLS=1 "$(dirname "$0")/snapshot_preflight.sh" \
        && install_dependencies "$@"
}

if ! install_from_canonical "$@"; then
    if [[ ! -s "$mirror/dists/noble/InRelease" ]]; then
        echo "SPVM_SNAPSHOT_MIRROR_REQUIRED: Ubuntu snapshot $UBUNTU_SNAPSHOT_ID failed and its fallback mirror is unavailable." >&2
        exit 1
    fi

    echo "Ubuntu snapshot $UBUNTU_SNAPSHOT_ID failed. Retrying from the pinned fallback mirror." >&2
    rm -f "$bootstrap_config"
    rm -rf /var/lib/apt/lists/*
    apt-get clean
    for suite in noble noble-updates noble-security; do
        printf 'deb [snapshot=no by-hash=no] file:%s %s main universe\n' "$mirror" "$suite"
    done > /etc/apt/sources.list
    apt_options+=(-o Acquire::CompressionTypes::Order::=gz)
    install_dependencies "$@"
fi

apt-get clean
rm -rf /var/lib/apt/lists/*
