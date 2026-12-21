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

# Both checks above use plain `fail`: with no sentinel this script has no
# business touching the staged file at all, and an absent file is nothing to
# destroy. Everything below this line is past the gate, so it uses the two
# variants defined with destroy_staged_plaintext.

node_name="$("$python_bin" -c "
import sys, yaml
config = yaml.safe_load(open(sys.argv[1])) or {}
swarm_db = config.get('swarm_db') or {}
print((swarm_db.get('node_name') or '').strip())" "$config" 2>/dev/null || true)"
[[ -n "$node_name" ]] || node_name="$(hostname)"

# `shred` over tmpfs does not overwrite anything a cold-boot attacker could
# recover - there is no stable backing store to overwrite - so the unlink is
# what actually matters. Shredding first is still worth the call: it truncates
# the file so the pages are released even if an unlink is somehow refused.
destroy_staged_plaintext() {
    [[ -e "$secrets_file" ]] || return 0
    shred --remove --zero "$secrets_file" 2>/dev/null || rm -f "$secrets_file"
    if [[ -e "$secrets_file" ]]; then
        log "WARNING: ${secrets_file} still exists after shred; it holds restored secrets in plaintext"
    else
        log "staged plaintext destroyed: ${secrets_file}"
    fi
}

# NOT an EXIT trap, and that distinction is the whole of this comment.
#
# This unit has Restart=on-failure, and the window it runs in is "a database
# that has just started and is still catching up" - so a failed write is the
# transient case the retry exists for. Destroying the staged rows on the way out
# of a failed attempt makes the retry find nothing and fail with "absent or
# empty" forever: phase A has already succeeded with RemainAfterExit=yes and
# will not re-stage, so a transient swarm-db hiccup would become a restore that
# can only be finished by rebooting the node.
#
# So the plaintext is destroyed on exactly two paths: a completed write, and a
# refusal that retrying cannot fix - a row set that does not parse will not parse
# on the next attempt either. On a write failure the file stays: on tmpfs, 0600,
# on a node that is mid-restore and holds the same secrets in its own memory
# anyway. The no-sentinel refusal above destroys nothing, because a script that
# was not cleared to read that file has no business deleting it either.
fail_retryable() {
    log "ERROR: $*" >&2
    log "the staged rows are kept at ${secrets_file} so the next attempt can finish; this unit retries"
    exit 1
}

fail_permanent() {
    destroy_staged_plaintext
    log "ERROR: $*" >&2
    exit 1
}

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

# A row set that cannot be parsed will not parse on the next attempt either, so
# these are permanent refusals and the plaintext goes.
(( ${#rows[@]} )) || fail_permanent "cannot read the restored rows from ${secrets_file}"
[[ "${rows[-1]}" == "$ROWS_COMPLETE_MARKER" ]] \
    || fail_permanent "the restored rows in ${secrets_file} could not be read in full; refusing to write a partial row set"
unset 'rows[-1]'
(( ${#rows[@]} )) || fail_permanent "${secrets_file} holds no rows"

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
        # Retryable by construction: the writes are create-only, so the rows
        # already written are kept and the next attempt resumes at this one.
        fail_retryable "writing SwarmSecret '${id}' failed"
    fi
    created=$(( created + 1 ))
done

log "restored rows written: ${created} created, ${kept} already present"

# The rows are in. From here on nothing can make the restore fail, so the staged
# plaintext has no reason to exist.
destroy_staged_plaintext

# R9/R10: the restore has to be visible in shared state, and phase C is the
# earliest anything can be - the restore happens on a node that has no SwarmDB
# until the rows above create one, long before any plugin runs.
#
# Two records, because they answer different questions. `NodeProperties` is the
# status a dashboard reads, and `SealedBackupEvents` is the history, which is
# what a regulated customer asking "how are cluster keys recovered" actually
# wants; a last-writer-wins table cannot be a history.
#
# Neither is fatal. The swarm is restored either way, and failing the unit over
# a bookkeeping row would retry the whole restore - and on a guest whose
# swarm-db schema predates SealedBackupEvents the insert is expected to fail,
# which must not take the restore with it.
if [[ -s "$result_file" ]]; then
    restore_ts="$(date +%s%3N)"
    mapfile -t result_fields < <("$python_bin" -c "
import json, sys
result = json.load(open(sys.argv[1]))
custodians = result.get('custodians') or []
if isinstance(custodians, list):
    custodians = ','.join(str(entry) for entry in custodians)
print(result.get('version') if result.get('version') is not None else '')
print(result.get('result') or 'ok')
print(custodians)
print(result.get('mrenclave') or '')
print(result.get('swarm_id') or '')" "$result_file" 2>/dev/null)

    if (( ${#result_fields[@]} == 5 )); then
        payload_version="${result_fields[0]}"
        outcome="${result_fields[1]}"

        "$python_bin" "$swarm_cli" create NodeProperties \
            --node "$node_name" --name sealed_backup_last_restore \
            --value "v${payload_version}@${restore_ts}:${outcome}" --ts "$restore_ts" \
            >/dev/null || log "WARNING: could not publish sealed_backup_last_restore"

        event_args=(
            create SealedBackupEvents
            --node "$node_name" --kind restore --ts "$restore_ts"
            --result "$outcome"
            --swarm_id "${result_fields[4]}"
            --custodians "${result_fields[2]}"
            --mrenclave "${result_fields[3]}"
        )
        [[ -n "$payload_version" ]] && event_args+=(--payload_version "$payload_version")
        "$python_bin" "$swarm_cli" "${event_args[@]}" >/dev/null \
            || log "WARNING: could not append the restore event to SealedBackupEvents (an older swarm-db schema has no such table)"

        log "restore recorded: v${payload_version} ${outcome}"
    else
        log "WARNING: ${result_file} is not readable as a restore result; no record written"
    fi
else
    log "WARNING: ${result_file} is absent; no restore record written"
fi

exit 0
