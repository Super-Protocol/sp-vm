#!/usr/bin/env bash

# What a node can be told about a provider_config that never arrived.
#
# A release guest has no SSH, and on an Azure confidential VM the serial console
# is empty — boot diagnostics returns the UEFI screen clear and nothing else. So
# :9180/api/v1/nodeHealth, which aggregates /run/sp-health/*.json, is the ONLY
# channel. SUP-984's first paid QA run spent 46 minutes watching three nodes
# report `node-serving:no-local-evidence` while the actual cause — a userData
# descriptor the image could not read — was written only to a journal nobody can
# reach.
#
# These are the fields that decide what an operator sees, so they are what is
# asserted here rather than the prose:
#
#   state=failed, terminal=true,  gate=true  -> the node rolls up to `blocked`,
#       and cluster.sh stops waiting instead of burning its budget (SUP-376);
#   state=failed, terminal=false, gate=true  -> `degraded`, a retry may fix it;
#   state=ok,     gate=FALSE                 -> informational. It must not be a
#       gate: this unit is a oneshot with RemainAfterExit, so it never publishes
#       again, and a gate record that stops being refreshed reads as stale —
#       which would turn a healthy node `degraded` once ttl_sec elapsed.

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
if [[ -n "${SP_PROVIDER_CONFIG_TEST_INSTALLED_ROOT:-}" ]]; then
    config_root="$SP_PROVIDER_CONFIG_TEST_INSTALLED_ROOT/usr/local/bin"
else
    config_root="$repository_root/src/rootfs/files/configs/usr/local/bin"
fi
under_test="$config_root/provider-config.sh"
publisher="$config_root/sp-health-publish"
[[ -r "$under_test" ]] || { echo "FAIL: not found: $under_test" >&2; exit 1; }
[[ -r "$publisher" ]] || { echo "FAIL: not found: $publisher" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq is not installed" >&2; exit 0; }

test_root="$(mktemp -d -t sp-provider-config-health.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

AZURE_CHASSIS_ASSET_TAG="7783-7084-3265-9085-8269-3286-77"

config_yaml="$test_root/config.yaml"
printf 'swarm_domain: test.example\n' > "$config_yaml"
config_b64="$(base64 -w0 <"$config_yaml")"

archive="$test_root/payload.tar.gz"
mkdir -p "$test_root/src/swarm"
printf 'swarm_domain: test.example\n' > "$test_root/src/swarm/config.yaml"
tar -czf "$archive" -C "$test_root/src" .
archive_sha256="$(sha256sum "$archive" | awk '{print $1}')"

make_curl_stub() {
    local bin_dir="$1"
    mkdir -p "$bin_dir"
    cat > "$bin_dir/curl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
url=""
out=""
write_out=""
prev=""
for arg in "$@"; do
    case "$prev" in
        -o) out="$arg" ;;
        -w|--write-out) write_out="$arg" ;;
    esac
    case "$arg" in
        http://*|https://*) url="$arg" ;;
    esac
    prev="$arg"
done
emit_code() { [[ -z "$write_out" ]] || printf '%s' "${write_out//'%{http_code}'/$1}"; }
case "$url" in
    *userData*) printf '%s' "$SP_TEST_USER_DATA"; exit 0 ;;
    *azEnvironment*|*computeMetadata*) exit 1 ;;
    *blob.core.windows.net*)
        if [[ "${SP_TEST_BLOB_CODE:-200}" == "200" ]]; then
            [[ -z "$out" ]] || cp "$SP_TEST_BLOB_FILE" "$out"
            emit_code 200
            exit 0
        fi
        [[ -z "$out" ]] || : > "$out"
        emit_code "$SP_TEST_BLOB_CODE"
        exit 0
        ;;
esac
exit 1
STUB
    chmod +x "$bin_dir/curl"
}

# One run with /sp, DMI and curl faked, and the REAL sp-health-publish writing
# into a per-case records directory.
run_case() {
    local name="$1" descriptor="$2" blob_code="$3" sp_dir="$4"
    local case_root="$test_root/$name"
    mkdir -p "$case_root/dmi" "$case_root/bin"
    printf '%s\n' "$AZURE_CHASSIS_ASSET_TAG" > "$case_root/dmi/chassis_asset_tag"
    printf 'Microsoft Corporation\n' > "$case_root/dmi/sys_vendor"
    make_curl_stub "$case_root/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$case_root/bin/chown"
    chmod +x "$case_root/bin/chown"
    mkdir -p "$case_root/health"

    CASE_HEALTH_DIR="$case_root/health"
    CASE_LOG="$case_root/log"

    set +e
    PATH="$case_root/bin:$PATH" \
    SP_TEST_USER_DATA="$(printf '%s' "$descriptor" | base64 -w0)" \
    SP_TEST_BLOB_CODE="$blob_code" \
    SP_TEST_BLOB_FILE="$archive" \
    SP_HEALTH_PUBLISH="$publisher" \
    SP_HEALTH_STATE_DIR="$CASE_HEALTH_DIR" \
    SP_PROVIDER_CONFIG_SP_DIR="$sp_dir" \
    SP_PROVIDER_CONFIG_PASSWD_FILE="$case_root/passwd-s3fs" \
    SP_PROVIDER_CONFIG_DMI_DIR="$case_root/dmi" \
    SP_PROVIDER_CONFIG_STAGE_ROOT="$case_root" \
        bash "$under_test" start >"$CASE_LOG" 2>&1
    local status=$?
    set -e
    return "$status"
}

record() {
    local file="$CASE_HEALTH_DIR/provider-config.json"
    [[ -f "$file" ]] || fail "no health record was published; the only channel a release guest has stayed silent. Log: $(cat "$CASE_LOG")"
    jq -r "$1" "$file"
}

expect_record() {
    local want_state="$1" want_terminal="$2" want_gate="$3" want_class="$4"
    local got
    got="$(record '[.state, (.terminal|tostring), (.gate|tostring), .reason_class] | join(" ")')"
    [[ "$got" == "$want_state $want_terminal $want_gate $want_class" ]] \
        || fail "expected record '$want_state $want_terminal $want_gate $want_class', got '$got'"
    # Composed, never captured: :9180 is unauthenticated and world-open, so a
    # reason that leaked a URL or a filesystem path would be served to anyone.
    local reason
    reason="$(record '.reason')"
    [[ -n "$reason" ]] || fail "the record carries no reason, so it is not diagnosable"
    case "$reason" in
        *http*|*://*|*/sp/*|*blob.core*) fail "the reason captured third-party text: '$reason'" ;;
    esac
    [[ "$(record '.unit')" == "provider-config.service" ]] || fail "wrong unit in the record"
    [[ "$(record '.schema')" == "sp.unit-health/v1" ]] || fail "wrong schema in the record"
}

### 1. The SUP-984 failure: a descriptor shape this image cannot read ##########
#
# The one that cost a paid QA run. It has to be TERMINAL — the script that reads
# userData is baked into a signed image, so no restart can teach it a new shape
# — and it has to be a GATE, so the node rolls up to `blocked` and cluster.sh
# stops waiting rather than timing out.

if run_case unsupported '{"provider_config":{"something_else":true}}' 200 "$test_root/sp-unsupported"; then
    fail "an unreadable descriptor must make provider-config.sh exit non-zero"
fi
expect_record failed true true descriptor-unsupported
grep -q 'predates it' "$CASE_LOG" \
    || fail "the log must say the image predates the descriptor, got: $(cat "$CASE_LOG")"

### 2. No provider_config at all in userData ##################################

if run_case empty_userdata '' 200 "$test_root/sp-empty-userdata"; then
    fail "empty userData must make provider-config.sh exit non-zero"
fi
expect_record failed true true userdata-empty

### 3. The archive is gone: terminal. Unreachable: NOT terminal ###############
#
# The distinction is the whole point of the record: `blocked` ends an operator's
# wait, `degraded` tells them to keep waiting. Getting it backwards either
# strands a node that would have recovered or hangs on one that never will.

descriptor_archive="$(printf '{"provider_config":{"url":"https://acct.blob.core.windows.net/provider-config/a.tar.gz?sig=x","sha256":"%s"}}' "$archive_sha256")"

if run_case archive_gone "$descriptor_archive" 404 "$test_root/sp-archive-gone"; then
    fail "a 404 archive must make provider-config.sh exit non-zero"
fi
expect_record failed true true archive-gone

if run_case archive_flaky "$descriptor_archive" 503 "$test_root/sp-archive-flaky"; then
    fail "a 503 archive must make provider-config.sh exit non-zero"
fi
expect_record failed false true archive-unreachable

### 4. A refused inline path is terminal, and names no path ###################

descriptor_escape="$(jq -nc --arg c "$config_b64" '{provider_config:{inline:{"../etc/passwd":$c}}}')"
if run_case escape "$descriptor_escape" 200 "$test_root/sp-escape"; then
    fail "an escaping inline path must make provider-config.sh exit non-zero"
fi
expect_record failed true true inline-path-rejected

### 5. Success publishes ok, and NOT as a gate ################################
#
# This is a oneshot with RemainAfterExit: it never publishes again. A gate
# record that stops being refreshed is stale to the aggregator, and a stale gate
# record rolls up to `degraded` BEFORE node-serving's witness is considered —
# so `gate: true` here would make every healthy node report degraded once
# ttl_sec elapsed.

sp_ok="$test_root/sp-ok"
descriptor_inline="$(jq -nc --arg c "$config_b64" '{provider_config:{inline:{"swarm/config.yaml":$c}}}')"
run_case ok "$descriptor_inline" 200 "$sp_ok" \
    || fail "a valid inline descriptor must succeed, got: $(cat "$CASE_LOG")"
expect_record ok false false ready
[[ -f "$sp_ok/swarm/config.yaml" ]] || fail "the config must still be installed"

### 6. The archive path publishes the same ok record ##########################

run_case ok_archive "$descriptor_archive" 200 "$test_root/sp-ok-archive" \
    || fail "a reachable archive must succeed, got: $(cat "$CASE_LOG")"
expect_record ok false false ready

### 7. An already-populated /sp is ok, not silence ############################

run_case idempotent "$descriptor_inline" 404 "$sp_ok" \
    || fail "a populated /sp must short-circuit, got: $(cat "$CASE_LOG")"
expect_record ok false false ready

### 8. Every record the script can publish is one the publisher accepts #######
#
# sp-health-publish validates its own arguments and exits 64 on a bad one, which
# this script swallows with a log line — so a typo'd state or a reason_class
# that is not kebab-case would silently publish NOTHING, in the one place where
# silence is the failure being fixed. Catch it here instead.

classes="$(grep -oE 'publish_health [a-z]+ (true|false) (true|false) [a-z-]+' "$under_test" | awk '{print $2, $3, $4, $5}' | sort -u)"
[[ -n "$classes" ]] || fail "no publish_health call sites found; this suite is checking nothing"
while read -r state terminal gate reason_class; do
    [[ -n "$state" ]] || continue
    probe="$test_root/probe-$reason_class-$state"
    mkdir -p "$probe"
    SP_HEALTH_STATE_DIR="$probe" "$publisher" \
        --unit provider-config.service \
        --state "$state" --terminal "$terminal" --gate "$gate" \
        --reason-class "$reason_class" --reason "probe" --ttl-sec 180 \
        >/dev/null 2>&1 \
        || fail "sp-health-publish rejects the call site '$state $terminal $gate $reason_class': it would publish nothing"
    [[ -f "$probe/provider-config.json" ]] \
        || fail "the call site '$state $terminal $gate $reason_class' wrote no record"
done <<< "$classes"
echo "checked $(printf '%s\n' "$classes" | grep -c .) distinct publish_health call sites"

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
