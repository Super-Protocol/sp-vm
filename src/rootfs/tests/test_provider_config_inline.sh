#!/usr/bin/env bash

# The inline userData descriptor the one-click ARM template uses
# (scripts/azure/template, docs/09-self-assembly.md D7). Unlike the archive
# shape, there is nothing to fetch and nothing to expire — which is the whole
# point — so what is left to get wrong is the decoding: a config written
# truncated, or a path that escapes /sp. Both end as a node that boots blank or
# a rootfs someone with write access to userData can overwrite, and neither is
# visible from outside the VM.
#
# The archive shape is covered by test_provider_config_archive.sh; this suite
# also asserts that adding the inline shape did not disturb it.

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
if [[ -n "${SP_PROVIDER_CONFIG_TEST_INSTALLED_ROOT:-}" ]]; then
    under_test="$SP_PROVIDER_CONFIG_TEST_INSTALLED_ROOT/usr/local/bin/provider-config.sh"
else
    under_test="$repository_root/src/rootfs/files/configs/usr/local/bin/provider-config.sh"
fi
[[ -x "$under_test" || -r "$under_test" ]] || { echo "FAIL: not found: $under_test" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq is not installed" >&2; exit 0; }

test_root="$(mktemp -d -t sp-provider-config-inline.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

AZURE_CHASSIS_ASSET_TAG="7783-7084-3265-9085-8269-3286-77"

# A curl stub that answers IMDS with whatever descriptor the case supplies and
# refuses every other request: an inline descriptor must need no network at all,
# so a case that reaches for one fails here rather than silently working.
make_curl_stub() {
    local bin_dir="$1"
    mkdir -p "$bin_dir"
    cat > "$bin_dir/curl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
url=""
for arg in "$@"; do
    case "$arg" in
        http://*|https://*) url="$arg" ;;
    esac
done
case "$url" in
    *userData*) printf '%s' "$SP_TEST_USER_DATA"; exit 0 ;;
esac
exit 1
STUB
    chmod +x "$bin_dir/curl"
}

# One run of provider-config.sh with /sp, DMI and curl all faked.
run_case() {
    local name="$1" descriptor="$2" sp_dir="$3" log_file="$4"
    local case_root="$test_root/$name"
    mkdir -p "$case_root/dmi" "$case_root/bin"
    printf '%s\n' "$AZURE_CHASSIS_ASSET_TAG" > "$case_root/dmi/chassis_asset_tag"
    printf 'Microsoft Corporation\n' > "$case_root/dmi/sys_vendor"
    make_curl_stub "$case_root/bin"
    # On a node this script runs as root; the test does not, and chown is not
    # what is under test here.
    printf '#!/usr/bin/env bash\nexit 0\n' > "$case_root/bin/chown"
    chmod +x "$case_root/bin/chown"

    set +e
    PATH="$case_root/bin:$PATH" \
    SP_TEST_USER_DATA="$(printf '%s' "$descriptor" | base64 -w0)" \
    SP_PROVIDER_CONFIG_SP_DIR="$sp_dir" \
    SP_PROVIDER_CONFIG_PASSWD_FILE="$case_root/passwd-s3fs" \
    SP_PROVIDER_CONFIG_DMI_DIR="$case_root/dmi" \
    SP_PROVIDER_CONFIG_STAGE_ROOT="$case_root" \
        bash "$under_test" start >"$log_file" 2>&1
    local status=$?
    set -e
    return "$status"
}

# The shape main.bicep renders: one base64 value per path relative to /sp.
inline_descriptor() {
    local config_b64="$1"
    printf '{"provider_config":{"inline":{"swarm/config.yaml":"%s"}}}' "$config_b64"
}

### 1. The config in userData lands in /sp, byte for byte ######################
#
# Byte for byte matters more than it looks: the YAML travels base64 inside JSON
# inside base64, and a config whose `peers` list lost its indentation is a node
# that forms a swarm of one (SUP-988).

config_yaml="$test_root/config.yaml"
cat > "$config_yaml" <<'YAML'
tags:
  services: "v0.0.0-storage-tariffs-xn-r5"

pki_authority:
  networkID: "30efc648-a949-5d24-afd3-4ddef460611b"
  caDiscovery: peers

swarm_db:
  node_name: "super-swarm-node-1"
  advertise_addr: "20.1.2.3"
  peers:
    - "20.1.2.3:7946"
    - "20.1.2.4:7946"
    - "20.1.2.5:7946"
  seed: true
  bootstrap_before: "2026-12-05T03:34:20Z"

global_id: "1713ee1378f959c2"
base_domain: "example.com"
swarm_domain: "app.1713ee1378f959c2.example.com"
pki_domain: "ca.1713ee1378f959c2.example.com"
YAML

sp_dir="$test_root/sp-inline"
log="$test_root/log-inline"
run_case inline "$(inline_descriptor "$(base64 -w0 <"$config_yaml")")" "$sp_dir" "$log" \
    || fail "an inline descriptor must succeed without any network, got: $(cat "$log")"
[[ -f "$sp_dir/swarm/config.yaml" ]] \
    || fail "swarm/config.yaml must land in ${sp_dir} (the path is relative to /sp)"
cmp -s "$config_yaml" "$sp_dir/swarm/config.yaml" \
    || fail "the installed config differs from the one in userData: $(diff "$config_yaml" "$sp_dir/swarm/config.yaml" || true)"
[[ "$(stat -c '%a' "$sp_dir/swarm/config.yaml")" == "644" ]] \
    || fail "an inline file must get the same mode as one from the archive (0644)"

### 2. Several files, including a nested one ###################################

sp_dir="$test_root/sp-multi"
log="$test_root/log-multi"
descriptor="$(jq -nc --arg c "$(base64 -w0 <"$config_yaml")" --arg k "$(printf 'ssh-ed25519 AAAA test\n' | base64 -w0)" \
    '{provider_config:{inline:{"swarm/config.yaml":$c,"authorized_keys":$k}}}')"
run_case multi "$descriptor" "$sp_dir" "$log" \
    || fail "an inline descriptor with several files must succeed, got: $(cat "$log")"
[[ -f "$sp_dir/swarm/config.yaml" ]] || fail "the nested path must be created"
[[ "$(stat -c '%a' "$sp_dir/authorized_keys")" == "400" ]] \
    || fail "authorized_keys must still be 0400 for sshd StrictModes"

### 3. A path that escapes /sp is refused, and nothing is written ##############

for escape in '../etc/passwd' 'swarm/../../etc/passwd' '/etc/passwd' ''; do
    sp_dir="$test_root/sp-escape-$(printf '%s' "$escape" | tr -c 'a-zA-Z0-9' '_')"
    log="$test_root/log-escape-$(printf '%s' "$escape" | tr -c 'a-zA-Z0-9' '_')"
    descriptor="$(jq -nc --arg p "$escape" --arg c "$(base64 -w0 <"$config_yaml")" \
        '{provider_config:{inline:{($p):$c}}}')"
    if run_case "escape_$(printf '%s' "$escape" | tr -c 'a-zA-Z0-9' '_')" "$descriptor" "$sp_dir" "$log"; then
        fail "the inline path '${escape}' must be refused"
    fi
    grep -qi 'refusing inline provider_config path' "$log" \
        || fail "refusing '${escape}' must say so, got: $(cat "$log")"
    [[ -z "$(ls -A "$sp_dir" 2>/dev/null)" ]] \
        || fail "nothing may be written to ${sp_dir} when a path is refused"
done

### 4. Content that is not base64 is fatal, not a truncated config #############

sp_dir="$test_root/sp-badb64"
log="$test_root/log-badb64"
run_case badb64 '{"provider_config":{"inline":{"swarm/config.yaml":"this is not base64 !!!"}}}' "$sp_dir" "$log" \
    && fail "a non-base64 inline value must make provider-config.sh exit non-zero"
grep -q 'not valid base64' "$log" \
    || fail "the failure must name the cause, got: $(cat "$log")"
[[ -z "$(ls -A "$sp_dir" 2>/dev/null)" ]] \
    || fail "a config that failed to decode must leave ${sp_dir} empty"

### 5. An empty inline map is a blank node, and says so #######################

log="$test_root/log-empty"
run_case empty '{"provider_config":{"inline":{}}}' "$test_root/sp-empty" "$log" \
    && fail "an empty inline map must make provider-config.sh exit non-zero"
grep -q 'inline provider_config descriptor is empty' "$log" \
    || fail "an empty inline map must be reported, got: $(cat "$log")"

### 6. A descriptor in neither shape names both ###############################

log="$test_root/log-neither"
run_case neither '{"provider_config":{"something_else":true}}' "$test_root/sp-neither" "$log" \
    && fail "an unrecognised descriptor must make provider-config.sh exit non-zero"
grep -q 'inline' "$log" || fail "the error must name the inline shape, got: $(cat "$log")"
grep -q 'url' "$log" || fail "the error must name the archive shape, got: $(cat "$log")"

### 7. A populated /sp still short-circuits, with no network ###################

sp_dir="$test_root/sp-inline"
log="$test_root/log-idempotent"
run_case idempotent '{"provider_config":{"inline":{}}}' "$sp_dir" "$log" \
    || fail "a populated ${sp_dir} must short-circuit before the descriptor is read"
grep -q 'nothing to do' "$log" \
    || fail "the short-circuit must be logged, got: $(cat "$log")"

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
