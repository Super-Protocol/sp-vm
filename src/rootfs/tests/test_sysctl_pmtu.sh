#!/usr/bin/env bash

# SUP-1054: the sysctl drop-in that keeps a NodePort hairpin from blackholing a
# large request body. Two things are pinned here, and both have already been
# wrong in this image:
#
#   1. The setting is delivered through /etc/sysctl.d. `etc/sysctl.conf.append`
#      is ADDed to /buildroot by the Dockerfile and never consumed, so a line
#      added there reaches no guest -- `vm.swappiness` and
#      `fs.inotify.max_user_instances` from that file both read their kernel
#      defaults on a running build-488 node.
#   2. Nothing later in the sysctl.d ordering overrides tcp_mtu_probing. On
#      Ubuntu /etc/sysctl.d/99-sysctl.conf is a symlink to /etc/sysctl.conf and
#      is applied last, so a value repeated there would win.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
if [[ -n "${SP_SYSCTL_PMTU_TEST_INSTALLED_ROOT:-}" ]]; then
    etc_dir="$SP_SYSCTL_PMTU_TEST_INSTALLED_ROOT/etc"
else
    etc_dir="$repository_root/src/rootfs/files/configs/etc"
fi
dropin="$etc_dir/sysctl.d/90-sp-pmtu.conf"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[[ -f "$dropin" ]] || fail "sysctl drop-in is missing at $dropin"

# The value, not just the key: `1` only reacts after a connection has already
# retransmitted into a detected blackhole, and measured on a test cloud it left
# 3 of 4 cold large POSTs stalling for the full 60 s. Only `2` keeps every
# connection under the overlay MTU from its first segment.
grep -Eqx 'net\.ipv4\.tcp_mtu_probing[[:space:]]*=[[:space:]]*2' "$dropin" \
    || fail "$dropin must set net.ipv4.tcp_mtu_probing = 2"

# A drop-in that lands after ours would silence it. 99-sysctl.conf is the
# distro's symlink to /etc/sysctl.conf, so that file counts as sysctl.d too.
name="$(basename "$dropin")"
while IFS= read -r later; do
    [[ -n "$later" ]] || continue
    grep -Eq '^[[:space:]]*net\.ipv4\.tcp_mtu_probing[[:space:]]*=' "$later" \
        && fail "$later sorts after $name and also sets net.ipv4.tcp_mtu_probing"
done < <(
    find "$etc_dir/sysctl.d" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null \
        | sort | awk -v n="$name" 'n < $0 {print}' \
        | sed "s|^|$etc_dir/sysctl.d/|"
)
if [[ -f "$etc_dir/sysctl.conf" ]]; then
    grep -Eq '^[[:space:]]*net\.ipv4\.tcp_mtu_probing[[:space:]]*=' "$etc_dir/sysctl.conf" \
        && fail "/etc/sysctl.conf is applied last (99-sysctl.conf) and also sets net.ipv4.tcp_mtu_probing"
fi

# The dead file this fix deliberately does not use. If it ever starts being
# installed, that is fine -- but the drop-in must not quietly move into it.
append="$etc_dir/sysctl.conf.append"
if [[ -f "$append" ]]; then
    grep -Eq '^[[:space:]]*net\.ipv4\.tcp_mtu_probing[[:space:]]*=' "$append" \
        && fail "sysctl.conf.append is not installed into the image; keep the setting in sysctl.d"
fi

echo "all sysctl pmtu tests passed"
