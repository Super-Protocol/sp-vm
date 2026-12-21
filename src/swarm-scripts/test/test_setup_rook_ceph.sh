#!/usr/bin/env bash

# 51.setup-rook-ceph.sh must register ClusterService rke2:rook-ceph only when
# the provider-config flag is on. Current clouds omit the flag, so the default
# path has to stay a no-op: no ClusterPolicy, no ClusterService, no failed boot.

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
under_test="$script_dir/../51.setup-rook-ceph.sh"
[[ -r "$under_test" ]] || { echo "FAIL: not found: $under_test" >&2; exit 1; }

test_root="$(mktemp -d -t sp-setup-rook-ceph.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

mkdir -p "$test_root/sp/swarm" "$test_root/etc/swarm-services/rook-ceph" "$test_root/stub"
printf 'name: rook-ceph\nversion: 1.0.0\n' > "$test_root/etc/swarm-services/rook-ceph/manifest.yaml"

# Stand in for `python3`: `python3 -c ...` is the YAML flag reader and has to
# keep working, while `python3 .../swarm-cli.py ...` is the SwarmDB write we
# want to observe.
cat > "$test_root/stub/python3" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "-c" ]]; then
    exec /usr/bin/python3 "$@"
fi
case "${1:-}" in
    *swarm-cli.py)
        shift
        echo "$*" >> "$SP_TEST_CALL_LOG"
        if [[ "${1:-}" == "get" ]]; then
            entity="${2:-}"
            id="${3:-}"
            case "$entity" in
                ClusterPolicies)
                    [[ "${SP_TEST_RKE2_POLICY:-1}" == "1" && "$id" == "rke2" ]] && exit 0
                    exit 1
                    ;;
                ClusterServices)
                    [[ " ${SP_TEST_EXISTING_SERVICES:-} " == *" $id "* ]] && exit 0
                    exit 1
                    ;;
            esac
            exit 1
        fi
        exit 0
        ;;
esac
exec /usr/bin/python3 "$@"
STUB
chmod +x "$test_root/stub/python3"

write_config() {
    cat > "$test_root/sp/swarm/config.yaml"
}

# $1: extra env assignments are passed by the caller through the environment.
# Returns through `log` so errexit stays live.
run_script() {
    local run_dir call_log status
    run_dir="$(mktemp -d "$test_root/run.XXXXXXXX")"
    call_log="$run_dir/calls.log"
    : > "$call_log"

    status=0
    PATH="$test_root/stub:$PATH" \
    CONFIG="${CONFIG_OVERRIDE:-$test_root/sp/swarm/config.yaml}" \
    LOCATION_PATH="$test_root/etc/swarm-services/rook-ceph" \
    MANIFEST_PATH="${MANIFEST_OVERRIDE:-$test_root/etc/swarm-services/rook-ceph/manifest.yaml}" \
    SP_TEST_CALL_LOG="$call_log" \
    SP_TEST_RKE2_POLICY="${SP_TEST_RKE2_POLICY:-1}" \
    SP_TEST_EXISTING_SERVICES="${SP_TEST_EXISTING_SERVICES:-}" \
        bash "$under_test" >/dev/null || status=$?

    log="$call_log"
    run_status="$status"
    unset CONFIG_OVERRIDE MANIFEST_OVERRIDE SP_TEST_RKE2_POLICY SP_TEST_EXISTING_SERVICES
}

created_rook() {
    grep -q 'create ClusterServices rke2:rook-ceph' "$1"
}

created_policy() {
    grep -q 'create ClusterPolicies' "$1"
}

# 1. Missing provider config is the current-cloud default: skip, do not fail.
CONFIG_OVERRIDE="$test_root/sp/swarm/missing.yaml" run_script
[[ "$run_status" -eq 0 ]] || fail "missing config exited $run_status"
[[ ! -s "$log" ]] || fail "missing config still talked to swarm-cli: $(cat "$log")"

# 2. Config present, flag omitted: still off.
write_config <<'YAML'
base_domain: example.test
YAML
run_script
[[ "$run_status" -eq 0 ]] || fail "omitted flag exited $run_status"
[[ ! -s "$log" ]] || fail "omitted flag still talked to swarm-cli: $(cat "$log")"

# 3. Explicit false stays off.
write_config <<'YAML'
rke2:
  rook_ceph:
    enabled: false
YAML
run_script
[[ "$run_status" -eq 0 ]] || fail "enabled: false exited $run_status"
[[ ! -s "$log" ]] || fail "enabled: false still talked to swarm-cli: $(cat "$log")"

# 4. Flag on registers rke2:rook-ceph on the existing rke2 policy.
write_config <<'YAML'
rke2:
  rook_ceph:
    enabled: true
YAML
run_script
[[ "$run_status" -eq 0 ]] || fail "enabled: true exited $run_status"
created_rook "$log" || fail "enabled: true did not create ClusterService rke2:rook-ceph: $(cat "$log")"
created_policy "$log" && fail "rook-ceph seeder created a ClusterPolicy: $(cat "$log")"
grep -q -- '--cluster_policy=rke2' "$log" || fail "ClusterService was not attached to policy rke2: $(cat "$log")"
grep -q -- "--location=$test_root/etc/swarm-services/rook-ceph" "$log" \
    || fail "ClusterService location was not /etc/swarm-services/rook-ceph: $(cat "$log")"
grep -q 'get ClusterPolicies rke2' "$log" || fail "rke2 policy was never looked up"

# 5. An existing ClusterService is left alone.
SP_TEST_EXISTING_SERVICES="rke2:rook-ceph" run_script
[[ "$run_status" -eq 0 ]] || fail "existing service exited $run_status"
created_rook "$log" && fail "an existing rke2:rook-ceph ClusterService was rewritten"
grep -q 'get ClusterServices rke2:rook-ceph' "$log" || fail "the existing ClusterService was never looked up"

# 6. Flag on without the plugin manifest is a boot error, not a silent skip.
MANIFEST_OVERRIDE="$test_root/etc/swarm-services/rook-ceph/missing.yaml" run_script
[[ "$run_status" -ne 0 ]] || fail "missing manifest succeeded"
created_rook "$log" && fail "missing manifest still created the ClusterService"

# 7. Flag on without the rke2 policy must not invent a new policy.
SP_TEST_RKE2_POLICY=0 run_script
[[ "$run_status" -ne 0 ]] || fail "missing rke2 policy succeeded"
created_policy "$log" && fail "missing rke2 policy caused a ClusterPolicy create"
created_rook "$log" && fail "missing rke2 policy still created the ClusterService"

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
