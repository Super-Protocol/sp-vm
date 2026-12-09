#!/usr/bin/env bash

# SUP-988: generate-swarm-db-config.sh renders the memberlist bootstrap list
# that decides which nodes a node's SwarmDB gossips with. A self-assembly
# deployment (docs/09-self-assembly.md) leaves `swarm_db.join_addresses` empty
# and lists the whole deployment in `swarm_db.peers`; rendering only the legacy
# field left every node of such a deployment with an EMPTY bootstrap list, so
# each one formed its own single-node cluster. SwarmDB is a CRDT store with no
# quorum and no leader election, so that partition does not heal itself - and
# nothing says so out loud, because every unit is up and healthy.
#
# This suite pins both halves: the self-assembly list (every peer except this
# node, on the gossip port) and the legacy render, which must stay the file it
# has always been on every swarm in use.
#
# SUP-984 adds a third: the self-assembly list depends on this node's VM-MODE.
# A seed in `init` must bootstrap against NOTHING. swarm-db treats a failed
# initial join as fatal, and on a cluster that does not exist yet no peer is
# listening - the workers cannot start swarm-db until the seed serves them a CA,
# and the seed is what serves it - so a seed handed `peers` minus self exited
# and restarted every 5s, took swarm-services with it (Requires=swarm-db), and
# the deployment never assembled while looking, from outside, like a cluster
# whose nodes were simply slow. The legacy path never hit it because it renders
# an empty list, which swarm-db reads as "first node in cluster".
#
# Unlike the other rootfs suites this one is not also run from src/Dockerfile:
# the script shells out to python3 with pyyaml, and the builder stage has
# neither. The rootfs-tests workflow runs it on every pull request.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
config_dir="$repository_root/src/rootfs/files/configs"
generator="$config_dir/usr/local/bin/generate-swarm-db-config.sh"
helper="$config_dir/pki-service/scripts/pki_configure_helper.py"
fixtures="$script_dir/fixtures/swarm-db-config"

[[ -f "$generator" ]] || { echo "FAIL: $generator is missing" >&2; exit 1; }
[[ -f "$helper" ]] || { echo "FAIL: $helper is missing" >&2; exit 1; }

test_root="$(mktemp -d -t sp-swarm-db-config.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

swarm_key='7f3a9c1d4b2e8a6f5c0d9e8b7a6f5e4d3c2b1a0998877665544332211aabbccd'

# Renders one config and echoes the path of the result. $1 names the case, $2 is
# the swarm config to render from; the swarm key is written unless $3 is "nokey".
# $4 is the vm-mode pki-vm-mode.service would have written - `normal` (a node
# enrolling into an existing swarm) unless a case says otherwise, so every
# assertion below that does not name a mode is asserting the joiner's list.
# "nomode" writes no vm-mode file at all.
render() {
    # ${4-normal} and not ${4:-normal}: a case that deliberately passes an
    # empty vm-mode has to get an empty one, not fall back to the default and
    # quietly assert nothing.
    local name="$1" config="$2" key="${3:-key}" vm_mode="${4-normal}"
    local case_dir="$test_root/$name"
    mkdir -p "$case_dir/data"
    cp "$config" "$case_dir/config.yaml"
    [[ "$key" == "nokey" ]] || printf '%s\n' "$swarm_key" >"$case_dir/swarm.key"
    [[ "$vm_mode" == "nomode" ]] || printf '%s\n' "$vm_mode" >"$case_dir/swarm-vm-mode"

    SP_SWARM_DB_SWARM_CONFIG="$case_dir/config.yaml" \
    SP_SWARM_DB_SWARM_KEY_FILE="$case_dir/swarm.key" \
    SP_SWARM_DB_OUTPUT="$case_dir/swarm-db-config.yaml" \
    SP_SWARM_DB_DATA_DIR="$case_dir/data" \
    SP_SWARM_DB_HELPER="$helper" \
    SP_SWARM_DB_VM_MODE_FILE="$case_dir/swarm-vm-mode" \
        bash "$generator" >"$case_dir/stdout" 2>&1
    printf '%s' "$case_dir"
}

# memberlist.join_addresses as one comma-separated line, so a case can state the
# whole list it expects. Scoped to the block: the file is sorted by key, so the
# next key at the same indent ends it.
join_addresses() {
    sed -n '/^  join_addresses:/,/^  [a-z]/p' "$1/swarm-db-config.yaml" \
        | sed -n 's/^  - //p' | paste -sd, -
}

# --- a self-assembly node gossips with the rest of its deployment -----------

case_dir="$(render self-assembly "$fixtures/self-assembly-config.yaml")" || true
[[ -f "$case_dir/swarm-db-config.yaml" ]] \
    || fail "self-assembly rendered nothing: $(cat "$case_dir/stdout")"
# 10.0.0.11 is this node (swarm_db.advertise_addr) and is not in the list; the
# other two are, on the gossip port rather than the PKI port.
[[ "$(join_addresses "$case_dir")" == "10.0.0.10:7946,10.0.0.12:7946" ]] \
    || fail "self-assembly bootstrap list is '$(join_addresses "$case_dir")'"

# Nothing else in the file moved. The gate decides ONE field; a node whose
# advertise_addr, ports, data dir or encryption changed with it would be a
# second difference nobody asked for.
legacy_dir="$(render legacy-for-diff "$fixtures/legacy-config.yaml")" || true
diff <(sed '/^  join_addresses:/,/^  probe_interval:/d' \
            "$case_dir/swarm-db-config.yaml" | sed "s#$case_dir#__CASE__#g") \
     <(sed '/^  join_addresses:/,/^  probe_interval:/d' \
            "$legacy_dir/swarm-db-config.yaml" | sed "s#$legacy_dir#__CASE__#g") \
    >"$test_root/gate-diff" \
    || fail "the gate changed more than the bootstrap list: $(cat "$test_root/gate-diff")"

# --- the port the config happens to name is not the port gossip uses --------

# `swarm_db.peers` is a deployment-wide list, and a template that wrote it with
# the PKI port, or with no port at all, must still produce gossip addresses.
cat >"$test_root/ports.yaml" <<YAML
swarm_db:
  node_name: swarm-node-2
  advertise_addr: 10.0.0.11:7946
  peers:
    - "10.0.0.10:9443"
    - "10.0.0.11"
    - "10.0.0.12"
pki_authority:
  networkID: swarm-9f1c0c5e
  caDiscovery: peers
YAML
case_dir="$(render peer-ports "$test_root/ports.yaml")" || true
[[ "$(join_addresses "$case_dir")" == "10.0.0.10:7946,10.0.0.12:7946" ]] \
    || fail "peers were not mapped to the gossip port: $(join_addresses "$case_dir")"

# --- IPv6 peers stay re-parseable ------------------------------------------

cat >"$test_root/ipv6.yaml" <<YAML
swarm_db:
  node_name: swarm-node-2
  advertise_addr: "[2001:db8::11]:7946"
  peers:
    - "[2001:db8::10]:7946"
    - "2001:db8::11"
    - "2001:db8::12"
pki_authority:
  networkID: swarm-9f1c0c5e
  caDiscovery: peers
YAML
case_dir="$(render peer-ipv6 "$test_root/ipv6.yaml")" || true
# Quoted by the YAML dumper, which is what makes the brackets survive a reload.
[[ "$(join_addresses "$case_dir")" == "'[2001:db8::10]:7946','[2001:db8::12]:7946'" ]] \
    || fail "IPv6 peers were not bracketed: $(join_addresses "$case_dir")"

# --- a deployment of one is not an error ------------------------------------

# The seed of a one-node deployment has nobody to bootstrap against. An empty
# list is the right answer there, and the node must still come up.
cat >"$test_root/alone.yaml" <<YAML
swarm_db:
  node_name: swarm-node-1
  advertise_addr: 10.0.0.11
  peers:
    - "10.0.0.11:7946"
  seed: true
  bootstrap_before: "2026-12-02T16:35:00Z"
pki_authority:
  networkID: swarm-9f1c0c5e
  caDiscovery: peers
YAML
case_dir="$(render peers-self-only "$test_root/alone.yaml")" || true
grep -q '^  join_addresses: \[\]$' "$case_dir/swarm-db-config.yaml" \
    || fail "a one-node deployment did not render an empty list: $(cat "$case_dir/swarm-db-config.yaml")"

# --- the seed of a fresh deployment bootstraps against nothing (SUP-984) -----

# The same config as the first case, rendered by the node whose vm-mode is
# `init`. Identical `peers`, opposite answer: this node is CREATING the swarm,
# so there is nothing to join, and a non-empty list here is fatal to swarm-db
# and therefore to the whole deployment.
case_dir="$(render seed-init "$fixtures/self-assembly-config.yaml" key init)" || true
[[ -f "$case_dir/swarm-db-config.yaml" ]] \
    || fail "a seed rendered nothing: $(cat "$case_dir/stdout")"
grep -q '^  join_addresses: \[\]$' "$case_dir/swarm-db-config.yaml" \
    || fail "a seed in init mode must join nothing, got '$(join_addresses "$case_dir")'"

# The seed's own reboot is the other half of the rule: by then its peers serve a
# CA, so it resolves `normal` and rejoins the swarm it created rather than
# creating a second one. Same config, same node, mode decides.
case_dir="$(render seed-rebooted "$fixtures/self-assembly-config.yaml" key normal)" || true
[[ "$(join_addresses "$case_dir")" == "10.0.0.10:7946,10.0.0.12:7946" ]] \
    || fail "a rebooted seed must rejoin its peers, got '$(join_addresses "$case_dir")'"

# Everything except the bootstrap list is identical between the two modes: the
# vm-mode decides ONE field, exactly as the caDiscovery gate does.
init_dir="$(render seed-init-for-diff "$fixtures/self-assembly-config.yaml" key init)" || true
diff <(sed '/^  join_addresses:/,/^  probe_interval:/d' \
            "$init_dir/swarm-db-config.yaml" | sed "s#$init_dir#__CASE__#g") \
     <(sed '/^  join_addresses:/,/^  probe_interval:/d' \
            "$case_dir/swarm-db-config.yaml" | sed "s#$case_dir#__CASE__#g") \
    >"$test_root/mode-diff" \
    || fail "the vm-mode changed more than the bootstrap list: $(cat "$test_root/mode-diff")"

# --- an unreadable vm-mode stops swarm-db rather than guessing ---------------

# Guessing either way is worse than not starting: "no peers" on a worker is a
# node that quietly becomes its own cluster (SUP-988), and "peers" on a seed is
# the deadlock above. Ordering makes the file certain to exist on a real node -
# pki-vm-mode.service writes it before swarm-db's ExecStartPre runs - so an
# absent or unexpected word means the image is broken, and it says so.
for mode in nomode "" "nonsense"; do
    label="vm-mode-$(printf '%s' "${mode:-empty}" | tr -cd '[:alnum:]')"
    case_dir="$(render "$label" "$fixtures/self-assembly-config.yaml" key "$mode")"
    [[ ! -f "$case_dir/swarm-db-config.yaml" ]] \
        || fail "vm-mode '$mode' still rendered a config: $(cat "$case_dir/swarm-db-config.yaml")"
    grep -q 'ERROR' "$case_dir/stdout" \
        || fail "vm-mode '$mode' failed without saying why: $(cat "$case_dir/stdout")"
done

# --- a config the gate cannot read stops swarm-db rather than isolating it ---

# Rendering an empty bootstrap list instead would start a node that silently
# becomes its own cluster - the exact fault this suite exists for. Both cases
# below are rejected by pki_configure_helper.py, and the generator must carry
# that refusal through instead of falling back.
for broken in 'caDiscovery: peerz' 'caDiscovery: peers'; do
    cat >"$test_root/broken.yaml" <<YAML
swarm_db:
  node_name: swarm-node-2
  advertise_addr: 10.0.0.11
pki_authority:
  networkID: swarm-9f1c0c5e
  ${broken}
YAML
    case_dir="$(render "broken-$(printf '%s' "$broken" | tr -cd '[:alnum:]')" \
        "$test_root/broken.yaml")"
    [[ ! -f "$case_dir/swarm-db-config.yaml" ]] \
        || fail "'$broken' still rendered a config: $(cat "$case_dir/swarm-db-config.yaml")"
    grep -q 'ERROR' "$case_dir/stdout" \
        || fail "'$broken' failed without saying why: $(cat "$case_dir/stdout")"
done

# --- the legacy render is the file it has always been -----------------------

# fixtures/swarm-db-config/legacy-rendered.yaml is a recording of this script's
# output from before SUP-988 (see that directory's README). Every swarm in use
# boots from this path; a diff here is a change to all of them.
case_dir="$(render legacy "$fixtures/legacy-config.yaml")" || true
[[ -f "$case_dir/swarm-db-config.yaml" ]] \
    || fail "the legacy config rendered nothing: $(cat "$case_dir/stdout")"
diff "$fixtures/legacy-rendered.yaml" \
     <(sed "s#$case_dir/data#__DATA_DIR__#" "$case_dir/swarm-db-config.yaml") \
    || fail "the legacy render changed"

# A legacy config with no peer fields at all - a bootstrap node - renders the
# same empty list it always did, and the absent `caDiscovery` key is what keeps
# `swarm_db.peers` from being read even when some template left one behind.
cat >"$test_root/bootstrap.yaml" <<YAML
swarm_db:
  node_name: swarm-node-1
  advertise_addr: 10.0.0.11
  join_addresses: []
  peers:
    - "10.0.0.10:7946"
    - "10.0.0.12:7946"
pki_authority:
  networkID: swarm
YAML
case_dir="$(render legacy-bootstrap "$test_root/bootstrap.yaml")" || true
grep -q '^  join_addresses: \[\]$' "$case_dir/swarm-db-config.yaml" \
    || fail "a stray peers list reached a legacy node: $(cat "$case_dir/swarm-db-config.yaml")"

# A legacy node never reads the vm-mode at all: the file does not exist on this
# path on most of the fleet, and a render that needed it would break every swarm
# in use. Same fixture as the recorded render above, with no vm-mode file.
case_dir="$(render legacy-nomode "$fixtures/legacy-config.yaml" key nomode)" || true
[[ -f "$case_dir/swarm-db-config.yaml" ]] \
    || fail "a legacy config needed a vm-mode file: $(cat "$case_dir/stdout")"
diff "$fixtures/legacy-rendered.yaml" \
     <(sed "s#$case_dir/data#__DATA_DIR__#" "$case_dir/swarm-db-config.yaml") \
    || fail "the legacy render changed when no vm-mode file was present"

# The swarm key is still the one optional block in the file.
case_dir="$(render legacy-nokey "$fixtures/legacy-config.yaml" nokey)" || true
! grep -q 'encryption' "$case_dir/swarm-db-config.yaml" \
    || fail "a missing swarm key still rendered an encryption block"
grep -q 'memberlist encryption is disabled' "$case_dir/stdout" \
    || fail "a missing swarm key was not reported"

echo "PASS: $(basename "${BASH_SOURCE[0]}")"
