#!/bin/bash

# Phase C of a sealed restore (SUP-1186): write the restored rows into
# SwarmSecrets, record what happened, and destroy the staged plaintext.
#
# This runs after swarm-db.service and before swarm-services.service, which is
# the only window where it can run at all: the rows need a database, and
# 00-initialize-secrets.sh - the first launcher swarm-services runs - must find
# them already there so it generates nothing. Phase A could not write them (no
# database yet) and swarm-services would be too late.
#
# Every write goes through `swarm-cli.py create`, which is
# insert_keyed_value_if_absent: it reads the row first and keeps whatever the
# swarm already holds. That is what makes a restore idempotent and what makes
# "a restore into a swarm that already has secrets changes nothing" true in the
# CLI rather than in this script's control flow (SUP-700).

set -uo pipefail

readonly config="${SP_SWARM_RESTORE_ROWS_CONFIG:-/sp/swarm/config.yaml}"
readonly python_bin="${SP_SWARM_RESTORE_ROWS_PYTHON:-/usr/bin/python3}"
readonly swarm_cli="${SP_SWARM_RESTORE_ROWS_CLI:-/etc/swarm-service-launchers/swarm-cli.py}"
readonly runtime_dir="${SP_SWARM_RESTORE_ROWS_RUNTIME_DIR:-/run/swarm-restore}"

readonly secrets_file="${runtime_dir}/secrets.json"
readonly result_file="${runtime_dir}/result.json"
readonly sentinel="${runtime_dir}/ok"

export DB_HOST="${DB_HOST:-127.0.0.1}"
export DB_PORT="${DB_PORT:-3306}"
export DB_USER="${DB_USER:-root}"
export DB_NAME="${DB_NAME:-swarmdb}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [swarm-restore-rows] $*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

# The same gate pki-cert-init.sh reads. Reaching this unit without it means
# phase A did not finish, and writing a partial row set into a fresh SwarmDB
# would leave the swarm with some restored secrets and some generated ones -
# the one outcome worse than not restoring at all.
[[ -f "$sentinel" ]] || fail "${sentinel} is absent: phase A did not complete, refusing to write any row"
[[ -s "$secrets_file" ]] || fail "${secrets_file} is absent or empty"

node_name="$("$python_bin" -c "
import sys, yaml
config = yaml.safe_load(open(sys.argv[1])) or {}
swarm_db = config.get('swarm_db') or {}
print((swarm_db.get('node_name') or '').strip())" "$config" 2>/dev/null || true)"
[[ -n "$node_name" ]] || node_name="$(hostname)"

# `shred` over tmpfs does not overwrite anything a cold-boot attacker could
# recover - there is no stable backing store to overwrite - so the unlink is
# what actually matters, and it runs however this script exits. Shredding first
# is still worth the call: it truncates the file so the pages are released even
# if an unlink is somehow refused.
destroy_staged_plaintext() {
    [[ -e "$secrets_file" ]] || return 0
    shred --remove --zero "$secrets_file" 2>/dev/null || rm -f "$secrets_file"
    if [[ -e "$secrets_file" ]]; then
        log "WARNING: ${secrets_file} still exists after shred; it holds restored secrets in plaintext"
    else
        log "staged plaintext destroyed: ${secrets_file}"
    fi
}
trap destroy_staged_plaintext EXIT

# One `id<TAB>value` line per row, NUL-free by construction because every value
# in a sealed payload is text (PEMs, tokens, hex). Read into bash rather than
# looped in python so each write is a separate swarm-cli invocation with its own
# transaction, which is what keeps one bad row from rolling back the rest.
#
# The reader ends with a marker line, and this script refuses to write anything
# unless it arrives. `mapfile < <(cmd)` reports MAPFILE's status and not the
# command's, so a reader that died halfway - after emitting some rows - would
# otherwise look like a short but complete row set, and a partial restore is the
# one outcome worse than no restore. Reading through a process substitution
# rather than a temporary file keeps the plaintext off any second path.
readonly ROWS_COMPLETE_MARKER="__sp_rows_complete__"
mapfile -t rows < <("$python_bin" -c "
import json, sys

payload = json.load(open(sys.argv[1]))
# Both shapes the sealed payload can take: the canonical plaintext is a list of
# {id, value} sorted by id, and a plain object is accepted because it is what a
# hand-written fixture looks like.
if isinstance(payload, dict):
    items = sorted(payload.items())
else:
    items = [(entry['id'], entry['value']) for entry in payload]

for key, value in items:
    if not isinstance(key, str) or not key.strip():
        raise SystemExit('restored row with an empty id')
    if '\t' in key or '\n' in key or '\r' in key:
        raise SystemExit(f'restored row id is not a plain identifier: {key!r}')
    if not isinstance(value, str):
        raise SystemExit(f'restored row {key} has a non-string value')
    print(f'{key}\t{value}')

print(sys.argv[2])" "$secrets_file" "$ROWS_COMPLETE_MARKER")

(( ${#rows[@]} )) || fail "cannot read the restored rows from ${secrets_file}"
[[ "${rows[-1]}" == "$ROWS_COMPLETE_MARKER" ]] \
    || fail "the restored rows in ${secrets_file} could not be read in full; refusing to write a partial row set"
unset 'rows[-1]'
(( ${#rows[@]} )) || fail "${secrets_file} holds no rows"

created=0
kept=0
for row in "${rows[@]}"; do
    id="${row%%$'\t'*}"
    value="${row#*$'\t'}"

    if "$python_bin" "$swarm_cli" get SwarmSecrets "$id" >/dev/null 2>&1; then
        log "SwarmSecret '${id}' already exists, keeping the swarm's own value"
        kept=$(( kept + 1 ))
        continue
    fi
    if ! "$python_bin" "$swarm_cli" create SwarmSecrets "$id" --value "$value" >/dev/null; then
        fail "writing SwarmSecret '${id}' failed"
    fi
    created=$(( created + 1 ))
done

log "restored rows written: ${created} created, ${kept} already present"

# R9/R10: the restore has to be visible in shared state, and this is the
# earliest anything can be. The node property is the status a dashboard reads;
# the Measurements row is the timestamped fact, and its id carries the timestamp
# so a second restore appends rather than overwrites. Neither is fatal: the
# swarm is restored either way, and failing the unit here would retry the whole
# restore to fix a bookkeeping row.
if [[ -s "$result_file" ]]; then
    restore_ts="$(date +%s%3N)"
    summary="$("$python_bin" -c "
import json, sys
result = json.load(open(sys.argv[1]))
version = result.get('version')
outcome = result.get('result') or 'ok'
print(f'v{version}@{sys.argv[2]}:{outcome}')" "$result_file" "$restore_ts" 2>/dev/null || true)"

    if [[ -n "$summary" ]]; then
        "$python_bin" "$swarm_cli" create NodeProperties \
            --node "$node_name" --name sealed_backup_last_restore --value "$summary" \
            >/dev/null || log "WARNING: could not publish sealed_backup_last_restore"
        "$python_bin" "$swarm_cli" create Measurements \
            --node "$node_name" --measurement_type sealed_backup \
            --ts "$restore_ts" --value "$(cat "$result_file")" \
            >/dev/null || log "WARNING: could not write the sealed_backup measurement row"
        log "restore recorded: ${summary}"
    else
        log "WARNING: ${result_file} is not readable as a restore result; no record written"
    fi
else
    log "WARNING: ${result_file} is absent; no restore record written"
fi

exit 0
