#!/usr/bin/env bash

# Configure only the Ubuntu sources. Vendor repositories in sources.list.d
# remain in place, and the caller restores the guest sources before export.
write_snapshot_sources() {
    local root="$1" mirror="$2" suite="${3:-noble}" scope="${4:-all}"
    local sources="$root/etc/apt/sources.list" pocket
    local compression="$root/etc/apt/apt.conf.d/00spvm-snapshot-compression"

    if [[ -n "$mirror" ]]; then
        if [[ ! "$mirror" =~ ^http://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]+)?$ ]]; then
            echo "Invalid build-time Ubuntu snapshot mirror: $mirror" >&2
            return 1
        fi
        mirror="${mirror%/}/$UBUNTU_SNAPSHOT_ID"
        printf 'Acquire::CompressionTypes::Order:: "gz";\n' > "$compression"
        if [[ "$scope" == bootstrap ]]; then
            printf 'deb [snapshot=no by-hash=no] %s %s main\n' "$mirror" "$suite" > "$sources"
        else
            for pocket in "$suite" "$suite-updates" "$suite-security"; do
                printf 'deb [snapshot=no by-hash=no] %s %s main universe\n' "$mirror" "$pocket"
            done > "$sources"
        fi
    else
        rm -f "$compression"
        if [[ "$scope" == bootstrap ]]; then
            printf 'deb http://archive.ubuntu.com/ubuntu/ %s main\n' "$suite" > "$sources"
        else
            printf '%s\n' \
                "deb http://archive.ubuntu.com/ubuntu/ $suite main universe" \
                "deb http://archive.ubuntu.com/ubuntu/ $suite-updates main universe" \
                "deb http://security.ubuntu.com/ubuntu/ $suite-security main universe" > "$sources"
        fi
    fi
}

install_snapshot_build_tools() {
    local mirror="${APT_SNAPSHOT_MIRROR:-}" attempt timeout=20
    [[ -z "$mirror" ]] || timeout=180
    local -a options=(-o Acquire::Retries=3 -o "Acquire::http::Timeout=$timeout" -o Acquire::https::Timeout=20)
    export DEBIAN_FRONTEND=noninteractive
    rm -f /etc/apt/sources.list.d/ubuntu.sources
    write_snapshot_sources "" "$mirror" noble bootstrap
    apt-get "${options[@]}" -o APT::Update::Error-Mode=any update
    apt-get "${options[@]}" -y --no-install-recommends install ca-certificates
    write_snapshot_sources "" "$mirror"
    printf 'APT::Snapshot "%s";\nAPT::Get::Always-Include-Phased-Updates "true";\nAcquire::Languages "none";\nAcquire::Retries "12";\n' \
        "$UBUNTU_SNAPSHOT_ID" > /etc/apt/apt.conf.d/50snapshot
    rm -rf /var/lib/apt/lists/*

    if [[ -z "$mirror" ]]; then
        /buildroot/files/scripts/snapshot_preflight.sh
    fi
    for attempt in 1 2 3; do
        if apt-get "${options[@]}" -o APT::Update::Error-Mode=any update; then
            break
        fi
        if [[ "$attempt" == 3 ]]; then
            return 1
        fi
        echo "apt-get update failed (attempt $attempt), retrying in 15s"
        sleep 15
    done
    apt-get "${options[@]}" -y --no-install-recommends install "$@"
    apt-get clean
    rm -rf /var/lib/apt/lists/*
}
