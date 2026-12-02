#!/bin/bash

# Install build tools from the pinned Ubuntu snapshot.
#
# APT_MIRROR, optional: base URL of a mirror that serves that snapshot at
# <mirror>/<UBUNTU_SNAPSHOT_ID>/. Empty keeps archive.ubuntu.com, which apt
# then redirects to snapshot.ubuntu.com via APT::Snapshot.
# APT_ROOT, optional: filesystem prefix for apt config. Empty uses /.

set -euo pipefail

: "${UBUNTU_SNAPSHOT_ID:?UBUNTU_SNAPSHOT_ID is required}"

if [[ ! "$UBUNTU_SNAPSHOT_ID" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]; then
    echo "UBUNTU_SNAPSHOT_ID must use the YYYYMMDDTHHMMSSZ format" >&2
    exit 1
fi

apt_root="${APT_ROOT:-}"
apt_etc="${apt_root}/etc/apt"
sources="${apt_etc}/sources.list"
conf_dir="${apt_etc}/apt.conf.d"
sources_d="${apt_etc}/sources.list.d"
lists="${apt_root}/var/lib/apt/lists"
mirror_pattern='^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._:/-]+)?$'

mkdir -p "$conf_dir" "$sources_d" "$lists"
rm -f "${sources_d}/ubuntu.sources"

clear_lists() {
    find "$lists" -mindepth 1 -delete
}

apt_update_pinned() {
    local attempt=1
    until apt-get update -o APT::Update::Error-Mode=any; do
        if [[ "$attempt" -ge 6 ]]; then
            echo "apt-get update failed after ${attempt} attempts" >&2
            exit 1
        fi
        echo "apt-get update failed (attempt ${attempt}), retrying in 15s"
        attempt=$((attempt + 1))
        sleep 15
    done
}

if [[ -n "${APT_MIRROR:-}" ]]; then
    mirror="${APT_MIRROR%/}"
    if [[ ! "$mirror" =~ $mirror_pattern ]]; then
        echo "APT_MIRROR must be an http(s) base URL" >&2
        exit 1
    fi
    snapshot_root="${mirror}/${UBUNTU_SNAPSHOT_ID}"
    # APT::Snapshot only rewrites archive.ubuntu.com and security.ubuntu.com
    # back to snapshot.ubuntu.com, so a mirror is pinned by its snapshot path.
    if [[ "$mirror" == https://* ]]; then
        printf 'Acquire::https::Verify-Peer "false";\n' > "${conf_dir}/00mirror-ca-bootstrap"
    fi
    printf '%s\n' \
        "deb ${snapshot_root} noble main universe" \
        "deb ${snapshot_root} noble-updates main universe" \
        "deb ${snapshot_root} noble-security main universe" \
        > "$sources"
    printf '%s\n' \
        'APT::Get::Always-Include-Phased-Updates "true";' \
        'Acquire::Languages "none";' \
        'Acquire::Retries "12";' \
        > "${conf_dir}/50snapshot"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates
    rm -f "${conf_dir}/00mirror-ca-bootstrap"
else
    printf 'deb http://archive.ubuntu.com/ubuntu/ noble main\n' > "$sources"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates
    printf '%s\n' \
        'deb http://archive.ubuntu.com/ubuntu/ noble main universe' \
        'deb http://archive.ubuntu.com/ubuntu/ noble-updates main universe' \
        'deb http://security.ubuntu.com/ubuntu/ noble-security main universe' \
        > "$sources"
    printf 'APT::Snapshot "%s";\nAPT::Get::Always-Include-Phased-Updates "true";\nAcquire::Languages "none";\nAcquire::Retries "12";\n' \
        "$UBUNTU_SNAPSHOT_ID" > "${conf_dir}/50snapshot"
fi

clear_lists
apt_update_pinned
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
apt-get clean
clear_lists
