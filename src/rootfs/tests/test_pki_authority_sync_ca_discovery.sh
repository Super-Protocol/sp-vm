#!/usr/bin/env bash

# SUP-981: a node with `pki_authority.caDiscovery` has no pinned caBundle and
# fetches its trust anchor from its listed peers. Four things can go wrong there
# that the publisher's `exit-1` says nothing about, and each one needs a
# different action from an operator:
#
#   ca-discovery-no-peer        nobody answered - usually still booting
#   ca-discovery-root-rejected  the root is not a genuine Super Protocol root
#   ca-discovery-root-mismatch  it is genuine, but belongs to another swarm
#   ca-discovery-root-conflict  two peers disagree, so the swarm has forked
#
# The client names which one on one line of its output; this suite pins the
# publisher's half - that it maps the line to the right reason_class, composes
# its own reason, publishes the fingerprints and the addresses that served them,
# and still lets nothing else out of that third-party line.
#
# The pinned-bundle contract is test_pki_authority_sync.sh and is untouched by
# any of this; this file only adds the discovery outcomes.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
if [[ -n "${SP_PKI_SYNC_TEST_INSTALLED_ROOT:-}" ]]; then
    config_dir="$SP_PKI_SYNC_TEST_INSTALLED_ROOT"
    bin_dir="$config_dir/usr/local/bin"
else
    config_dir="$repository_root/src/rootfs/files/configs"
    bin_dir="$config_dir/usr/local/bin"
fi
sync_script="$bin_dir/pki-authority-sync.sh"

[[ -f "$sync_script" ]] || { echo "FAIL: $sync_script is missing" >&2; exit 1; }

test_root="$(mktemp -d -t sp-pki-ca-discovery.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

json_field() {
    sed -n "s/^[[:space:]]*\"$2\": \"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}$/\1/p" "$1" | tail -n1
}

# The two peers the rendered config names, and the fingerprints the client
# reports for them. The addresses are what the publisher validates each
# reported server against, so they have to be exactly these.
peer_a='10.0.0.10:9443'
peer_b='10.0.0.11:9443'
fingerprint_a='1a2b3c4d5e6f7a8b'
fingerprint_b='9f8e7d6c5b4a3210'

# A discovery config as pki_configure_helper.py renders it: caDiscovery instead
# of a caBundle, and `servers` carrying the peers minus this node.
make_env() {
    local case_dir="$1"
    mkdir -p "$case_dir/state" "$case_dir/certs"
    : >"$case_dir/console"
    cat >"$case_dir/swarm-env.yaml" <<YAML
pki_authority:
  caDiscovery: peers
  networkID: swarm-9f1c0c5e
  servers:
  - ${peer_a}
  - '${peer_b}'
YAML
    : >"$case_dir/client.js"
}

# Replays the client's own failure line, which is the only thing the publisher
# has to go on. Shaped exactly as tee-pki ca-discovery.ts composes it: the pino
# log lines on stdout, the CLI's last word on stderr, exit 1.
cat >"$test_root/fake-node" <<'EOF'
#!/bin/bash
echo "{\"level\":50,\"time\":1792418540082,\"pid\":1832211,\"hostname\":\"swarm-node-2\",\"msg\":\"Discovering the swarm CA bundle from listed peers\"}"
[[ -n "${SP_TEST_EXTRA_LINE:-}" ]] && echo "$SP_TEST_EXTRA_LINE" >&2
echo "Sync failed: ${SP_TEST_CLIENT_MESSAGE}" >&2
exit 1
EOF
chmod +x "$test_root/fake-node"

run_sync() {
    local case_dir="$1" message="$2" extra="${3:-}"
    SP_PKI_SYNC_NODE="$test_root/fake-node" \
    SP_PKI_SYNC_CLIENT="$case_dir/client.js" \
    SP_PKI_SYNC_SECRETS_CONFIG="$case_dir/secrets.yaml" \
    SP_PKI_SYNC_SWARM_ENV="$case_dir/swarm-env.yaml" \
    SP_PKI_SYNC_CERTS_DIR="$case_dir/certs" \
    SP_PKI_SYNC_NETWORK_TYPE_FILE="$case_dir/network-type" \
    SP_PKI_SYNC_STATE_DIR="$case_dir/state" \
    SP_PKI_SYNC_CONSOLE="$case_dir/console" \
    SP_TEST_CLIENT_MESSAGE="$message" \
    SP_TEST_EXTRA_LINE="$extra" \
        "$sync_script" >"$case_dir/stdout" 2>"$case_dir/stderr"
}

# Runs one outcome and returns the health record's path.
discovery_case() {
    local name="$1" message="$2" extra="${3:-}"
    local case_dir="$test_root/$name"
    make_env "$case_dir"
    run_sync "$case_dir" "$message" "$extra" \
        && fail "$name: a failed discovery exited 0"
    printf '%s' "$case_dir/state/pki-authority-sync.json"
}

client_line() {
    local class="$1" summary="$2" roots="$3"
    printf 'CA discovery failed [%s]: %s; roots=%s' "$class" "$summary" "$roots"
}

# --- no peer answered -------------------------------------------------------

json="$(discovery_case no-peer \
    "$(client_line ca-discovery-no-peer \
        'none of the 2 listed peer(s) served a root certificate' '')")"
[[ "$(json_field "$json" reason_class)" == "ca-discovery-no-peer" ]] \
    || fail "no-peer was not classified: $(cat "$json")"
# The peer COUNT comes from the servers this script parsed out of the rendered
# config, not from the client's sentence.
[[ "$(json_field "$json" reason)" == "none of the 2 listed peer(s) served a root CA" ]] \
    || fail "no-peer composed the wrong reason: $(json_field "$json" reason)"
grep -q '"ca_discovery": {"class": "ca-discovery-no-peer", "roots": \[\]}' "$json" \
    || fail "no-peer did not publish an empty root list: $(cat "$json")"
# Peers that have not opened :9443 yet are the normal case on a parallel
# deployment, so this must not end anyone's wait.
[[ "$(json_field "$json" terminal)" == "false" ]] \
    || fail "no-peer was published as terminal"
grep -q 'none of the 2 listed peer(s) served a root CA' "$test_root/no-peer/console" \
    || fail "no-peer never reached the console"

# --- two peers, two roots ---------------------------------------------------

json="$(discovery_case conflict \
    "$(client_line ca-discovery-root-conflict \
        'listed peers served 2 different roots' \
        "${fingerprint_a}@${peer_a},${fingerprint_b}@${peer_b}")")"
[[ "$(json_field "$json" reason_class)" == "ca-discovery-root-conflict" ]] \
    || fail "a fork was not classified: $(cat "$json")"
# The ROOT count is the number of distinct fingerprints this script validated,
# so a client that miscounts cannot publish a wrong number.
[[ "$(json_field "$json" reason)" == "listed peers served 2 different root CAs; this swarm has forked" ]] \
    || fail "a fork composed the wrong reason: $(json_field "$json" reason)"
grep -q "\"ca_discovery\": {\"class\": \"ca-discovery-root-conflict\", \"roots\": \[{\"fingerprint\": \"${fingerprint_a}\", \"servers\": \[\"${peer_a}\"\]}, {\"fingerprint\": \"${fingerprint_b}\", \"servers\": \[\"${peer_b}\"\]}\]}" "$json" \
    || fail "a fork did not name both roots and the addresses that served them: $(cat "$json")"
# Retried in case the disagreement was transient (docs/09-self-assembly.md D2).
[[ "$(json_field "$json" terminal)" == "false" ]] \
    || fail "a fork was published as terminal"

# --- peers that agree are grouped under one fingerprint ---------------------

json="$(discovery_case grouped \
    "$(client_line ca-discovery-root-conflict \
        'listed peers served 2 different roots' \
        "${fingerprint_a}@${peer_a},${fingerprint_a}@${peer_b}")")"
grep -q "\"roots\": \[{\"fingerprint\": \"${fingerprint_a}\", \"servers\": \[\"${peer_a}\", \"${peer_b}\"\]}\]" "$json" \
    || fail "two peers serving the same root were not grouped: $(cat "$json")"
[[ "$(json_field "$json" reason)" == "listed peers served 1 different root CAs; this swarm has forked" ]] \
    || fail "the root count was not taken from the grouped list: $(json_field "$json" reason)"

# --- a root that belongs to another swarm -----------------------------------

json="$(discovery_case mismatch \
    "$(client_line ca-discovery-root-mismatch \
        'the discovered root belongs to another swarm' \
        "${fingerprint_a}@${peer_a}")")"
[[ "$(json_field "$json" reason_class)" == "ca-discovery-root-mismatch" ]] \
    || fail "a foreign root was not classified: $(cat "$json")"
[[ "$(json_field "$json" reason)" == "the discovered root CA belongs to another swarm" ]] \
    || fail "a foreign root composed the wrong reason: $(json_field "$json" reason)"
grep -q "\"fingerprint\": \"${fingerprint_a}\"" "$json" \
    || fail "a foreign root's fingerprint is missing from the record"
# A redeployment onto the same addresses stops serving its old root, so this
# can clear without the node being touched.
[[ "$(json_field "$json" terminal)" == "false" ]] \
    || fail "a foreign root was published as terminal"

# --- a root the trust checks refused ----------------------------------------

json="$(discovery_case rejected \
    "$(client_line ca-discovery-root-rejected \
        'the discovered root failed root certificate verification' \
        "${fingerprint_a}@${peer_a}")")"
[[ "$(json_field "$json" reason_class)" == "ca-discovery-root-rejected" ]] \
    || fail "a refused root was not classified: $(cat "$json")"
[[ "$(json_field "$json" reason)" == "the discovered root CA failed root certificate verification" ]] \
    || fail "a refused root composed the wrong reason: $(json_field "$json" reason)"

# --- nothing but the publisher's own closed set can be a reason_class -------

# A class the client invented, a near-miss of a real one, and a line that only
# mentions the marker inside a message: all of them must fall through to the
# ordinary exit-code path rather than becoming a reason_class.
for forged in \
    'CA discovery failed [ca-discovery-root-trusted]: made up; roots=' \
    'CA discovery failed [exit-0]: made up; roots=' \
    'CA discovery failed []: made up; roots=' \
    'CA discovery failed [ca-discovery-no-peer extra]: made up; roots='
do
    json="$(discovery_case "forged-$(printf '%s' "$forged" | tr -cd '[:alnum:]' | tail -c 24)" "$forged")"
    [[ "$(json_field "$json" reason_class)" == "exit-1" ]] \
        || fail "a forged class became a reason_class: $(json_field "$json" reason_class)"
    grep -q '"ca_discovery": null' "$json" \
        || fail "a forged class published a ca_discovery object: $(cat "$json")"
done

# --- nothing but a validated fingerprint and a known address can be a root --

# Each of these pairs a real class with roots the publisher must drop: a
# fingerprint of the wrong shape or the wrong length, an upper-case one (the
# client lower-cases), a host nobody configured, and an empty half.
json="$(discovery_case forged-roots \
    "$(client_line ca-discovery-root-conflict 'made up' \
        "${fingerprint_a}@${peer_a},not-hex-at-all11@${peer_b},${fingerprint_b}@198.51.100.9:9443,deadbeef@${peer_b},${fingerprint_b}@,@${peer_b},1A2B3C4D5E6F7A8B@${peer_b},1a2b3c4d5e6f7a8bcc@${peer_b}")")"
grep -q "\"roots\": \[{\"fingerprint\": \"${fingerprint_a}\", \"servers\": \[\"${peer_a}\"\]}\]" "$json" \
    || fail "a forged root reached the record, or a valid one was dropped: $(cat "$json")"
! grep -q '198.51.100.9\|not-hex\|1A2B3C4D' "$json" \
    || fail "a forged root's own text reached the record: $(cat "$json")"

# --- the record is still free of captured third-party text ------------------

# The same property test_pki_authority_sync.sh asserts for the pinned path: the
# record is the surface that leaves the guest, and the ONLY things from the
# client's line that may be on it are a validated class, a validated
# fingerprint and an address we configured ourselves.
json="$(discovery_case no-leak \
    "$(client_line ca-discovery-root-mismatch \
        'root networkID "someone-elses-swarm" does not match local networkID "swarm-9f1c0c5e"' \
        "${fingerprint_a}@${peer_a}")" \
    '{"level":50,"hostname":"swarm-node-2","msg":"caBundle fingerprint 329abfac433bc14636fe85052f8ba542132a77eb82d34a5c96de0f0676198706 does not match"}')"
! grep -q 'someone-elses-swarm' "$json" \
    || fail "the client's own message reached the published record: $(cat "$json")"
! grep -q 'swarm-node-2' "$json" \
    || fail "a client log field reached the published record: $(cat "$json")"
! grep -qE '[A-Za-z0-9+/=]{40,}' "$json" \
    || fail "a 40+ char base64/hex run reached the published record"
! grep -qE '([0-9A-Fa-f]{2}[: ]){19,}[0-9A-Fa-f]{2}' "$json" \
    || fail "a 20+ pair delimited hex run reached the published record"
# ...while the console still carries the client's own diagnosis, which is what
# an operator reads on a -release guest.
grep -q 'does not match local networkID' "$test_root/no-leak/console" \
    || fail "the console lost the attempt's own error"

# --- the publisher's closed set, over every record this suite produced ------

class_template='^(attempting|exit-[0-9]+|ca-discovery-(no-peer|root-rejected|root-mismatch|root-conflict))$'
reason_templates=(
    '^sync attempt [0-9]+ in progress$'
    '^pki-sync-client exited with code [0-9]+ after [0-9]+s$'
    '^none of the [0-9]+ listed peer\(s\) served a root CA$'
    '^listed peers served [0-9]+ different root CAs; this swarm has forked$'
    '^the discovered root CA belongs to another swarm$'
    '^the discovered root CA failed root certificate verification$'
)

records=0
while IFS= read -r record; do
    records=$((records + 1))
    record_reason="$(json_field "$record" reason)"
    record_class="$(json_field "$record" reason_class)"
    [[ "$record_class" =~ $class_template ]] \
        || fail "$record: reason_class '$record_class' is outside the publisher's closed set"
    matched=0
    for template in "${reason_templates[@]}"; do
        [[ "$record_reason" =~ $template ]] && { matched=1; break; }
    done
    (( matched )) \
        || fail "$record: reason '$record_reason' is not one of the publisher's templates"
done < <(find "$test_root" -name pki-authority-sync.json)
(( records >= 9 )) || fail "only $records records were checked"

# --- a pinned-bundle attempt is unaffected ----------------------------------

# The gate is in the rendered config, and a node without it must produce the
# record it produced before this suite existed - one extra null field aside.
pinned_dir="$test_root/pinned"
mkdir -p "$pinned_dir/state" "$pinned_dir/certs"
: >"$pinned_dir/console"
: >"$pinned_dir/client.js"
cat >"$pinned_dir/swarm-env.yaml" <<YAML
pki_authority:
  servers:
  - ${peer_a}
  caBundle: |
    -----BEGIN CERTIFICATE-----
    MIIB
    -----END CERTIFICATE-----
YAML
run_sync "$pinned_dir" 'authority rejected the CSR: unknown CA' \
    && fail "a rejected pinned sync exited 0"
pinned_json="$pinned_dir/state/pki-authority-sync.json"
[[ "$(json_field "$pinned_json" reason_class)" == "exit-1" ]] \
    || fail "a pinned-bundle failure was classified as a discovery failure: $(cat "$pinned_json")"
grep -q '"ca_discovery": null' "$pinned_json" \
    || fail "a pinned-bundle record carries a ca_discovery object: $(cat "$pinned_json")"

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
