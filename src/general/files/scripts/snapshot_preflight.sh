#!/usr/bin/env bash

# Fail a build fast when the pinned Ubuntu snapshot service cannot serve it.
#
# Every stage that installs packages does so from one immutable, unmirrored
# Canonical service: https://snapshot.ubuntu.com/ubuntu/$UBUNTU_SNAPSHOT_ID.
# When that service 5xxs, apt discovers it the expensive way — Acquire::Retries
# applies per object, so one apt-get install burnt 788 s before reporting the
# 502 that killed run 47353917930, and the apt-get update loop burnt 1480 s in
# run 47145212249. This probe turns both into seconds.
#
# Two requests, because the two outages did not look alike:
#   - dists/<codename>/InRelease — the signed index APT requests first.
#   - one pool object — a package. In run 47353917930 the indices were served
#     normally and only pool/*.deb 502'd, so an index-only probe would have
#     passed and the build would still have lost 13 minutes.
#
# What fails the build: 5xx, a timeout, a connection error, or an unparseable
# acquire failure. What does not: a 404 on the pool object, which means the
# probe path went stale (the package version it names is only valid for one
# snapshot), not that the service is down — so a UBUNTU_SNAPSHOT_ID bump can
# never be blocked by this probe. A 404 on the index is fatal: that path does
# not depend on the pin, so it means the snapshot id itself does not exist.
#
# The probe runs apt's own downloader (/usr/lib/apt/apt-helper), which is in
# every Ubuntu image, needs no package installed, and speaks HTTPS with the
# same acquire stack and options as the apt-get calls it precedes.
#
# Required environment:
#   UBUNTU_SNAPSHOT_ID         the pin, YYYYMMDDTHHMMSSZ
#   UBUNTU_SNAPSHOT_PROBE_PATH repository-relative path of the pool object,
#                              declared next to UBUNTU_SNAPSHOT_ID
# Optional:
#   VERSION_CODENAME             suite for the index probe (default: noble)
#   SNAPSHOT_PROBE_TIMEOUT       per-request seconds (default: 20)
#   SNAPSHOT_PROBE_INSECURE_TLS  1 before ca-certificates is installed
#   SNAPSHOT_PROBE_HOST          override the service host (tests)
#   SNAPSHOT_PROBE_FETCHER       override the downloader (tests)

set -uo pipefail

: "${UBUNTU_SNAPSHOT_ID:?UBUNTU_SNAPSHOT_ID must be set}"
: "${UBUNTU_SNAPSHOT_PROBE_PATH:?UBUNTU_SNAPSHOT_PROBE_PATH must be set}"

SNAPSHOT_HOST="${SNAPSHOT_PROBE_HOST:-snapshot.ubuntu.com}"
SNAPSHOT_BASE="https://${SNAPSHOT_HOST}/ubuntu/${UBUNTU_SNAPSHOT_ID}"
SNAPSHOT_CODENAME="${VERSION_CODENAME:-noble}"
PROBE_TIMEOUT="${SNAPSHOT_PROBE_TIMEOUT:-20}"
PROBE_FETCHER="${SNAPSHOT_PROBE_FETCHER:-/usr/lib/apt/apt-helper}"

APT_OPTIONS=(
    -o "Acquire::Retries=0"
    -o "Acquire::http::Timeout=${PROBE_TIMEOUT}"
    -o "Acquire::https::Timeout=${PROBE_TIMEOUT}"
    -o "APT::Sandbox::User=root"
)
if [[ "${SNAPSHOT_PROBE_INSECURE_TLS:-0}" == "1" ]]; then
    APT_OPTIONS+=(-o "Acquire::https::Verify-Peer=false")
fi

function probe_unavailable() {
    local status="$1" url="$2" output="$3"
    printf 'snapshot.ubuntu.com unavailable: %s %s\n' "$status" "$url" >&2
    printf '%s\n' "$output" >&2
    exit 1
}

# Classify one acquire failure. apt reports an HTTP failure as
# "E: Failed to fetch <url>  502  Bad Gateway [IP: ...]", so the status is the
# first token after the url - parsing it there and not anywhere in the message
# keeps the digits of the snapshot id, the package version and the server IP
# out of the answer.
function failure_status() {
    local url="$1" output="$2" exit_code="$3" remainder

    if (( exit_code == 124 )); then
        printf 'timeout'
        return 0
    fi

    remainder="${output##*"$url"}"
    if [[ "$remainder" =~ ^[[:space:]]*([1-5][0-9][0-9])[[:space:]] ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
    fi
    if [[ "$output" == *"timed out"* || "$output" == *"Timeout"* ]]; then
        printf 'timeout'
        return 0
    fi
    printf 'connection error'
}

# kind=index: any failure is fatal, a 404 included - the index path does not
# depend on the pin, so a 404 means UBUNTU_SNAPSHOT_ID does not exist.
# kind=pool: a 404 is a stale probe path, which must not fail the build.
function probe_url() {
    local kind="$1" url="$2" destination output exit_code status

    destination="$(mktemp -t snapshot-probe.XXXXXXXX)"
    output="$(timeout "$((PROBE_TIMEOUT + 5))" \
        "$PROBE_FETCHER" "${APT_OPTIONS[@]}" download-file "$url" "$destination" 2>&1)"
    exit_code=$?
    rm -f "$destination"

    if (( exit_code == 0 )); then
        echo "snapshot probe ok: $url"
        return 0
    fi

    status="$(failure_status "$url" "$output" "$exit_code")"
    if [[ "$kind" == "pool" && "$status" == "404" ]]; then
        echo "WARNING: snapshot probe path is stale (404): $url" >&2
        echo "WARNING: bump UBUNTU_SNAPSHOT_PROBE_PATH next to UBUNTU_SNAPSHOT_ID" >&2
        return 0
    fi
    probe_unavailable "$status" "$url" "$output"
}

if [[ ! -x "$PROBE_FETCHER" ]]; then
    echo "snapshot preflight cannot run: $PROBE_FETCHER is not executable" >&2
    exit 1
fi

probe_url index "${SNAPSHOT_BASE}/dists/${SNAPSHOT_CODENAME}/InRelease"
probe_url pool "${SNAPSHOT_BASE}/${UBUNTU_SNAPSHOT_PROBE_PATH}"
