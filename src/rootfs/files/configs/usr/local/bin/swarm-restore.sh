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

readonly restore_config_file="${runtime_dir}/restore-config.json"
readonly secrets_file="${runtime_dir}/secrets.json"
readonly result_file="${runtime_dir}/result.json"
readonly sentinel="${runtime_dir}/ok"

# The chain this swarm was built with, as `<id>_cert` / `<id>_key` stems. These
# are the ids of the shipped cert-gen template's CAs, the names
# pki-cert-generator writes, the SwarmSecrets rows 00-initialize-secrets.sh
# stores under a `pki_` prefix, and therefore the files a restore has to put
# back. test_swarm_restore.sh pins all four lists against each other, because
# four hand-maintained copies of one list is three too many to trust.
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
rm -f "$sentinel" "$secrets_file" "$result_file" "$restore_config_file"
mkdir -p "$runtime_dir" || fail "cannot create ${runtime_dir}"
chmod 0700 "$runtime_dir" || fail "cannot restrict ${runtime_dir}"
mkdir -p "$certs_dir" || fail "cannot create ${certs_dir}"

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

[[ -x "$unseal" ]] || fail "sealed-backup tool not found or not executable: ${unseal}"

log "unsealing swarm '${swarm_id}' with ${unseal}"

# The tool verifies the payload's AEAD tag, its signature chain and the
# operator's swarm-id and root pins, unwraps k shares through the configured
# custodians with this node's attestation evidence, and decrypts in memory. It
# writes the swarm key and the chain PEMs where the boot path expects them, and
# every other restored row into tmpfs for phase C. Plaintext never reaches the
# state disk: /etc and /run are both tmpfs on a booted guest, and the state disk
# is reformatted on every boot anyway.
if ! "$unseal" unseal \
    --restore-config "$restore_config_file" \
    --swarm-key-out "$swarm_key_file" \
    --certs-out "$certs_dir" \
    --secrets-out "$secrets_file" \
    --result-out "$result_file"; then
    fail "unsealing swarm '${swarm_id}' failed; nothing is generated and no chain is created"
fi

# Everything below is the sentinel's meaning, checked rather than assumed. A
# tool that exits 0 having written half the chain would otherwise hand
# pki-cert-init a chain it cannot import and phase C rows that are not there.
[[ -s "$swarm_key_file" ]] || fail "${swarm_key_file} was not restored"
chmod 0600 "$swarm_key_file" || fail "cannot restrict ${swarm_key_file}"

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
chmod 0600 "${certs_dir}"/*_key.pem || fail "cannot restrict the restored private keys"

[[ -s "$secrets_file" ]] || fail "${secrets_file} was not written"
chmod 0600 "$secrets_file" || fail "cannot restrict ${secrets_file}"
[[ -s "$result_file" ]] || fail "${result_file} was not written"

# Last. Before this line a failed restore is indistinguishable from no restore,
# which is exactly what the fail-closed gate in pki-cert-init.sh needs.
: >"$sentinel" || fail "cannot raise the restore sentinel ${sentinel}"

log "swarm '${swarm_id}' unsealed: swarm key, $(( ${#SWARM_INIT_CERT_STEMS[@]} * 2 )) chain PEMs and the remaining rows are staged"
log "pki-cert-init.service issues this node's certificate from the restored root next"
exit 0
