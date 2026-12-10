#!/bin/bash

# One bounded PKI authority sync attempt.
#
# SUP-372: the retry used to live inside the unit's ExecStart (`until ...;
# sleep 60; done`) with TimeoutStartSec=infinity, so a node the authority would
# not sign never left the boot transaction: multi-user.target was never
# reached, no timeout ever fired, and the only trace was a journal line that a
# -release image cannot show. systemd now owns the retry
# (Restart=on-failure/RestartSec), which makes two properties mandatory here:
#
#   - this script always terminates. The attempt is bounded by `timeout` well
#     below the unit's TimeoutStartSec, because systemd kills the whole cgroup
#     when that expires and a killed script reports nothing;
#   - every outcome leaves something readable behind. On failure that is a
#     console diagnostic: on a -release guest, with no SSH and no readable
#     journal, the console is the only channel there is. The health file under
#     /run/sp-health is the machine-readable half, but today it is readable
#     only from inside the guest - so in practice on debug images. SUP-376
#     builds the surface that exposes it (:9180/v1/nodeHealth in tee-pki); this
#     script's job is to publish an honest record, not to serve it.
#
# SUP-376: the record format is the `sp.unit-health/v1` convention, and three of
# its fields exist because a reader outside the guest has to act on them:
#
#   - `terminal` - true iff NO retry of this unit can succeed. The publisher is
#     the only layer that can tell a 403 from an ECONNREFUSED, so the
#     classification belongs here; the endpoint cannot infer it. This is the
#     whole of *not yet* vs *will not*, and SUP-370 was 25 hours of waiting on
#     a condition that would never clear.
#   - `ttl_sec` - twice this script's own bounded attempt. A publisher SIGKILLed
#     by TimeoutStartSec leaves `state: attempting` on disk forever, and a
#     rollup that trusted it would report "still booting" indefinitely - SUP-370
#     reproduced at the reporting layer. Past updated_at + ttl_sec the record is
#     stale, and stale is a verdict, never silence.
#   - `gate` - whether the node's ability to serve depends on this unit, so a
#     non-gate publisher can be added later without touching the rollup.
#   - `final` - true iff this record is this publisher's last word for the boot.
#     This unit is a one-shot: once the sync has SUCCEEDED it never writes
#     again, so its `ttl_sec` has nothing left to bound and the record must not
#     age into `stale`. SUP-950 was exactly that - a successful sync aged out
#     and the rollup downgraded two serving nodes to `degraded` with a summary
#     saying they did not serve. `terminal` is about the cause, `final` about
#     the record; an `attempting` record is never final.
#
# And one rule, which is what makes a single redactor sufficient for the whole
# chain (contract §4):
#
#   *** `reason` and `reason_class` are COMPOSED, never CAPTURED. ***
#
# Every write_state call below passes publisher-authored literals plus numbers.
# Captured third-party output - the client's own log lines - reaches the console
# tail and $attempt_log and nothing else. The endpoint keeps a redaction
# tripwire, but it is a backstop on an input that is already safe; the boundary
# is here, at the writer. test_pki_authority_sync.sh asserts both halves.

# Deliberately no `set -e`: every failure here has to reach write_state and the
# console before the script exits, so each one is handled explicitly.
set -uo pipefail

readonly unit_name="pki-authority-sync.service"

readonly node_bin="${SP_PKI_SYNC_NODE:-/usr/bin/node}"
readonly sync_client="${SP_PKI_SYNC_CLIENT:-/usr/bin/pki-sync-client}"
readonly secrets_config="${SP_PKI_SYNC_SECRETS_CONFIG:-/etc/super/pki-authority-sync/secrets-config.yaml}"
readonly swarm_env="${SP_PKI_SYNC_SWARM_ENV:-/etc/swarm/sync-client-config.yaml}"
readonly certs_dir="${SP_PKI_SYNC_CERTS_DIR:-/etc/super/certs/vm}"
readonly network_type_file="${SP_PKI_SYNC_NETWORK_TYPE_FILE:-/etc/swarm/swarm-network-type}"
readonly log_level="${SP_PKI_SYNC_LOG_LEVEL:-debug}"

# /run is tmpfs, so the health state is per-boot by construction: a reboot must
# not make a node look synced before it has synced again.
readonly state_dir="${SP_PKI_SYNC_STATE_DIR:-/run/sp-health}"
readonly state_file="${state_dir}/pki-authority-sync.json"
readonly attempt_log="${state_dir}/pki-authority-sync.log"
readonly attempt_file="${state_dir}/pki-authority-sync.attempt"

readonly console="${SP_PKI_SYNC_CONSOLE:-/dev/console}"
readonly timeout_cmd="${SP_TIMEOUT:-/usr/bin/timeout}"
# Keep in sync with TimeoutStartSec in pki-authority-sync.service: that value
# must stay strictly larger, or systemd kills this script before it reports.
readonly attempt_timeout="${SP_PKI_SYNC_ATTEMPT_TIMEOUT:-240}"
readonly error_tail_lines="${SP_PKI_SYNC_ERROR_TAIL_LINES:-20}"

readonly state_schema="sp.unit-health/v1"
# Twice the bounded attempt: a verdict older than this means the script was
# killed mid-attempt and systemd has not restarted it yet, which is a different
# fact from "still trying" and the reader must be able to tell them apart.
readonly state_ttl_sec="${SP_PKI_SYNC_STATE_TTL_SEC:-$((attempt_timeout * 2))}"
# Without certificates and without a swarm key this node cannot serve: swarm-db,
# swarm-node and swarm-services all stay down. This unit is a gate.
readonly state_gate=true

# The full console block is ~25 lines. At RestartSec=60 forever that is ~2 KB a
# minute, and both Azure boot diagnostics and nova console-log keep only a
# bounded tail - so an outage of SUP-370's length (25 h) would push the original
# boot output out of the very logs QA collects as forensics. Print the block for
# the first few attempts, again whenever the reason changes, and then only once
# an hour; in between a single line keeps the outage visible.
readonly console_full_attempts="${SP_PKI_SYNC_CONSOLE_FULL_ATTEMPTS:-3}"
readonly console_full_every="${SP_PKI_SYNC_CONSOLE_FULL_EVERY:-60}"
# Holds the reason CLASS, never the rendered reason: two of the four reasons
# embed a per-attempt value (the client's exit code comes with the elapsed
# seconds, the signal path with the attempt number), and the client tries each
# server with backoff before giving up, so consecutive attempts almost never
# round to the same second. Keying the throttle on the rendered string makes
# every repeat look like new information and the block prints every minute -
# which is exactly the flood this is here to prevent.
readonly last_reason_file="${state_dir}/pki-authority-sync.last-reason"

# /dev/console on a confidential VM is outside the TEE boundary, and the tail
# below is another repository's debug output. pki-sync-client logs only
# error.message strings today, but one added log line there must not be able to
# put key material on the console, so the guard lives here rather than in a
# trust assumption about tee-pki.
#
# Key material is caught by SHAPE, token by token, not by line length. The line
# cap is only a bound on how much one line may take from a shared console
# buffer: pki-sync-client logs one default-pino JSON object per line, whose
# level/time/pid/hostname plus the {server, challengeType} child context runs
# ~140 characters before the message, putting its real error lines at 230-245.
# A cap anywhere near that drops precisely the lines that diagnose the node.
#
# Since delimited_pair_min below, this cap is also load-bearing for COST, not
# just for buffer share. `{19,}` in bash ERE makes the pathological input far
# more expensive than the realistic one: measured on this host, a 1997-char
# unbroken colon-hex line (just under the cap) costs ~1350 ms in redact(),
# against 3-5 ms for the longest real line in either shared capture (694 and
# 284 chars). The cap is the only thing bounding that, and this runs on the boot
# path at RestartSec=60 - so raising it is also raising a boot-path CPU bound.
readonly max_line_chars="${SP_PKI_SYNC_MAX_LINE_CHARS:-2000}"
# 40 base64/hex characters in a row is not something a message contains by
# accident. Only HEX tokens keep a head: hex is the shape a CA fingerprint, an
# mrEnclave or a digest arrives in, and the head is what makes it comparable
# with the authority's - a CA mismatch is the SUP-370 root cause, so that token
# is the most useful thing on the console. Base64 is the shape key material
# arrives in, and a head of it was never diagnostic, so those are suppressed
# whole: a PEM body line is nothing BUT a token, and 8 characters from each of
# 25 of them is 200 uniformly-sampled characters of a private key.
# The residual is a hex-encoded secret, which would give up its first 8
# characters. Nothing on this path logs one today, and a 64-hex digest cannot
# be told from a 64-hex key without context, so the fingerprint is worth more.
readonly token_min_chars="${SP_PKI_SYNC_TOKEN_MIN_CHARS:-40}"
readonly token_head_chars="${SP_PKI_SYNC_TOKEN_HEAD_CHARS:-8}"
# Hex with a separator every two characters defeats token_min_chars entirely: a
# 32-byte SHA-256 fingerprint written as 17:F2:A7:... has no 40-character run of
# [A-Za-z0-9+/=] in it at all, so the shape rule above never sees it. Found by
# running the tee-pki half of the shared fixture through this redactor (SUP-376
# §5): its `rootFingerprint256` fields passed through untouched. A fingerprint
# is not a secret, but the SHAPE is - anything a tool prints with
# `openssl -fingerprint` or `xxd` spacing arrives this way, and the guarantee
# here is supposed to be about shape, not about which field happened to carry it.
#
# 20 pairs = 160 bits is the floor: above a MAC address (6) and a 4-hex-group
# IPv6 address, which are diagnostic and must survive, and below any digest or
# key. Treated as hex, so it keeps a comparable head like a bare hex token.
#
# The floor is a BOUND, not a guarantee, and there is a shape under it:
# `openssl rsa -text` prints key material at 15 pairs per line (measured on
# private-key.pem), so such a line would pass. It is unreachable from this
# client, which emits PEM and is caught whole by the marker rule - and the fix
# is NOT to lower the floor, because everything between 6 and 20 pairs is the
# diagnostic shapes above. A new producer of that shape needs its own rule.
readonly delimited_pair_min="${SP_PKI_SYNC_DELIMITED_PAIR_MIN:-20}"

log() { echo "[pki-authority-sync] $*"; }
log_err() { echo "[pki-authority-sync] ERROR: $*" >&2; }

# The console is a shared, line-oriented device with no quoting, and the health
# file is JSON built without a JSON library: collapse everything to printable
# single-line text so neither can be corrupted by client output.
sanitize() {
    printf '%s' "${1-}" | tr '\n\r\t' '   ' | tr -cd '[:print:]' | sed 's/[\\"]/ /g'
}

# Parsed with awk rather than PyYAML so the attempt stays diagnosable even when
# nothing but coreutils is available this early in boot. pki_configure_helper.py
# renders the file with yaml.dump, so pki_authority.servers is always a
# block sequence; the last rule leaves it again at the next sibling key, which
# is what keeps a caBundle literal block whose lines begin with "-" out of the
# list.
authority_servers() {
    [[ -r "$swarm_env" ]] || return 0
    awk '
        /^[^[:space:]]/ { in_authority = ($0 ~ /^pki_authority:/); in_servers = 0; next }
        in_authority && /^[[:space:]]+servers:[[:space:]]*$/ { in_servers = 1; next }
        in_authority && in_servers && /^[[:space:]]+-[[:space:]]*/ {
            value = $0
            sub(/^[[:space:]]+-[[:space:]]*/, "", value)
            gsub(/^["'"'"']|["'"'"']$/, "", value)
            if (value != "") print value
            next
        }
        in_authority && /^[[:space:]]+[^[:space:]-]/ { in_servers = 0 }
    ' "$swarm_env" 2>/dev/null || true
}

servers_json() {
    local first=1 server
    printf '['
    while IFS= read -r server; do
        [[ -n "$server" ]] || continue
        (( first )) || printf ', '
        printf '"%s"' "$(sanitize "$server")"
        first=0
    done <<<"${1-}"
    printf ']'
}

# reason/reason_class are publisher-authored literals plus numbers - see the
# COMPOSED, never CAPTURED rule at the top of this file. terminal defaults to
# false: a caller that has not decided must not claim a wait can end. final
# defaults to false for the same reason in the other direction: a caller that
# has not decided must not claim this record will never be rewritten, because a
# reader that believes it stops applying ttl_sec to it.
#
# authority_servers and attempt_log stay in the file deliberately. They are
# local-only - the private PKI topology and a runtime path - and the :9180
# endpoint drops them by allowlist rather than by trusting this writer to omit
# them (contract §4).
write_state() {
    local state="$1" reason="$2" exit_code="$3" reason_class="${4:-$1}"
    local terminal="${5:-false}" final="${6:-false}"
    install -d -m 0755 "$state_dir" 2>/dev/null || true
    {
        printf '{\n'
        printf '  "schema": "%s",\n' "$state_schema"
        printf '  "unit": "%s",\n' "$unit_name"
        printf '  "state": "%s",\n' "$state"
        printf '  "terminal": %s,\n' "$terminal"
        printf '  "final": %s,\n' "$final"
        printf '  "gate": %s,\n' "$state_gate"
        printf '  "ttl_sec": %s,\n' "$state_ttl_sec"
        printf '  "attempt": %s,\n' "$attempt"
        printf '  "exit_code": %s,\n' "${exit_code:-null}"
        printf '  "reason_class": "%s",\n' "$(sanitize "$reason_class")"
        printf '  "reason": "%s",\n' "$(sanitize "$reason")"
        printf '  "authority_servers": %s,\n' "$(servers_json "$servers")"
        printf '  "ca_discovery": %s,\n' "$ca_discovery_json"
        printf '  "attempt_log": "%s",\n' "$attempt_log"
        printf '  "updated_at": "%s"\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        printf '}\n'
    } >"${state_file}.tmp" 2>/dev/null \
        && mv -f "${state_file}.tmp" "$state_file" 2>/dev/null \
        || log_err "could not publish health state to ${state_file}"
}

# A release guest has no SSH and no readable journal, so the console is the only
# place an operator can see why the node is not serving. Never fail on it: the
# device is absent in containers and in the rootfs tests.
console_say() {
    [[ -n "$console" ]] || return 0
    printf '%s\n' "$@" >>"$console" 2>/dev/null || true
}

# Matches a line that IS a PEM delimiter, not one that merely mentions a marker
# inside a message: a JSON log line quoting "-----BEGIN CERTIFICATE-----" must
# not open a block and swallow the rest of the tail. redact() drops such a line
# on its own.
#
# The label class carries "-" because RFC 7468 allows it inside a label. A label
# the matcher rejects is worse than it sounds: the block never opens, so the body
# falls through to redact(), where the short final body line is below
# token_min_chars and prints in full. A leading "-" in a bracket expression is
# literal.
is_pem_delimiter() {
    [[ "${1-}" =~ ^[[:space:]]*-----(BEGIN|END)[-[:space:]A-Za-z0-9]*-----[[:space:]]*$ ]]
}
is_pem_end() {
    [[ "${1-}" =~ ^[[:space:]]*-----END[-[:space:]A-Za-z0-9]*-----[[:space:]]*$ ]]
}

# Redacts the key-shaped TOKENS out of a line and keeps the prose around them:
# the message is what diagnoses the node, and dropping the whole line to be rid
# of one token throws the diagnosis away with it. A line that mentions a PEM
# marker at all is the exception and goes whole.
#
# Whole PEM blocks are handled by the caller, not here: this runs inside a
# command substitution, so any state it kept would die with the subshell.
redact() {
    local line rest out tok pattern
    line="$(sanitize "${1-}")"
    if [[ "$line" == *-----BEGIN* ]] || [[ "$line" == *-----END* ]]; then
        printf '<suppressed: PEM marker>'
        return 0
    fi
    if (( ${#line} > max_line_chars )); then
        printf '<suppressed: %s-char line>' "${#line}"
        return 0
    fi
    # Two shapes, one leftmost-longest scan: a bare base64/hex run, and hex
    # delimited by colons or spaces. They cannot overlap - a delimiter breaks
    # the first pattern's character class, and the second requires delimiters.
    pattern="([0-9A-Fa-f]{2}[: ]){$((delimited_pair_min - 1)),}[0-9A-Fa-f]{2}"
    pattern="${pattern}|[A-Za-z0-9+/=]{${token_min_chars},}"
    rest="$line"
    out=""
    while [[ "$rest" =~ $pattern ]]; do
        tok="${BASH_REMATCH[0]}"
        if [[ "$tok" =~ ^[0-9a-fA-F]+$ ]] || [[ "$tok" =~ ^[0-9a-fA-F][0-9a-fA-F:[:space:]]*[0-9a-fA-F]$ ]]; then
            out+="${rest%%"$tok"*}<${tok:0:$token_head_chars}... ${#tok}-char token redacted>"
        else
            out+="${rest%%"$tok"*}<${#tok}-char token redacted>"
        fi
        rest="${rest#*"$tok"}"
    done
    printf '%s%s' "$out" "$rest"
}

# SUP-376 finding 2: the guest already receives a terminal verdict and throws
# it away. An idHex mismatch does NOT refuse the certificate - the authority
# sets validated=false, logs at warn and issues it anyway - so the refusal lands
# at the SECOND hop, POST /api/v1/secrets/get, as
# 403 "Certificate is missing challenge validation extension". 403 is not in the
# client's RETRYABLE_HTTP_STATUS_CODES ({429, 502}), so the client itself
# concludes "no retry can succeed", logs that verdict, and stops - and the only
# thing this wrapper used to publish was `exit_code: 1, reason_class: exit-1`.
#
# Prints the three-digit status of a refusal no retry can fix, or nothing.
# Deliberately narrow about what crosses out of the log: the matched LINE is
# third-party text and stays in $attempt_log and on the console tail, while the
# only value that reaches the health record is a NUMBER this function has
# validated as exactly three digits. That is what keeps reason_class composed.
terminal_http_status() {
    local line code best=""
    [[ -s "$attempt_log" ]] || return 0
    # The client logs this line only when it has decided the error is not
    # retryable (sync-client.ts:499-502), so it is the verdict itself rather
    # than our re-derivation of it.
    while IFS= read -r line; do
        code="${line##*Reason: http-status:}"
        code="${code%%[^0-9]*}"
        # 1-5 rather than 0-9 for the leading digit: the log is third-party
        # text, and a leading zero would reach bash arithmetic as an octal
        # literal. No HTTP status starts with 0, 6, 7, 8 or 9.
        [[ "$code" =~ ^[1-5][0-9]{2}$ ]] || continue
        # An explicit set, not a 4xx range. "Every authority will refuse this
        # node for the same reason" holds for 400/401/403/422 - a malformed or
        # unvalidated client certificate is a property of THIS NODE. It breaks
        # on version skew: a 404 from an authority that predates the route is a
        # CLUSTER property, and publishing terminal: true for it would tell an
        # operator to replace a healthy node. The asymmetry decides the default
        # - a wrong terminal: true ends a wait that should have continued, while
        # a wrong terminal: false costs retries that are already bounded and
        # already read as degraded. 429 and every 5xx stay out for the same
        # reason: they can be fixed without touching this node.
        case "$code" in
            400|401|403|422) ;;
            *) continue ;;
        esac
        # 403 is the SUP-370 shape and outranks any other refusal in the list.
        if (( code == 403 )); then
            printf '403'
            return 0
        fi
        best="$code"
    done < <(grep -F 'is not retryable for sync server' "$attempt_log" 2>/dev/null)
    [[ -n "$best" ]] && printf '%s' "$best"
    return 0
}

# SUP-981: a node with pki_authority.caDiscovery has no pinned caBundle. It
# fetches its trust anchor from its listed peers, and four things can go wrong
# there that `exit-1` says nothing about - no peer answered, the single root was
# refused, it belongs to another swarm, or two peers served different roots and
# the swarm has already forked.
#
# The client names which one on one line of its own output
# (tee-pki ca-discovery.ts):
#
#   CA discovery failed [<class>]: <summary>; roots=<fingerprint>@<server>,...
#
# Everything below picks FROM THAT LINE and composes the record itself, so the
# COMPOSED-never-CAPTURED rule at the top of this file still holds: the class
# has to equal one of four literals written here, each fingerprint has to match
# a 16-lower-hex shape, and each server has to be a string this script already
# parsed out of the rendered config. No other byte of the line can reach the
# record.
readonly ca_discovery_marker='CA discovery failed ['
readonly -a ca_discovery_classes=(
    ca-discovery-no-peer
    ca-discovery-root-rejected
    ca-discovery-root-mismatch
    ca-discovery-root-conflict
)
# A fingerprint is the first 16 hex characters of the root's SHA-256. Short
# deliberately: redact() suppresses a 40+ character hex run and a 20+ pair
# colon-delimited one whole, and this value is only useful if it survives to
# the console an operator is reading.
readonly ca_discovery_fingerprint_re='^[0-9a-f]{16}$'

# The last marker line's class, or nothing.
ca_discovery_class() {
    local line candidate class best=""
    [[ -s "$attempt_log" ]] || return 0
    while IFS= read -r line; do
        candidate="${line##*"$ca_discovery_marker"}"
        candidate="${candidate%%]*}"
        for class in "${ca_discovery_classes[@]}"; do
            if [[ "$candidate" == "$class" ]]; then
                best="$class"
                break
            fi
        done
    done < <(grep -F "$ca_discovery_marker" "$attempt_log" 2>/dev/null)
    [[ -n "$best" ]] && printf '%s' "$best"
    return 0
}

# True iff $1 is one of the authority addresses this script parsed out of the
# rendered sync-client config. That is what makes the addresses in the record
# ours rather than the client's.
is_authority_server() {
    local candidate="$1" server
    while IFS= read -r server; do
        [[ "$server" == "$candidate" ]] && return 0
    done <<<"${servers-}"
    return 1
}

# Count of distinct roots in the last marker line, and the record's
# ca_discovery object in $ca_discovery_json. Sets both or neither.
ca_discovery_parse_roots() {
    local line pairs pair fingerprint server index found
    local -a fingerprints=() grouped=()

    line="$(grep -F "$ca_discovery_marker" "$attempt_log" 2>/dev/null | tail -n1)"
    pairs="${line##*; roots=}"
    [[ "$pairs" == "$line" ]] && pairs=""

    while IFS= read -r pair; do
        [[ -n "$pair" ]] || continue
        fingerprint="${pair%%@*}"
        server="${pair#*@}"
        [[ "$fingerprint" =~ $ca_discovery_fingerprint_re ]] || continue
        is_authority_server "$server" || continue

        found=-1
        for index in "${!fingerprints[@]}"; do
            if [[ "${fingerprints[index]}" == "$fingerprint" ]]; then
                found="$index"
                break
            fi
        done
        if (( found < 0 )); then
            fingerprints+=("$fingerprint")
            grouped+=("\"$server\"")
        else
            grouped[found]="${grouped[found]}, \"$server\""
        fi
        # Note the trailing newline: `read` returns non-zero on an
        # unterminated final line and the loop body never runs for it, which
        # would silently drop the last root of every list.
    done < <(printf '%s\n' "$pairs" | tr ',' '\n')

    local roots_json="" index
    for index in "${!fingerprints[@]}"; do
        (( index )) && roots_json+=", "
        roots_json+="{\"fingerprint\": \"${fingerprints[index]}\", \"servers\": [${grouped[index]}]}"
    done

    ca_discovery_root_count="${#fingerprints[@]}"
    ca_discovery_json="{\"class\": \"$ca_discovery_class_value\", \"roots\": [${roots_json}]}"
}

# True for the first few attempts, whenever the failure changes KIND, and then
# once every console_full_every attempts.
console_wants_full_block() {
    local reason_class="$1" previous=""
    (( attempt <= console_full_attempts )) && return 0
    [[ -r "$last_reason_file" ]] && previous="$(cat "$last_reason_file" 2>/dev/null)"
    [[ "$reason_class" != "$previous" ]] && return 0
    (( console_full_every > 0 )) && (( attempt % console_full_every == 0 )) && return 0
    return 1
}

report_failure() {
    local reason="$1" reason_class="$2" terminal="${3:-false}" line
    local -a lines=(
        ""
        "*** ${unit_name} FAILED (attempt ${attempt}) ***"
        "This node has no PKI certificates and no swarm key, so swarm-db,"
        "swarm-node and swarm-services stay down and :9443 never opens."
        "reason:    $(sanitize "$reason")"
        "authority: $(sanitize "${servers:-<none configured>}")"
    )
    if [[ -s "$attempt_log" ]]; then
        lines+=("last ${error_tail_lines} line(s) of the attempt:")
        local -a tail_lines=()
        while IFS= read -r line; do
            tail_lines+=("$line")
        done < <(tail -n "$error_tail_lines" "$attempt_log")

        # A PEM body line is nothing but base64, and its last line is short
        # enough not to be a token at all - no per-line rule can catch that one.
        # So the block is suppressed as a block, BEGIN through END.
        local in_pem=0 announced=0
        # The window can open inside a block whose BEGIN has already scrolled
        # out of it. If the first delimiter we meet is an END, everything before
        # it is key body.
        for line in "${tail_lines[@]}"; do
            is_pem_delimiter "$line" || continue
            is_pem_end "$line" && in_pem=1
            break
        done
        for line in "${tail_lines[@]}"; do
            if is_pem_delimiter "$line"; then
                in_pem=1
            fi
            if (( in_pem )); then
                if (( ! announced )); then
                    lines+=("  <suppressed: PEM block>")
                    announced=1
                fi
                if is_pem_end "$line"; then
                    in_pem=0
                    announced=0
                fi
                continue
            fi
            lines+=("  $(redact "$line")")
        done
    fi
    if [[ "$terminal" == true ]]; then
        # The one verdict that should end an operator's wait rather than extend
        # it. Saying "systemd retries this unit" here would be true and useless.
        lines+=(
            "This failure is TERMINAL: no retry of this unit can succeed, so the"
            "node will never join. Fix the cause or replace the node (SUP-376)."
            ""
        )
    else
        lines+=(
            "systemd retries this unit on its own; boot is no longer blocked (SUP-372)."
            ""
        )
    fi

    # The journal keeps every block; only the console is rate-limited, because
    # only the console is a bounded shared buffer.
    printf '%s\n' "${lines[@]}" >&2
    if console_wants_full_block "$reason_class"; then
        console_say "${lines[@]}"
    else
        console_say "[pki-authority-sync] still failing (attempt ${attempt}): $(sanitize "$reason")"
    fi
    printf '%s\n' "$reason_class" >"$last_reason_file" 2>/dev/null || true
}

install -d -m 0755 "$state_dir" 2>/dev/null || true

attempt=1
if [[ -r "$attempt_file" ]]; then
    previous="$(tr -cd '[:digit:]' <"$attempt_file")"
    [[ -n "$previous" ]] && attempt=$((previous + 1))
fi
printf '%s\n' "$attempt" >"$attempt_file" 2>/dev/null || true

servers="$(authority_servers)"
servers_oneline="$(printf '%s' "$servers" | tr '\n' ' ')"
server_count="$(grep -c '[^[:space:]]' <<<"$servers" || true)"

# null until a discovery failure is parsed: every other outcome - including
# every pinned-bundle outcome, which is every swarm in use today - leaves the
# field untouched, so the record is byte-identical to before apart from one
# `"ca_discovery": null` line.
ca_discovery_json=null
ca_discovery_class_value=""
ca_discovery_root_count=0

write_state attempting "sync attempt ${attempt} in progress" "" attempting false

# systemd's TimeoutStartSec kills this cgroup without warning; catching the
# signal is the only way the console still learns which attempt was cut short.
on_signal() {
    local reason="attempt ${attempt} terminated by signal before it finished"
    # Not terminal: the next restart may well succeed, and the record carries
    # ttl_sec so a reader can tell this from a live attempt either way.
    write_state failed "$reason" 143 signal false
    report_failure "$reason" signal false
    exit 143
}
trap on_signal TERM INT

if [[ ! -r "$sync_client" ]]; then
    reason="sync client ${sync_client} is missing from this image"
    # Terminal: the image is signed and immutable, so no restart will produce a
    # file that was never built into it.
    write_state failed "$reason" 127 missing-client true
    report_failure "$reason" missing-client true
    exit 127
fi

log "attempt ${attempt}: syncing with authority [${servers_oneline:-none configured}], bounded to ${attempt_timeout}s"

# attestation-wasm fetches TDX collateral with Node fetch. That uses Node's
# CA store, not the QPL bundle mounted for pki-cert-init and the authority
# container. Online has no site CA file, and an unset variable keeps the
# warning Node prints for a missing NODE_EXTRA_CA_CERTS path off the boot log.
site_ca="${SP_PKI_SYNC_PCCS_CA:-/etc/swarm/pccs-site-ca.pem}"
if [[ -s "$site_ca" ]]; then
    export NODE_EXTRA_CA_CERTS="$site_ca"
fi

started=$SECONDS
"$timeout_cmd" --kill-after=10s "${attempt_timeout}s" \
    "$node_bin" "$sync_client" sync \
    --config "$secrets_config" \
    --swarm-env "$swarm_env" \
    --save-certs-to-dir "$certs_dir" \
    --save-certs-prefix vm \
    --network-type-file "$network_type_file" \
    --disable-server-identity-check \
    --log-level "$log_level" 2>&1 | tee "$attempt_log"
rc=${PIPESTATUS[0]}
elapsed=$((SECONDS - started))

trap - TERM INT

if (( rc == 0 )); then
    # final: this unit is a one-shot with Restart=on-failure, so a success is
    # the last record it will ever write for this boot. Without that flag the
    # record ages past ttl_sec and a node that synced reads as `degraded`
    # (SUP-950).
    write_state ok "synced with the authority on attempt ${attempt} after ${elapsed}s" 0 ok false true
    # Forget the last failure reason, or a later identical one would be treated
    # as a repeat and never print its full block.
    rm -f "$last_reason_file" 2>/dev/null || true
    log "attempt ${attempt} succeeded after ${elapsed}s"
    exit 0
fi

# 124 is `timeout`'s verdict; 137 means the client ignored SIGTERM and was
# killed. Both are the SUP-372 failure mode - an authority that answers but
# never signs - and must not be reported as a plain non-zero exit.
terminal=false
if (( rc == 124 || rc == 137 )); then
    reason="the authority did not complete the sync within ${attempt_timeout}s"
    reason_class="timeout"
elif ca_discovery_class_value="$(ca_discovery_class)" && [[ -n "$ca_discovery_class_value" ]]; then
    ca_discovery_parse_roots
    # None of the four is terminal. The asymmetry documented for
    # terminal_http_status decides it: each of them can clear without this node
    # being touched - a peer that had not opened :9443 yet answers on the next
    # attempt, a redeployment onto the same addresses stops serving its old
    # root, and a fork is retried in case the disagreement was transient
    # (docs/09-self-assembly.md, D2). A wrong terminal: true here would tell an
    # operator to replace a node that was about to join.
    case "$ca_discovery_class_value" in
        ca-discovery-no-peer)
            reason="none of the ${server_count} listed peer(s) served a root CA"
            ;;
        ca-discovery-root-conflict)
            reason="listed peers served ${ca_discovery_root_count} different root CAs; this swarm has forked"
            ;;
        ca-discovery-root-mismatch)
            reason="the discovered root CA belongs to another swarm"
            ;;
        *)
            reason="the discovered root CA failed root certificate verification"
            ;;
    esac
    reason_class="$ca_discovery_class_value"
else
    http_status="$(terminal_http_status)"
    if [[ "$http_status" == 403 ]]; then
        reason="the authority issued a certificate it will not accept (secrets 403)"
        reason_class="http-403-unvalidated"
        terminal=true
    elif [[ -n "$http_status" ]]; then
        reason="the authority refused this node with HTTP ${http_status}"
        reason_class="http-${http_status}-refused"
        terminal=true
    else
        reason="pki-sync-client exited with code ${rc} after ${elapsed}s"
        # The class deliberately drops ${elapsed}: it is the per-attempt detail
        # the health file and the journal keep, and the one thing that must not
        # reach the throttle key.
        reason_class="exit-${rc}"
    fi
fi

write_state failed "$reason" "$rc" "$reason_class" "$terminal"
report_failure "$reason" "$reason_class" "$terminal"
exit 1
