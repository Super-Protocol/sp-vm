#!/usr/bin/env bash

# SUP-1186: the sealed-restore boot path.
#
# A restore is the one boot where the node has been told that an entire swarm is
# gone and that it is the node bringing it back. Three things decide whether it
# works, none of them observable without actually powering off a cluster, so all
# three are contracts here instead:
#
#   1. THE ORDER. The swarm key has to be on disk before swarm-db starts,
#      because that key encrypts memberlist gossip; and the restored rows have to
#      be in SwarmDB before 00-initialize-secrets.sh runs, because that script
#      mints what it does not find. Both hold through unit ordering and nothing
#      else, and the trap is that `Before=` does not order units that land in
#      different systemd transactions - which is exactly what happens here,
#      because pki-vm-mode and swarm-init both start what follows them with
#      `systemctl --no-block start`.
#
#   2. FAIL CLOSED. A node in `restore` mode that cannot restore must generate
#      NOTHING. A generated root is a second, unrelated swarm that no existing
#      node can join, and it would look like a successful boot.
#
#   3. THE FILE NAMES. The restored chain is written under the names
#      pki-cert-generator produced, read back under the names
#      00-initialize-secrets.sh expects, and imported under the ids the cert-gen
#      template declares. Four hand-maintained copies of one list is three too
#      many to trust.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
if [[ -n "${SP_SWARM_RESTORE_TEST_INSTALLED_ROOT:-}" ]]; then
    # On a built rootfs every unit has been collapsed into one directory.
    unit_dirs=("$SP_SWARM_RESTORE_TEST_INSTALLED_ROOT/etc/systemd/system")
    bin_dir="$SP_SWARM_RESTORE_TEST_INSTALLED_ROOT/usr/local/bin"
    helper_path="$SP_SWARM_RESTORE_TEST_INSTALLED_ROOT/usr/local/bin/pki-authority/pki_configure_helper.py"
    template_path="$SP_SWARM_RESTORE_TEST_INSTALLED_ROOT/etc/super/pki-cert-generator/cert-gen-config-template.yaml"
    secrets_script="$SP_SWARM_RESTORE_TEST_INSTALLED_ROOT/etc/swarm-service-launchers/00-initialize-secrets.sh"
else
    config_dir="$repository_root/src/rootfs/files/configs"
    unit_dirs=("$config_dir/etc/systemd/system" "$config_dir/pki-service/systemd")
    bin_dir="$config_dir/usr/local/bin"
    helper_path="$config_dir/pki-service/scripts/pki_configure_helper.py"
    template_path="$config_dir/pki-service/conf/cert-gen-config-template.yaml"
    secrets_script="$repository_root/src/swarm-scripts/00-initialize-secrets.sh"
fi

checks=0
fail() {
    echo "FAIL: $*" >&2
    exit 1
}
pass() {
    checks=$(( checks + 1 ))
}

work="$(mktemp -d -t sp-swarm-restore.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT

unit_path() {
    local name="$1" dir
    for dir in "${unit_dirs[@]}"; do
        [[ -f "$dir/$name" ]] && { printf '%s\n' "$dir/$name"; return 0; }
    done
    return 1
}

# `Key=a b c` is a list; this answers "does this unit's Key name that unit".
unit_lists() {
    local path="$1" key="$2" wanted="$3"
    sed -n "s/^${key}=//p" "$path" | tr ' ' '\n' | grep -qxF "$wanted"
}

unit_value() {
    sed -n "s/^$2=//p" "$1" | tail -n1
}

logical_lines() {
    sed -e ':a' -e '/\\$/{N;s/\\\n[[:space:]]*/ /;ba' -e '}' "$1"
}

# --- 1. the order ----------------------------------------------------------

restore_unit="$(unit_path swarm-restore.service)" || fail "swarm-restore.service is missing from ${unit_dirs[*]}"
rows_unit="$(unit_path swarm-restore-rows.service)" || fail "swarm-restore-rows.service is missing from ${unit_dirs[*]}"
cert_init_unit="$(unit_path pki-cert-init.service)" || fail "pki-cert-init.service is missing"
services_unit="$(unit_path swarm-services.service)" || fail "swarm-services.service is missing"
swarm_db_unit="$(unit_path swarm-db.service)" || fail "swarm-db.service is missing"
swarm_init_unit="$(unit_path swarm-init.service)" || fail "swarm-init.service is missing"

# Phase A before phase B. The dependency lives on pki-cert-init BECAUSE
# pki-vm-mode.service starts pki-cert-init with `systemctl --no-block start`: a
# Before= declared by swarm-restore.service would put the two in different
# transactions and order nothing, and pki-cert-init could win the race. It would
# then hit the sentinel gate, fail closed, print the console block and retry 60s
# later - correct behaviour reached by a race, on every restore boot.
unit_lists "$cert_init_unit" Wants swarm-restore.service \
    || fail "pki-cert-init.service must Wants=swarm-restore.service, or the restore lands in another transaction and is not ordered"
unit_lists "$cert_init_unit" After swarm-restore.service \
    || fail "pki-cert-init.service must After=swarm-restore.service"
pass

# The trap, stated as a contract: a Before= here would read as correct and do
# nothing. If someone adds it back, this test says why it is not enough.
grep -qE '^Before=.*pki-cert-init\.service' "$restore_unit" \
    && fail "swarm-restore.service declares Before=pki-cert-init.service; that orders nothing across the --no-block start in pki-vm-mode.service. The Wants=/After= on pki-cert-init.service is what orders it."
pass

# Phase C after swarm-db and before the service launchers. Requires=, not just
# After=: a restore that silently skipped the row write would leave the swarm
# with a restored PKI chain and freshly minted plugin secrets.
unit_lists "$rows_unit" Requires swarm-db.service \
    || fail "swarm-restore-rows.service must Requires=swarm-db.service"
unit_lists "$rows_unit" After swarm-db.service \
    || fail "swarm-restore-rows.service must After=swarm-db.service"
unit_lists "$services_unit" Wants swarm-restore-rows.service \
    || fail "swarm-services.service must Wants=swarm-restore-rows.service, or phase C is not pulled into the transaction swarm-init starts it in"
unit_lists "$services_unit" After swarm-restore-rows.service \
    || fail "swarm-services.service must After=swarm-restore-rows.service, or 00-initialize-secrets.sh mints secrets over the restored ones"
pass

# And the other direction must stay empty, or the two deadlock: phase C needs a
# database and swarm-db would be waiting for phase C.
for key in Requires Wants After Requisite BindsTo; do
    grep -qE "^${key}=.*swarm-restore-rows\.service" "$swarm_db_unit" \
        && fail "swarm-db.service declares ${key} on swarm-restore-rows.service, which needs swarm-db to be running: that is a deadlock"
done
pass

# The ordering the issue states as the guard - swarm-db must not start before
# the swarm key file exists - holds transitively, and every link is checked so a
# change to any of them fails here rather than on a restored cluster.
unit_lists "$swarm_db_unit" Requires swarm-init.service \
    || fail "swarm-db.service must Requires=swarm-init.service, which is what keeps it behind pki-cert-init and therefore behind the restore"
unit_lists "$swarm_db_unit" After swarm-init.service \
    || fail "swarm-db.service must After=swarm-init.service"
unit_lists "$swarm_init_unit" Requires pki-cert-init.service \
    || fail "swarm-init.service must Requires=pki-cert-init.service"
unit_lists "$swarm_init_unit" After pki-cert-init.service \
    || fail "swarm-init.service must After=pki-cert-init.service"
pass

# Attestation collateral: unwrapping a share means presenting this node's
# evidence, which needs the same collateral pki-cert-init needs.
unit_lists "$restore_unit" Requires tdx-collateral.service \
    || fail "swarm-restore.service must Requires=tdx-collateral.service: unwrapping a share needs quote collateral"
unit_lists "$restore_unit" Requires pki-vm-mode.service \
    || fail "swarm-restore.service must Requires=pki-vm-mode.service: it reads the mode that unit writes"
pass

# --- the ExecConditions, executed rather than read --------------------------

exec_condition() {
    local path="$1" mode_file="$2" line
    line="$(logical_lines "$path" | sed -n 's/^ExecCondition=\/bin\/bash -c //p' | tail -n1)"
    [[ -n "$line" ]] || return 2
    # Strip the single quotes systemd keeps around the snippet, and point it at
    # this test's mode file instead of the guest's.
    line="${line#\'}"
    line="${line%\'}"
    line="${line//\/etc\/swarm\/swarm-vm-mode/$mode_file}"
    bash -c "$line"
}

for mode in init restore normal "" missing; do
    mode_file="$work/vm-mode-$mode"
    [[ "$mode" == "missing" ]] || printf '%s\n' "$mode" >"$mode_file"

    exec_condition "$cert_init_unit" "$mode_file"
    cert_init_runs=$?
    exec_condition "$restore_unit" "$mode_file"
    restore_runs=$?
    exec_condition "$rows_unit" "$mode_file"
    rows_runs=$?

    case "$mode" in
        init)
            (( cert_init_runs == 0 )) || fail "pki-cert-init.service must still run in 'init' mode"
            (( restore_runs != 0 )) || fail "swarm-restore.service must not run in 'init' mode"
            (( rows_runs != 0 )) || fail "swarm-restore-rows.service must not run in 'init' mode"
            ;;
        restore)
            (( cert_init_runs == 0 )) || fail "pki-cert-init.service must run in 'restore' mode: it issues this node's certificate from the restored root"
            (( restore_runs == 0 )) || fail "swarm-restore.service must run in 'restore' mode"
            (( rows_runs == 0 )) || fail "swarm-restore-rows.service must run in 'restore' mode"
            ;;
        *)
            (( cert_init_runs != 0 )) || fail "pki-cert-init.service must not run in '${mode:-<empty>}' mode"
            (( restore_runs != 0 )) || fail "swarm-restore.service must not run in '${mode:-<empty>}' mode"
            (( rows_runs != 0 )) || fail "swarm-restore-rows.service must not run in '${mode:-<empty>}' mode"
            ;;
    esac
done
pass

# --- 2. fail closed --------------------------------------------------------

cert_init="$bin_dir/pki-cert-init.sh"
[[ -r "$cert_init" ]] || fail "not found: $cert_init"

# Stands in for the helper and the generator. The helper answers `restore-config`
# with whatever this test put in the fixture, and every call is logged so the
# test can assert what the script asked for - and, more importantly, what it did
# not ask for.
setup_cert_init_stubs() {
    local root="$1" allow_new_swarm="$2"
    mkdir -p "$root/stub"
    cat > "$root/stub/helper-python" <<STUB
#!/usr/bin/env bash
# \`python3 -c ...\` is the script's own JSON reader and has to keep working;
# everything else is a helper invocation this test wants to observe.
if [[ "\${1:-}" == "-c" ]]; then
    exec /usr/bin/python3 "\$@"
fi
echo "python \$*" >> "$root/calls"
for arg in "\$@"; do
    if [[ "\$arg" == "restore-config" ]]; then
        echo '{"allow_new_swarm": ${allow_new_swarm}, "swarm_id": "g-1"}'
        exit 0
    fi
done
exit 0
STUB
    cat > "$root/stub/generator" <<STUB
#!/usr/bin/env bash
echo "generator \$*" >> "$root/calls"
exit 0
STUB
    chmod +x "$root/stub/helper-python" "$root/stub/generator"
    : >"$root/calls"
}

run_cert_init() {
    local root="$1"
    SP_PKI_CERT_INIT_TEMPLATE="$template_path" \
    SP_PKI_CERT_INIT_CONFIG="$root/cert-gen-config.yaml" \
    SP_PKI_CERT_INIT_HELPER="$helper_path" \
    SP_PKI_CERT_INIT_PYTHON="$root/stub/helper-python" \
    SP_PKI_CERT_INIT_GENERATOR="$root/stub/generator" \
    SP_PKI_CERT_INIT_VM_MODE_FILE="$root/vm-mode" \
    SP_PKI_CERT_INIT_SWARM_CONFIG="$root/config.yaml" \
    SP_PKI_CERT_INIT_RESTORE_SENTINEL="$root/ok" \
        bash "$cert_init" >"$root/stdout" 2>"$root/stderr"
}

# restore mode, no sentinel, no override: generate NOTHING.
root="$work/closed"; mkdir -p "$root"
setup_cert_init_stubs "$root" false
printf 'restore\n' >"$root/vm-mode"
run_cert_init "$root"
status=$?
(( status == 69 )) \
    || fail "a restore boot with no sentinel must exit 69 (EX_UNAVAILABLE), got ${status}"
grep -q 'generator' "$root/calls" \
    && fail "a restore boot with no sentinel invoked pki-cert-generator: that generates a second, unrelated swarm"
grep -q -- '--mode' "$root/calls" \
    && fail "a restore boot with no sentinel rendered a cert-gen config; it must stop before that. Calls: $(cat "$root/calls")"
grep -q 'refusing to generate a chain' "$root/stderr" \
    || fail "the refusal must say on the console why nothing was generated; stderr was: $(cat "$root/stderr")"
pass

# restore mode with the sentinel: render the IMPORT config and issue the node
# certificate from the restored chain.
root="$work/open"; mkdir -p "$root"
setup_cert_init_stubs "$root" false
printf 'restore\n' >"$root/vm-mode"
: >"$root/ok"
run_cert_init "$root"
status=$?
(( status == 0 )) || fail "a restore boot with the sentinel must proceed, got ${status}: $(cat "$root/stderr")"
grep -q -- '--mode restore' "$root/calls" \
    || fail "a restore boot must render the config with --mode restore; calls were: $(cat "$root/calls")"
grep -q 'generator' "$root/calls" \
    || fail "a restore boot with the sentinel must still issue this node's certificate"
pass

# restore mode, no sentinel, but the operator asked for a new swarm in the
# provider config. This is the only documented override and it must be loud.
root="$work/override"; mkdir -p "$root"
setup_cert_init_stubs "$root" true
printf 'restore\n' >"$root/vm-mode"
run_cert_init "$root"
status=$?
(( status == 0 )) || fail "restore.allow_new_swarm must let the boot create a new swarm, got ${status}"
grep -q -- '--mode init' "$root/calls" \
    || fail "the allow_new_swarm override must fall back to full generation (--mode init); calls were: $(cat "$root/calls")"
grep -q 'creating a NEW swarm' "$root/stderr" \
    || fail "the override must say on the console that the old swarm is NOT being recovered"
pass

# init mode is unchanged: no sentinel is consulted and nothing new is required.
root="$work/init"; mkdir -p "$root"
setup_cert_init_stubs "$root" false
printf 'init\n' >"$root/vm-mode"
run_cert_init "$root"
status=$?
(( status == 0 )) || fail "an init boot must be unaffected, got ${status}: $(cat "$root/stderr")"
grep -q -- '--mode init' "$root/calls" \
    || fail "an init boot must render the generation config; calls were: $(cat "$root/calls")"
pass

# --- 3. phase A ------------------------------------------------------------

restore_script="$bin_dir/swarm-restore.sh"
[[ -r "$restore_script" ]] || fail "not found: $restore_script"

CERT_STEMS=(root_basic root_lite subroot_device_basic subroot_device_lite subroot_evidence_basic subroot_evidence_lite)

# Stands in for sp-sealed-backup. SP_TEST_UNSEAL_SKIP lists chain stems it
# "forgets" to write, and SP_TEST_UNSEAL_EXIT is the code it exits with.
write_unseal_stub() {
    local path="$1"
    cat > "$path" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
while [[ $# -gt 0 ]]; do
    case "$1" in
        --swarm-key-out) key_out="$2"; shift 2 ;;
        --certs-out) certs_out="$2"; shift 2 ;;
        --secrets-out) secrets_out="$2"; shift 2 ;;
        --result-out) result_out="$2"; shift 2 ;;
        *) shift ;;
    esac
done
exit_code="${SP_TEST_UNSEAL_EXIT:-0}"
if (( exit_code != 0 )); then
    exit "$exit_code"
fi
printf 'restored-swarm-key\n' > "$key_out"
mkdir -p "$certs_out"
for stem in root_basic root_lite subroot_device_basic subroot_device_lite subroot_evidence_basic subroot_evidence_lite; do
    skip=0
    for skipped in ${SP_TEST_UNSEAL_SKIP:-}; do
        [[ "$stem" == "$skipped" ]] && skip=1
    done
    (( skip )) && continue
    printf -- '-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$stem" > "$certs_out/${stem}_cert.pem"
    printf -- '-----BEGIN PRIVATE KEY-----\n%s\n-----END PRIVATE KEY-----\n' "$stem" > "$certs_out/${stem}_key.pem"
done
printf '{"rke2_join_token": "token", "pki_auth_token": "auth"}\n' > "$secrets_out"
printf '{"version": 42, "result": "ok", "custodians": ["dev"], "mrenclave": "ab"}\n' > "$result_out"
exit 0
STUB
    chmod +x "$path"
}

run_phase_a() {
    local root="$1"
    SP_SWARM_RESTORE_CONFIG="$root/config.yaml" \
    SP_SWARM_RESTORE_HELPER="$helper_path" \
    SP_SWARM_RESTORE_PYTHON="/usr/bin/python3" \
    SP_SWARM_RESTORE_UNSEAL="$root/sp-sealed-backup" \
    SP_SWARM_RESTORE_RUNTIME_DIR="$root/run" \
    SP_SWARM_RESTORE_KEY_FILE="$root/etc/swarm.key" \
    SP_SWARM_RESTORE_CERTS_DIR="$root/etc/certs" \
        bash "$restore_script" >"$root/stdout" 2>"$root/stderr"
}

setup_phase_a() {
    local root="$1"
    mkdir -p "$root/etc" "$root/run"
    cat > "$root/config.yaml" <<'YAML'
swarm_db:
  node_name: node-1
  join_addresses: []
  bootstrap: true
pki_authority:
  networkID: swarm
  caBundle: ''
  servers: []
restore:
  enabled: true
  swarm_id: g-1
  store:
    backend: file
    path: /payloads
  custodians:
    - backend: dev
YAML
    write_unseal_stub "$root/sp-sealed-backup"
}

# Happy path: the sentinel is raised and everything behind it is present.
root="$work/phase-a-ok"; setup_phase_a "$root"
run_phase_a "$root" || fail "phase A failed on the happy path: $(cat "$root/stderr")"
[[ -f "$root/run/ok" ]] || fail "phase A did not raise the sentinel"
[[ -s "$root/etc/swarm.key" ]] || fail "phase A did not leave the restored swarm key"
[[ "$(stat -c '%a' "$root/etc/swarm.key")" == "600" ]] \
    || fail "the restored swarm key must be 0600, is $(stat -c '%a' "$root/etc/swarm.key")"
[[ "$(stat -c '%a' "$root/run/secrets.json")" == "600" ]] \
    || fail "the staged plaintext must be 0600, is $(stat -c '%a' "$root/run/secrets.json")"
for stem in "${CERT_STEMS[@]}"; do
    [[ "$(stat -c '%a' "$root/etc/certs/${stem}_key.pem")" == "600" ]] \
        || fail "restored private key ${stem}_key.pem must be 0600"
done
pass

# The unseal failed: no sentinel, so pki-cert-init generates nothing.
root="$work/phase-a-fail"; setup_phase_a "$root"
SP_TEST_UNSEAL_EXIT=1 run_phase_a "$root" \
    && fail "phase A must fail when the unseal fails"
[[ -f "$root/run/ok" ]] \
    && fail "phase A raised the sentinel after a failed unseal: pki-cert-init would then generate a chain over a swarm it never restored"
pass

# The unseal exited 0 having written half the chain. The sentinel means "every
# file the later phases read is present", which is a property of the file set
# and not of an exit code - so it must stay down.
root="$work/phase-a-partial"; setup_phase_a "$root"
SP_TEST_UNSEAL_SKIP="subroot_device_basic" run_phase_a "$root" \
    && fail "phase A must fail on an incomplete chain even when the unseal exits 0"
[[ -f "$root/run/ok" ]] && fail "phase A raised the sentinel on an incomplete chain"
grep -q 'subroot_device_basic_cert.pem' "$root/stderr" \
    || fail "the failure must name the missing files; stderr was: $(cat "$root/stderr")"
pass

# A stale sentinel from an earlier attempt must not survive into this one.
root="$work/phase-a-stale"; setup_phase_a "$root"
: >"$root/run/ok"
SP_TEST_UNSEAL_EXIT=1 run_phase_a "$root" \
    && fail "phase A must fail when the unseal fails"
[[ -f "$root/run/ok" ]] \
    && fail "a stale sentinel from a previous attempt survived a failed restore"
pass

# A malformed restore section must stop the attempt before anything is fetched.
root="$work/phase-a-bad-config"; setup_phase_a "$root"
printf 'restore:\n  enabled: true\n  swarm_id: g-1\n  typo: 1\n' >"$root/config.yaml"
run_phase_a "$root" && fail "phase A must refuse a malformed restore section"
[[ -f "$root/run/ok" ]] && fail "phase A raised the sentinel on a malformed restore section"
pass

# --- 4. phase C ------------------------------------------------------------

rows_script="$bin_dir/swarm-restore-rows.sh"
[[ -r "$rows_script" ]] || fail "not found: $rows_script"

setup_phase_c() {
    local root="$1"
    mkdir -p "$root/run" "$root/stub"
    cat > "$root/config.yaml" <<'YAML'
swarm_db:
  node_name: node-1
YAML
    printf '{"rke2_join_token": "token", "pki_auth_token": "auth"}\n' >"$root/run/secrets.json"
    printf '{"version": 42, "result": "ok"}\n' >"$root/run/result.json"
    : >"$root/run/ok"
    : >"$root/calls"

    # Stands in for python3: `python3 -c ...` is the script's own YAML and JSON
    # reader and has to keep working, while `python3 .../swarm-cli.py ...` is the
    # SwarmDB write this test observes.
    cat > "$root/stub/python3" <<STUB
#!/usr/bin/env bash
set -uo pipefail
if [[ "\${1:-}" == "-c" ]]; then
    exec /usr/bin/python3 "\$@"
fi
case "\${1:-}" in
    *swarm-cli.py)
        shift
        echo "\$*" >> "$root/calls"
        if [[ "\${1:-}" == "get" ]]; then
            for existing in \${SP_TEST_EXISTING_SECRETS:-}; do
                [[ "\${3:-}" == "\$existing" ]] && exit 0
            done
            exit 1
        fi
        exit \${SP_TEST_CREATE_EXIT:-0}
        ;;
esac
exec /usr/bin/python3 "\$@"
STUB
    chmod +x "$root/stub/python3"
}

run_phase_c() {
    local root="$1"
    SP_SWARM_RESTORE_ROWS_CONFIG="$root/config.yaml" \
    SP_SWARM_RESTORE_ROWS_PYTHON="$root/stub/python3" \
    SP_SWARM_RESTORE_ROWS_CLI="$root/swarm-cli.py" \
    SP_SWARM_RESTORE_ROWS_RUNTIME_DIR="$root/run" \
        bash "$rows_script" >"$root/stdout" 2>"$root/stderr"
}

# Happy path: one create per row, the record written, the plaintext destroyed.
root="$work/phase-c-ok"; setup_phase_c "$root"
run_phase_c "$root" || fail "phase C failed on the happy path: $(cat "$root/stderr")"
grep -qx 'create SwarmSecrets pki_auth_token --value auth' "$root/calls" \
    || fail "phase C did not write pki_auth_token; calls were: $(cat "$root/calls")"
grep -qx 'create SwarmSecrets rke2_join_token --value token' "$root/calls" \
    || fail "phase C did not write rke2_join_token; calls were: $(cat "$root/calls")"
grep -q 'create NodeProperties --node node-1 --name sealed_backup_last_restore' "$root/calls" \
    || fail "phase C did not publish the restore result as a node property (R9)"
grep -q 'create Measurements --node node-1 --measurement_type sealed_backup' "$root/calls" \
    || fail "phase C did not write the sealed_backup audit row (R10)"
[[ -e "$root/run/secrets.json" ]] \
    && fail "phase C left the decrypted rows on disk at $root/run/secrets.json"
pass

# Create-only: a row the swarm already holds is left alone. The CLI enforces
# this too (test_swarm_cli_secrets.py), and so does this script, because the
# acceptance criterion is "a restore into a swarm that already has secrets
# changes nothing" and it has to hold at both layers.
root="$work/phase-c-existing"; setup_phase_c "$root"
SP_TEST_EXISTING_SECRETS="pki_auth_token" run_phase_c "$root" \
    || fail "phase C failed with an existing row: $(cat "$root/stderr")"
grep -q 'create SwarmSecrets pki_auth_token' "$root/calls" \
    && fail "phase C overwrote a secret the swarm already holds"
grep -qx 'create SwarmSecrets rke2_join_token --value token' "$root/calls" \
    || fail "phase C skipped the rows that were missing"
pass

# No sentinel: write nothing at all. Reaching this unit without it means phase A
# did not finish, and a partial row set is worse than no restore.
root="$work/phase-c-no-gate"; setup_phase_c "$root"
rm -f "$root/run/ok"
run_phase_c "$root" && fail "phase C must refuse to run without the sentinel"
[[ -s "$root/calls" ]] && fail "phase C wrote rows with no sentinel: $(cat "$root/calls")"
pass

# A reader that dies halfway must not look like a short but complete row set.
# `mapfile < <(cmd)` reports mapfile's status and not the command's, so without
# the completion marker this truncation writes the first row and calls it done.
root="$work/phase-c-truncated"; setup_phase_c "$root"
printf '[{"id": "a", "value": "ok"}, {"id": "b", "value": 7}]\n' >"$root/run/secrets.json"
run_phase_c "$root" && fail "phase C must fail when the restored rows cannot be read in full"
[[ -s "$root/calls" ]] \
    && fail "phase C wrote a partial row set from a truncated read: $(cat "$root/calls")"
pass

# A failed write fails the unit - and still destroys the staged plaintext,
# because the trap owns that and not the happy path.
root="$work/phase-c-write-fails"; setup_phase_c "$root"
SP_TEST_CREATE_EXIT=1 run_phase_c "$root" \
    && fail "phase C must fail when a row cannot be written"
[[ -e "$root/run/secrets.json" ]] \
    && fail "phase C left the decrypted rows on disk after a failed write"
pass

# --- 5. the file names -----------------------------------------------------

# The CA ids in the shipped cert-gen template.
mapfile -t template_ids < <(python3 -I -c "
import sys, yaml
template = yaml.safe_load(open(sys.argv[1]))
for cert in template['certificates']:
    if cert['certRole'] != 'endentity':
        print(cert['id'])" "$template_path" | sort)
(( ${#template_ids[@]} )) || fail "could not read the CA ids out of $template_path"

# The stems phase A checks for after the unseal.
mapfile -t restore_stems < <(sed -n '/^readonly -a SWARM_INIT_CERT_STEMS=(/,/^)/p' "$restore_script" \
    | sed -e '1d' -e '$d' -e 's/[[:space:]]//g' | grep -v '^$' | sort)
(( ${#restore_stems[@]} )) || fail "could not read SWARM_INIT_CERT_STEMS out of $restore_script"

# The rows 00-initialize-secrets.sh reads back out of the same directory.
mapfile -t secret_stems < <(sed -n '/^SWARM_INIT_CERT_SECRET_KEYS=(/,/^)/p' "$secrets_script" \
    | sed -e '1d' -e '$d' -e 's/[[:space:]"]//g' | grep -v '^$' \
    | sed -e 's/_cert$//' -e 's/_key$//' | sort -u)
(( ${#secret_stems[@]} )) || fail "could not read SWARM_INIT_CERT_SECRET_KEYS out of $secrets_script"

[[ "${template_ids[*]}" == "${restore_stems[*]}" ]] \
    || fail "swarm-restore.sh checks for a different chain than the cert-gen template declares: [${restore_stems[*]}] vs [${template_ids[*]}]"
[[ "${template_ids[*]}" == "${secret_stems[*]}" ]] \
    || fail "00-initialize-secrets.sh stores a different chain than the cert-gen template declares: [${secret_stems[*]}] vs [${template_ids[*]}]"
pass

# And the one that makes a restore idempotent: the script that re-seeds the rows
# has to treat a restore boot as a seeding boot, or it mints new secrets over
# the restored ones and removes nothing.
grep -q 'init | restore)' "$secrets_script" \
    || fail "00-initialize-secrets.sh does not treat 'restore' as a seeding mode, so it would mint new secrets over the restored ones and leave the restored private keys in place"
pass

echo "PASS: ${checks} contracts of the sealed-restore boot path hold"
