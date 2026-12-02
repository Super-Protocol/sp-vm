#!/usr/bin/env bash

# Apt mirror is a build input. The guest still ships the official snapshot pin.

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
base_system="$repository_root/src/rootfs/files/scripts/create_base_system.sh"
bootstrap="$repository_root/src/general/files/scripts/apt_snapshot_bootstrap.sh"
cleanup="$repository_root/src/rootfs/files/scripts/cleanup_rootfs.sh"
snapshot_id="20260714T000000Z"
snapshot_epoch="1783987200"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[[ -f "$base_system" && -f "$bootstrap" && -f "$cleanup" ]] || fail "scripts not found"

grep -q 'restore_official_apt_sources_if_mirrored' "$cleanup" \
    || fail "cleanup does not restore official apt sources after a mirror build"

test_root="$(mktemp -d -t sp-apt-mirror.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

buildroot="$test_root/buildroot"
mkdir -p "$buildroot/files/scripts" "$buildroot/files/configs/etc" "$test_root/bin"
cp "$repository_root/src/general/files/scripts/log.sh" "$buildroot/files/scripts/log.sh"
cp "$repository_root/src/rootfs/files/configs/etc/resolv.conf" \
    "$buildroot/files/configs/etc/resolv.conf"
printf 'nameserver 1.1.1.1\n' > "$buildroot/files/configs/etc/resolv.conf"

cat > "$test_root/bin/date" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "-u" && "${2:-}" == "--date=2026-07-14 00:00:00 UTC" ]]; then
    echo 1783987200
    exit 0
fi
exec /bin/date "$@"
EOF

cat > "$test_root/bin/debootstrap" <<'EOF'
#!/bin/bash
prev=""
last=""
for arg in "$@"; do
    prev="$last"
    last="$arg"
done
echo "$last" >> "${DEBOOTSTRAP_LOG:?}"
out="$prev"
mkdir -p \
    "$out/etc/apt/apt.conf.d" \
    "$out/etc/apt/sources.list.d" \
    "$out/etc/ssh" \
    "$out/etc/systemd/system" \
    "$out/etc/iscsi" \
    "$out/var/log" \
    "$out/var/lib/dbus" \
    "$out/var/lib/systemd" \
    "$out/var/cache/apt/archives" \
    "$out/var/cache/ldconfig" \
    "$out/var/tmp" \
    "$out/tmp" \
    "$out/usr/sbin"
printf 'key\n' > "$out/etc/ssh/ssh_host_ed25519_key"
printf 'log\n' > "$out/var/log/bootstrap.log"
printf 'deb\n' > "$out/var/cache/apt/archives/pkg.deb"
printf 'x\n' > "$out/tmp/x" "$out/var/tmp/x"
: > "$out/var/cache/ldconfig/aux-cache"
EOF

cat > "$test_root/bin/chroot" <<'EOF'
#!/bin/bash
exit 0
EOF

cat > "$test_root/bin/truncate" <<'EOF'
#!/bin/bash
while [[ $# -gt 0 ]]; do
    case "$1" in
        --size=*|--size) shift ;;
        *) : > "$1" ;;
    esac
    shift
done
EOF

cat > "$test_root/bin/apt-get" <<'EOF'
#!/bin/bash
conf="${APT_ETC:?}/apt.conf.d/00mirror-ca-bootstrap"
if [[ -f "$conf" ]]; then
    echo "verify-off $*" >> "${APT_LOG:?}"
else
    echo "verify-on $*" >> "${APT_LOG:?}"
fi
exit 0
EOF

chmod 0755 "$test_root/bin/"*

run_base() {
    local output="$1"
    shift
    mkdir -p "$output"
    env \
        BUILDROOT="$buildroot" \
        OUTPUTDIR="$output" \
        VERSION_CODENAME="noble" \
        UBUNTU_SNAPSHOT_ID="$snapshot_id" \
        SOURCE_DATE_EPOCH="$snapshot_epoch" \
        DEBOOTSTRAP_LOG="$test_root/debootstrap.log" \
        PATH="$test_root/bin:$PATH" \
        "$@" \
        bash "$base_system"
}

: > "$test_root/debootstrap.log"
run_base "$test_root/default-root" env -u APT_MIRROR
grep -Fxq "https://snapshot.ubuntu.com/ubuntu/${snapshot_id}/" "$test_root/debootstrap.log" \
    || fail "default debootstrap did not use snapshot.ubuntu.com"
grep -E -q 'archive\.ubuntu\.com' "$test_root/debootstrap.log" \
    && fail "default debootstrap fell through to archive.ubuntu.com"
grep -Fxq "deb http://archive.ubuntu.com/ubuntu/ noble main universe" \
    "$test_root/default-root/etc/apt/sources.list" \
    || fail "default sources.list is not the official archive"
grep -Fxq "APT::Snapshot \"${snapshot_id}\";" \
    "$test_root/default-root/etc/apt/apt.conf.d/50snapshot" \
    || fail "default apt config lost the snapshot pin"

: > "$test_root/debootstrap.log"
mirror="http://mirror.example/ubuntu"
run_base "$test_root/mirror-root" APT_MIRROR="${mirror}/"
grep -Fxq "${mirror}/${snapshot_id}/" "$test_root/debootstrap.log" \
    || fail "mirror build did not debootstrap from the mirror snapshot"
grep -E -q 'snapshot\.ubuntu\.com|archive\.ubuntu\.com' "$test_root/debootstrap.log" \
    && fail "mirror build contacted an official Ubuntu archive"
grep -Fxq "deb ${mirror}/${snapshot_id} noble main universe" \
    "$test_root/mirror-root/etc/apt/sources.list" \
    || fail "packages installed during the build did not use the mirror"
grep -E -q 'APT::Snapshot' "$test_root/mirror-root/etc/apt/apt.conf.d/50snapshot" \
    && fail "APT::Snapshot would redirect a custom mirror back to snapshot.ubuntu.com"

(
    cd "$test_root"
    BUILDROOT="$buildroot" \
        OUTPUTDIR="$test_root/mirror-root" \
        VERSION_CODENAME="noble" \
        UBUNTU_SNAPSHOT_ID="$snapshot_id" \
        SOURCE_DATE_EPOCH="$snapshot_epoch" \
        APT_MIRROR="$mirror" \
        PATH="$test_root/bin:$PATH" \
        bash -c 'source "$1"; restore_official_apt_sources_if_mirrored' test.sh "$base_system"
)
grep -Fxq "deb http://archive.ubuntu.com/ubuntu/ noble main universe" \
    "$test_root/mirror-root/etc/apt/sources.list" \
    || fail "restore did not put back the official archive line"
grep -Fxq "deb http://security.ubuntu.com/ubuntu/ noble-security main universe" \
    "$test_root/mirror-root/etc/apt/sources.list" \
    || fail "restore did not put back the security archive line"
grep -Fxq "APT::Snapshot \"${snapshot_id}\";" \
    "$test_root/mirror-root/etc/apt/apt.conf.d/50snapshot" \
    || fail "restore did not put back the snapshot pin"
grep -E -q 'mirror\.example' \
    "$test_root/mirror-root/etc/apt/sources.list" \
    "$test_root/mirror-root/etc/apt/apt.conf.d/50snapshot" \
    && fail "the mirror URL survived into the shipped apt config"

: > "$test_root/debootstrap.log"
set +e
run_base "$test_root/bad-root" APT_MIRROR='http://bad mirror'
status=$?
set -e
[[ "$status" -ne 0 ]] || fail "a mirror URL with a space was accepted"
[[ ! -s "$test_root/debootstrap.log" ]] || fail "invalid mirror still ran debootstrap"

run_bootstrap() {
    local apt_root="$1"
    shift
    mkdir -p "$apt_root"
    : > "$test_root/apt.log"
    env \
        APT_ROOT="$apt_root" \
        APT_ETC="$apt_root/etc/apt" \
        APT_LOG="$test_root/apt.log" \
        UBUNTU_SNAPSHOT_ID="$snapshot_id" \
        PATH="$test_root/bin:$PATH" \
        "$@" \
        bash "$bootstrap" wget
}

run_bootstrap "$test_root/boot-default"
grep -Fxq "deb http://archive.ubuntu.com/ubuntu/ noble main universe" \
    "$test_root/boot-default/etc/apt/sources.list" \
    || fail "builder bootstrap did not keep the official archive"
grep -Fxq "APT::Snapshot \"${snapshot_id}\";" \
    "$test_root/boot-default/etc/apt/apt.conf.d/50snapshot" \
    || fail "builder bootstrap did not pin the snapshot"
grep -E -q 'verify-off' "$test_root/apt.log" \
    && fail "default builder bootstrap disabled TLS verification"

run_bootstrap "$test_root/boot-mirror" APT_MIRROR="https://mirror.example/ubuntu/"
grep -Fxq "deb https://mirror.example/ubuntu/${snapshot_id} noble main universe" \
    "$test_root/boot-mirror/etc/apt/sources.list" \
    || fail "builder bootstrap did not use the mirror snapshot"
grep -Fxq "deb https://mirror.example/ubuntu/${snapshot_id} noble-security main universe" \
    "$test_root/boot-mirror/etc/apt/sources.list" \
    || fail "builder bootstrap left security on the official host"
[[ ! -f "$test_root/boot-mirror/etc/apt/apt.conf.d/00mirror-ca-bootstrap" ]] \
    || fail "builder bootstrap left TLS verification disabled"
grep -E -q 'verify-off update' "$test_root/apt.log" \
    || fail "https mirror did not relax TLS verification before ca-certificates"
grep -E -q 'verify-on install' "$test_root/apt.log" \
    || fail "https mirror kept TLS verification disabled for package installs"

set +e
run_bootstrap "$test_root/boot-bad" APT_MIRROR='not-a-url'
status=$?
set -e
[[ "$status" -ne 0 ]] || fail "builder bootstrap accepted a mirror that is not an http(s) URL"

echo "PASS apt mirror"
