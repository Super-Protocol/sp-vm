#!/bin/bash

# Render the cert-gen config and generate this seed's PKI chain - once.
#
# SUP-375: the generation used to be an `until /usr/bin/pki-cert-generator
# generate-chain ...; do sleep 60; done` loop in ExecStart under
# TimeoutStartSec=infinity. A seed that could not build its chain held
# multi-user.target forever and took swarm-init and everything behind it with
# it, the same way a worker did through pki-authority-sync (SUP-370/SUP-372).
#
# The `configure` step was an ExecStartPre, which is a blind spot on a -release
# guest: a unit that fails before ExecStart runs produces no console output at
# all. It is folded in here so a malformed template is as visible as a refused
# chain - this is the seed, so its silence costs the whole cloud.
#
# SUP-1186: this unit now covers two modes, `init` and `restore`. In `init` the
# chain is generated from a new root. In `restore` the chain already exists -
# swarm-restore.service unsealed it onto disk - and only this node's own
# certificate is issued, from the restored device-enrollment subroot.
#
# The fail-closed gate lives here rather than in an ExecCondition on purpose. A
# condition-skipped unit reports Result=success and prints nothing, and a node
# that was told to restore a swarm and could not must be loud, not quiet. So a
# `restore` boot with no sentinel exits non-zero and generates NOTHING: no root,
# no subroots, no swarm key. sp-boot-attempt.sh prints the console block and
# Restart=on-failure retries, which pairs with swarm-restore.service retrying on
# its own schedule - a transient custodian outage self-heals, a custodian that is
# gone leaves the node visibly blocked with no competing chain anywhere.

set -uo pipefail

readonly template="${SP_PKI_CERT_INIT_TEMPLATE:-/etc/super/pki-cert-generator/cert-gen-config-template.yaml}"
readonly rendered="${SP_PKI_CERT_INIT_CONFIG:-/etc/super/pki-cert-generator/cert-gen-config.yaml}"
readonly helper="${SP_PKI_CERT_INIT_HELPER:-/usr/local/bin/pki-authority/pki_configure_helper.py}"
readonly python_bin="${SP_PKI_CERT_INIT_PYTHON:-/usr/bin/python3}"
readonly generator="${SP_PKI_CERT_INIT_GENERATOR:-/usr/bin/pki-cert-generator}"
readonly log_level="${SP_PKI_CERT_INIT_LOG_LEVEL:-debug}"
readonly vm_mode_file="${SP_PKI_CERT_INIT_VM_MODE_FILE:-/etc/swarm/swarm-vm-mode}"
readonly config="${SP_PKI_CERT_INIT_SWARM_CONFIG:-/sp/swarm/config.yaml}"
readonly restore_sentinel="${SP_PKI_CERT_INIT_RESTORE_SENTINEL:-/run/swarm-restore/ok}"

# EX_UNAVAILABLE. Distinct from the EX_CONFIG below so the console block and the
# health record name which half of a restore boot refused: the custodians, or
# the template.
readonly EX_RESTORE_UNAVAILABLE=69

# Reads the one field of the validated `restore` section this script cares
# about. Parsed rather than grepped: the override has to be a deliberate boolean
# in the provider config, not any line that happens to contain the word.
restore_allows_new_swarm() {
    "$python_bin" "$helper" restore-config --config "$config" 2>/dev/null \
        | "$python_bin" -c 'import json, sys; sys.exit(0 if json.load(sys.stdin).get("allow_new_swarm") else 1)'
}

vm_mode="$(head -n1 "$vm_mode_file" 2>/dev/null | tr -d '[:space:]')"

# Default for every boot that is not a restore, including an `init` one, so the
# generation path below is reached exactly as it was before this mode existed.
mode="init"

if [[ "$vm_mode" == "restore" ]]; then
    if [[ -f "$restore_sentinel" ]]; then
        mode="restore"
        echo "INFO: vm-mode is 'restore' and ${restore_sentinel} is raised; issuing this node's certificate from the restored chain"
    elif restore_allows_new_swarm; then
        # The one documented override, and it is in the provider config rather
        # than anywhere a running system can reach: the operator stating that
        # the old chain is gone and a new cloud is what they want. Nothing else
        # in the system makes that decision.
        echo "WARNING: vm-mode is 'restore' and ${restore_sentinel} is absent, but 'restore.allow_new_swarm' is set in ${config}" >&2
        echo "WARNING: creating a NEW swarm with a new root, a new chain and a new swarm key. The swarm named in 'restore.swarm_id' is NOT being recovered." >&2
    else
        echo "ERROR: vm-mode is 'restore' but ${restore_sentinel} is absent: swarm-restore.service has not unsealed this swarm's secrets." >&2
        echo "ERROR: refusing to generate a chain. A generated root would be a second, unrelated swarm that no existing node can join." >&2
        echo "ERROR: check swarm-restore.service - the payload store and the custodians in the 'restore' section of ${config} - or set 'restore.allow_new_swarm: true' to create a new swarm instead." >&2
        exit "$EX_RESTORE_UNAVAILABLE"
    fi
fi

if ! "$python_bin" "$helper" configure --template "$template" --output "$rendered" --mode "$mode"; then
    # EX_CONFIG: the template or the swarm key, not the chain itself. Kept
    # distinct so the console names the step that actually failed.
    echo "ERROR: could not render ${rendered} from ${template} in '${mode}' mode" >&2
    exit 78
fi

exec "$generator" generate-chain -c "$rendered" --log-level "$log_level"
