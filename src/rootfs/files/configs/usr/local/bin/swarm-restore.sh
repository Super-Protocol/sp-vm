#!/bin/bash

# Phase A of a sealed restore (SUP-1186): unseal the swarm's secrets into the
# places the rest of the boot already reads them from, and nothing else.
#
# Why a phase of its own, before pki-cert-init and before swarm-db, is the whole
# difficulty of a restore and is worth stating here rather than only in the
# design page:
#
#   * swarm-db needs /etc/swarm/swarm.key BEFORE it starts, because that key
#     encrypts memberlist gossip. Restore the rows first and this node's ring is
#     already running on a freshly generated key while every other node pulls the
#     restored one from the PKI Authority - two keys, no gossip, no swarm.
#   * the node certificate has to be issued from the RESTORED root, and in
#     `restore` mode there is no other node to ask and no root to generate.
#
# So this script writes the swarm key and the chain PEMs, parks everything else
# in tmpfs for phase C (swarm-restore-rows.service, after swarm-db), and only
# then raises the sentinel that lets pki-cert-init proceed. What it must never
# do is leave a partial restore looking like a complete one: the sentinel is
# raised last and means "every file the later phases read is present and
# non-empty", which is a property of the file set and not of an exit code.
#
# Fail closed: without the sentinel, pki-cert-init.sh in `restore` mode
# generates nothing at all. A transient custodian outage self-heals through
# Restart=on-failure on both units; a custodian that is simply gone leaves this
# node visibly blocked, with no new chain anywhere.

set -uo pipefail

readonly config="${SP_SWARM_RESTORE_CONFIG:-/sp/swarm/config.yaml}"
readonly helper="${SP_SWARM_RESTORE_HELPER:-/usr/local/bin/pki-authority/pki_configure_helper.py}"
readonly python_bin="${SP_SWARM_RESTORE_PYTHON:-/usr/bin/python3}"
readonly unseal="${SP_SWARM_RESTORE_UNSEAL:-/usr/local/bin/sp-sealed-backup}"
readonly runtime_dir="${SP_SWARM_RESTORE_RUNTIME_DIR:-/run/swarm-restore}"
readonly swarm_key_file="${SP_SWARM_RESTORE_KEY_FILE:-/etc/swarm/swarm.key}"
readonly certs_dir="${SP_SWARM_RESTORE_CERTS_DIR:-/etc/super/certs/swarm-init}"
readonly network_type_file="${SP_SWARM_RESTORE_NETWORK_TYPE_FILE:-/etc/swarm/swarm-network-type}"

readonly restore_config_file="${runtime_dir}/restore-config.json"
readonly secrets_file="${runtime_dir}/secrets.json"
readonly result_file="${runtime_dir}/result.json"
readonly sentinel="${runtime_dir}/ok"
# Only ever holds the splitter's diagnostics, never a row: stderr is the one
# channel that survives a pipeline, and `fail` has to be able to say what broke.
readonly split_report="${runtime_dir}/split.log"
# The splitter's last line. PIPESTATUS already catches a non-zero exit; this
# catches the other half - a splitter that died mid-write and still left a
# zero status behind it - so the check below means "wrote everything".
readonly ROWS_SPLIT_MARKER="__sp_rows_written__"

# The chain this swarm was built with, as `<id>_cert` / `<id>_key` stems. These
# are the ids of the shipped cert-gen template's CAs, the names
# pki-cert-generator writes, the SwarmSecrets rows 00-initialize-secrets.sh
# stores under a `pki_` prefix, and therefore the files a restore has to put
# back. test_swarm_restore.sh pins all four lists against each other, because
# four hand-maintained copies of one list is three too many to trust.
#
# The list lives HERE and not in the sealed-backup binary on purpose: the row
# naming and the file layout are sp-vm's, defined next to
# 00-initialize-secrets.sh, and a tee-pki binary that knew them would be a
# second place to change them. The binary's half of the contract is the row set
# and nothing else.
readonly -a SWARM_INIT_CERT_STEMS=(
    root_basic
    root_lite
    subroot_device_basic
    subroot_device_lite
    subroot_evidence_basic
    subroot_evidence_lite
)

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [swarm-restore] $*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

# A restore that reruns after a partial one must not read a stale sentinel or a
# stale payload: everything under the runtime directory belongs to this attempt.
rm -f "$sentinel" "$secrets_file" "$result_file" "$restore_config_file" "$split_report"
mkdir -p "$runtime_dir" || fail "cannot create ${runtime_dir}"
chmod 0700 "$runtime_dir" || fail "cannot restrict ${runtime_dir}"
mkdir -p "$certs_dir" || fail "cannot create ${certs_dir}"

# The chain from an earlier attempt belongs to that attempt. Without this, PEMs
# a half-finished attempt left behind could fill the gaps in the completeness
# check below and hand pki-cert-init a chain that is a mixture of two unseals.
#
# Guarded the way 00-initialize-secrets.sh guards its own rm of this directory:
# the path comes from an environment override, so an empty or root value has to
# stop the script rather than widen the glob.
case "$certs_dir" in
    "" | "/" | "/*") fail "unsafe certs directory: '${certs_dir}'" ;;
esac
find "$certs_dir" -maxdepth 1 -type f -name '*.pem' -delete \
    || fail "cannot clear the previous attempt's chain from ${certs_dir}"

# Validated before anything is fetched, so a malformed `restore` section costs a
# console block instead of a half-finished restore. The file carries endpoints
# and key ids, never key material - but it is 0600 anyway, because the list of
# custodians is itself a map of who to attack.
if ! "$python_bin" "$helper" restore-config --config "$config" >"$restore_config_file"; then
    rm -f "$restore_config_file"
    fail "the 'restore' section of ${config} is missing or invalid"
fi
chmod 0600 "$restore_config_file" || fail "cannot restrict ${restore_config_file}"

swarm_id="$("$python_bin" -c "
import json, sys
print(json.load(open(sys.argv[1]))['swarm_id'])" "$restore_config_file")" \
    || fail "cannot read the swarm id back from ${restore_config_file}"

# Read, never defaulted. It is what gates `--allow-unpinned-root` and the dev
# custodian inside the tool, so a restore that assumed `untrusted` because the
# file was unreadable would be a restore that quietly weakened its own checks.
# detect_network_type() refuses the same way, and the image writes this file, so
# an absent one is a broken guest rather than a fresh one.
network_type="$(head -n1 "$network_type_file" 2>/dev/null | tr -d '[:space:]')"
case "$network_type" in
    trusted | untrusted) ;;
    *) fail "network type is '${network_type:-<unset>}' in ${network_type_file}; it must be 'trusted' or 'untrusted' before a payload can be unsealed" ;;
esac

[[ -x "$unseal" ]] || fail "sealed-backup tool not found or not executable: ${unseal}"

log "unsealing swarm '${swarm_id}' with ${unseal} on a ${network_type} network"

# The tool selects the newest payload that verifies, checks its AEAD tag, its
# signature chain and the operator's swarm-id and root pins, unwraps k shares
# through the configured custodians and decrypts in memory. The row set leaves
# it on STDOUT and never through a path argument - that is its reading of R8 -
# so the splitter is piped straight onto it and the plaintext lives only in the
# two processes' memory.
#
# The split is sp-vm's half of the contract: `pki_swarm_key` becomes the file
# swarm-db reads before it starts, `pki_<stem>_cert` / `pki_<stem>_key` become
# the chain PEMs pki-cert-init imports and 00-initialize-secrets.sh reads back,
# and everything else is staged for phase C.
"$unseal" unseal \
    -c "$restore_config_file" \
    --network-type "$network_type" \
    --result-out "$result_file" \
    | "$python_bin" -c '
import json, os, sys

swarm_key_path, certs_dir, secrets_path, marker = sys.argv[1:5]
stems = set(sys.argv[5:])

rows = json.load(sys.stdin)
if not isinstance(rows, list):
    raise SystemExit("the row set is not a JSON array")

values = {}
for row in rows:
    key, value = row["id"], row["value"]
    if not isinstance(key, str) or not isinstance(value, str):
        raise SystemExit(f"restored row {key!r} is not a string pair")
    if key in values:
        raise SystemExit(f"restored row {key!r} appears twice")
    values[key] = value


def write_private(path, content):
    # 0600 from the first byte. Creating at 0644 and chmod-ing afterwards leaves
    # a window, and these are the swarm root keys.
    handle = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(handle, "w", encoding="utf-8") as out:
        out.write(content)


def chain_file(key):
    """`pki_root_basic_cert` -> `root_basic_cert.pem`, for the known stems only."""
    if not key.startswith("pki_"):
        return None
    name = key[len("pki_"):]
    stem, _, part = name.rpartition("_")
    if part in ("cert", "key") and stem in stems:
        return f"{name}.pem"
    return None


staged = {}
for key, value in sorted(values.items()):
    if key == "pki_swarm_key":
        write_private(swarm_key_path, value)
        continue
    name = chain_file(key)
    if name is not None:
        write_private(os.path.join(certs_dir, name), value)
        continue
    staged[key] = value

write_private(secrets_path, json.dumps(staged, sort_keys=True))
print(marker)
' "$swarm_key_file" "$certs_dir" "$secrets_file" "$ROWS_SPLIT_MARKER" "${SWARM_INIT_CERT_STEMS[@]}" \
    >"$split_report" 2>&1
# Copied in ONE assignment: PIPESTATUS is rewritten by the next command, so
# reading it twice reads the status of the first read the second time.
pipe_status=("${PIPESTATUS[@]}")
unseal_status="${pipe_status[0]}"
split_status="${pipe_status[1]}"

if (( unseal_status != 0 )); then
    fail "unsealing swarm '${swarm_id}' failed (exit ${unseal_status}); nothing is generated and no chain is created"
fi
if (( split_status != 0 )) || ! grep -qx "$ROWS_SPLIT_MARKER" "$split_report"; then
    # Reported apart from the unseal: a payload that verified but could not be
    # laid out is a different problem from one that could not be unsealed, and
    # on a -release guest the console is the only place either is visible.
    fail "the restored row set could not be written out: $(tr '\n' ' ' <"$split_report")"
fi

# Everything below is the sentinel's meaning, checked rather than assumed. A
# payload that verified but carries less than a whole chain would otherwise hand
# pki-cert-init a chain it cannot import and phase C rows that are not there.
[[ -s "$swarm_key_file" ]] \
    || fail "the payload carried no 'pki_swarm_key' row, so ${swarm_key_file} was not restored"

missing=()
for stem in "${SWARM_INIT_CERT_STEMS[@]}"; do
    for part in cert key; do
        [[ -s "${certs_dir}/${stem}_${part}.pem" ]] || missing+=("${stem}_${part}.pem")
    done
done
if (( ${#missing[@]} )); then
    fail "the restored chain is incomplete, missing from ${certs_dir}: ${missing[*]}"
fi
chmod 0700 "$certs_dir" || fail "cannot restrict ${certs_dir}"

# Both written 0600 by the splitter itself, so there is nothing to tighten here
# - only to confirm that they exist at all.
[[ -s "$secrets_file" ]] || fail "${secrets_file} was not written"
[[ -s "$result_file" ]] || fail "${result_file} was not written by ${unseal}"

# Last. Before this line a failed restore is indistinguishable from no restore,
# which is exactly what the fail-closed gate in pki-cert-init.sh needs.
: >"$sentinel" || fail "cannot raise the restore sentinel ${sentinel}"

log "swarm '${swarm_id}' unsealed: swarm key, $(( ${#SWARM_INIT_CERT_STEMS[@]} * 2 )) chain PEMs and the remaining rows are staged"
log "pki-cert-init.service issues this node's certificate from the restored root next"
exit 0
