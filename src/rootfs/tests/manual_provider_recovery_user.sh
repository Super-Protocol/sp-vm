#!/usr/bin/env bash
# Optional coordinator test using unique runtime-only user units. No VM required.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
source_unit=$here/../files/configs/etc/systemd/system/provider-config.service
tmp=$(mktemp -d)
prefix="sp-recovery-${tmp##*.}"
provider=$prefix-provider.service
collateral=$prefix-collateral.service
ctl=(systemctl --user)
cleanup() {
  "${ctl[@]}" stop "$provider" "$collateral" >/dev/null 2>&1 || true
  "${ctl[@]}" disable --runtime "$provider" "$collateral" >/dev/null 2>&1 || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT
# Preserve the shipped recovery command and restart semantics. Only time,
# unit names and provider I/O are substituted for the isolated test.
post=$(grep '^ExecStartPost=' "$source_unit")
[[ "$post" == 'ExecStartPost=/usr/bin/systemctl --no-block start tdx-collateral.service' ]]
post=${post/systemctl /systemctl --user }
post=${post/tdx-collateral.service/$collateral}
cat >"$tmp/$provider" <<EOF
[Unit]
Before=$collateral
StartLimitIntervalSec=0
[Service]
Type=oneshot
RemainAfterExit=yes
Restart=on-failure
RestartSec=2
ExecStart=/bin/bash -c 'if ! test -f $tmp/attempt; then touch $tmp/attempt; exit 1; fi; touch $tmp/ready'
$post
EOF
cat >"$tmp/$collateral" <<EOF
[Unit]
After=$provider
Requires=$provider
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/test -f $tmp/ready
ExecStartPost=/usr/bin/touch $tmp/recovered
EOF
"${ctl[@]}" link --runtime "$tmp/$provider" "$tmp/$collateral"
if "${ctl[@]}" start "$collateral"; then echo 'Initial start should fail' >&2; exit 1; fi
test -f "$tmp/attempt"
test ! -e "$tmp/recovered"
for _ in {1..15}; do
  if [[ -f $tmp/recovered ]] && "${ctl[@]}" is-active --quiet "$collateral"; then
    echo "Provider retry started the dropped collateral job"
    exit 0
  fi
  sleep 1
done
exit 1
