#!/usr/bin/env bash

# Unit tests for general/files/scripts/snapshot_preflight.sh.
#
# The probe exists so that an outage of snapshot.ubuntu.com costs seconds
# instead of the 25 minutes two SUP-983 release builds lost to it. What it
# must get right is the classification: a 5xx, a timeout or a connection
# error has to stop the build with the status in the message, while a 404 on
# the pool object - a probe path left behind by a UBUNTU_SNAPSHOT_ID bump -
# must not. These cases are pinned against a stubbed apt-helper, so they run
# with no network at all.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
preflight="$repository_root/src/general/files/scripts/snapshot_preflight.sh"

test_root="$(mktemp -d -t snapshot-preflight.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

export UBUNTU_SNAPSHOT_ID="20260714T000000Z"
export UBUNTU_SNAPSHOT_PROBE_PATH="pool/main/a/adduser/adduser_3.137ubuntu1_all.deb"
export SNAPSHOT_PROBE_FETCHER="$test_root/apt-helper"
index_url="https://snapshot.ubuntu.com/ubuntu/${UBUNTU_SNAPSHOT_ID}/dists/noble/InRelease"
pool_url="https://snapshot.ubuntu.com/ubuntu/${UBUNTU_SNAPSHOT_ID}/${UBUNTU_SNAPSHOT_PROBE_PATH}"

failures=0

function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# $1: url substring the stub fails on ("" = every url)
# $2: apt-helper failure text, with @URL@ replaced by the requested url
# $3: how the stub behaves: "fail" (exit 100) or "hang" (sleep, never answer)
function make_fetcher() {
    local target="$1" message="$2" mode="${3:-fail}"
    cat > "$test_root/apt-helper" <<EOF
#!/usr/bin/env bash
url=""
for argument in "\$@"; do
    case "\$argument" in
        https://*) url="\$argument" ;;
    esac
done
if [[ -n "$target" && "\$url" != *"$target"* ]]; then
    exit 0
fi
if [[ "$mode" == "hang" ]]; then
    sleep 120
    exit 0
fi
printf '%s\n' "$message" | sed "s|@URL@|\$url|g" >&2
exit 100
EOF
    chmod +x "$test_root/apt-helper"
}

function run_preflight() {
    SNAPSHOT_PROBE_TIMEOUT="${SNAPSHOT_PROBE_TIMEOUT:-20}" \
        bash "$preflight" > "$test_root/stdout" 2> "$test_root/stderr"
}

function expect_unavailable() {
    local case_name="$1" expected_status="$2" expected_url="$3" exit_code

    run_preflight
    exit_code=$?
    if (( exit_code == 0 )); then
        fail "$case_name: the probe accepted the failure (exit 0)"
        return
    fi
    if ! grep -Fq "snapshot.ubuntu.com unavailable: ${expected_status} ${expected_url}" \
        "$test_root/stderr"; then
        fail "$case_name: expected 'unavailable: ${expected_status} ${expected_url}', got:
$(cat "$test_root/stderr")"
    fi
}

function expect_success() {
    local case_name="$1" exit_code

    run_preflight
    exit_code=$?
    if (( exit_code != 0 )); then
        fail "$case_name: the probe failed the build (exit $exit_code):
$(cat "$test_root/stderr")"
    fi
}

# A 500 and a 502 on the index are the two statuses the outage actually
# served. Both must name the status and the url, because that line is the
# whole diagnosis a release engineer gets.
make_fetcher "dists/noble/InRelease" 'E: Failed to fetch @URL@  500  Internal Server Error [IP: 185.125.189.69 443]
E: Download Failed'
expect_unavailable "index 500" 500 "$index_url"

make_fetcher "dists/noble/InRelease" 'E: Failed to fetch @URL@  502  Bad Gateway [IP: 185.125.189.69 443]
E: Download Failed'
expect_unavailable "index 502" 502 "$index_url"

# Run 47353917930 served every index normally and only 502'd on pool objects,
# which is why the pool object is probed at all.
make_fetcher "adduser" 'E: Failed to fetch @URL@  502  Bad Gateway [IP: 185.125.189.69 443]
E: Download Failed'
expect_unavailable "pool 502" 502 "$pool_url"

make_fetcher "dists/noble/InRelease" 'E: Failed to fetch @URL@  Connection timed out [IP: 185.125.189.69 443]
E: Download Failed'
expect_unavailable "reported timeout" timeout "$index_url"

# A service that accepts the connection and then answers nothing is the one
# failure mode no status code describes. The hard timeout has to end it.
make_fetcher "dists/noble/InRelease" "" hang
started="$SECONDS"
SNAPSHOT_PROBE_TIMEOUT=1 expect_unavailable "hung service" timeout "$index_url"
elapsed=$((SECONDS - started))
if (( elapsed > 30 )); then
    fail "hung service: the probe took ${elapsed}s, which defeats its purpose"
fi

make_fetcher "dists/noble/InRelease" 'E: Failed to fetch @URL@  Could not connect to snapshot.ubuntu.com:443 (0.0.0.0), connection refused
E: Download Failed'
expect_unavailable "connection refused" "connection error" "$index_url"

# A 404 on the pool object means the probe path names a package version that
# this snapshot does not carry - a stale path after a pin bump, not an outage.
# It warns and the build goes on.
make_fetcher "adduser" 'E: Failed to fetch @URL@  404  Not Found [IP: 185.125.189.69 443]
E: Download Failed'
expect_success "pool 404 is a warning"
if ! grep -Fq "WARNING: snapshot probe path is stale (404)" "$test_root/stderr"; then
    fail "pool 404: no warning on stderr:
$(cat "$test_root/stderr")"
fi

# The index path does not depend on the pin, so a 404 there means the snapshot
# id itself does not exist. That has to fail.
make_fetcher "dists/noble/InRelease" 'E: Failed to fetch @URL@  404  Not Found [IP: 185.125.189.69 443]
E: Download Failed'
expect_unavailable "index 404" 404 "$index_url"

# A healthy service: both probes succeed and nothing is reported.
make_fetcher "nothing-matches-this" 'E: Failed to fetch @URL@  500  Internal Server Error'
expect_success "healthy service"

# The suite in one place: a missing downloader must not look like a healthy
# service.
SNAPSHOT_PROBE_FETCHER="$test_root/does-not-exist" run_preflight
if (( $? == 0 )); then
    fail "missing downloader: the probe passed without probing anything"
fi

# A VERSION_CODENAME other than the default has to reach the index url, so the
# probe follows a suite bump instead of silently checking noble forever.
make_fetcher "dists/plucky/InRelease" 'E: Failed to fetch @URL@  503  Service Unavailable [IP: 185.125.189.69 443]
E: Download Failed'
VERSION_CODENAME=plucky expect_unavailable "codename override" 503 \
    "https://snapshot.ubuntu.com/ubuntu/${UBUNTU_SNAPSHOT_ID}/dists/plucky/InRelease"

if (( failures > 0 )); then
    echo "snapshot_preflight.sh: $failures case(s) failed" >&2
    exit 1
fi

echo "snapshot_preflight.sh: all cases passed"
