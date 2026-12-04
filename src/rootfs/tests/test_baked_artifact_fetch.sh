#!/usr/bin/env bash

# SUP-983: the two build-time fetch scripts pick a credential and report what a
# missing grant was. Both halves only ever run inside an image build on a
# self-hosted runner, where the first version of this code cost two builds to
# say "exit code: 22" about one of three assets - so they are exercised here
# instead, against stubbed curl/jq/skopeo.
#
# The credential choice is the part worth pinning. Reading the private ghcr
# packages needs no issued token when each package grants Actions access to
# sp-vm: CI passes the job's own GITHUB_TOKEN as ghcr_token. If that selection
# silently fell back to the release-asset PAT, the build would still pass on a
# machine where that PAT happens to have read:packages and fail in CI, which is
# the failure this suite exists to prevent.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
scripts_dir="$repository_root/src/rootfs/files/scripts"

for required in baked_artifacts.sh fetch_private_releases.sh fetch_baked_images.sh; do
    [[ -r "$scripts_dir/$required" ]] || { echo "FAIL: $scripts_dir/$required is missing" >&2; exit 1; }
done

test_root="$(mktemp -d -t sp-baked-fetch.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

failures=0
fail() {
    echo "FAIL: $*" >&2
    failures=$(( failures + 1 ))
}

assert_in() {
    local haystack="$1" needle="$2" what="$3"
    [[ "$haystack" == *"$needle"* ]] \
        || fail "$what: expected to find '$needle' in:
$haystack"
}

assert_not_in() {
    local haystack="$1" needle="$2" what="$3"
    [[ "$haystack" != *"$needle"* ]] \
        || fail "$what: did not expect '$needle' in:
$haystack"
}

# --- stubs --------------------------------------------------------------------

# skopeo: records the password it was handed on login, and fails every copy, so
# the per-image failure report is what the assertions read.
make_skopeo_stub() {
    local dir="$1" login_rc="${2:-0}"
    mkdir -p "$dir"
    cat > "$dir/skopeo" <<STUB
#!/usr/bin/env bash
case "\$1" in
    login)
        # Real skopeo READS the authfile before writing it, so a zero-byte one
        # kills login with "unexpected end of JSON input" - which is how run
        # 47359827283 failed. The stub holds the script to the same contract.
        for a in "\$@"; do
            [ "\${prev:-}" = "--authfile" ] && authfile="\$a"
            prev="\$a"
        done
        if [ -n "\${authfile:-}" ] && [ -e "\$authfile" ] && [ ! -s "\$authfile" ]; then
            echo "stub skopeo: get credentials: unmarshaling JSON at \"\$authfile\": unexpected end of JSON input" >&2
            exit 1
        fi
        cat > "\$SKOPEO_LOGIN_PASSWORD_FILE"
        exit ${login_rc}
        ;;
    copy)
        echo "stub skopeo: refusing \$*" >&2
        exit 1
        ;;
esac
exit 0
STUB
    chmod 0755 "$dir/skopeo"
}

# curl: answers the release-tag lookup with a status per repository, so one
# missing grant can be asserted alongside two working ones.
make_curl_stub() {
    local dir="$1"
    mkdir -p "$dir"
    cat > "$dir/curl" <<'STUB'
#!/usr/bin/env bash
body=""
url=""
prev=""
for arg in "$@"; do
    [ "$prev" = "-o" ] && body="$arg"
    case "$arg" in http*) url="$arg" ;; esac
    prev="$arg"
done
case "$url" in
    *"/rate_limit")
        # curl -sSI: headers on stdout, and no status code appended.
        printf 'HTTP/2 200\r\nx-oauth-scopes: repo, read:packages\r\n\r\n'
        exit 0
        ;;
    *"/user")
        printf '{"login":"sp-build-bot","type":"User"}'
        exit 0
        ;;
    *"/repos/Super-Protocol/swarm-db/"*)
        : > "${body:-/dev/null}"
        printf '404'
        ;;
    *"/releases/tags/"*)
        cat > "${body:-/dev/stdout}" <<'JSON'
{"assets":[
  {"name":"swarm-host-agent-release-pin-7bb0838c-linux-amd64.tar.gz","id":7},
  {"name":"provision_plugin_sdk-1.0.0-py3-none-any.whl","id":7}
]}
JSON
        printf '200'
        ;;
    *"/releases/assets/7")
        printf 'not-the-pinned-bytes' > "${body:-/dev/stdout}"
        printf '200'
        ;;
    *)
        : > "${body:-/dev/null}"
        printf '500'
        ;;
esac
STUB
    chmod 0755 "$dir/curl"
}

run_images_fetch() {
    local case_dir="$1"; shift
    mkdir -p "$case_dir/bin" "$case_dir/out"
    make_skopeo_stub "$case_dir/bin" "${IMAGES_LOGIN_RC:-0}"
    env \
        PATH="$case_dir/bin:$PATH" \
        SKOPEO_LOGIN_PASSWORD_FILE="$case_dir/login-password" \
        BUILDROOT="$repository_root/src/rootfs" \
        OUTPUT_DIR="$case_dir/out" \
        "$@" bash "$scripts_dir/fetch_baked_images.sh" 2>&1
}

# --- the ghcr credential is the job token when CI supplies one ----------------

case_dir="$test_root/ghcr-prefers-job-token"
mkdir -p "$case_dir"
printf 'job-token-value' > "$case_dir/ghcr"
printf 'release-pat-value' > "$case_dir/pat"
out="$(run_images_fetch "$case_dir" \
    TOKEN_FILE="$case_dir/pat" GHCR_TOKEN_FILE="$case_dir/ghcr")"
assert_in "$out" "the dedicated registry credential (ghcr_token)" \
    "ghcr credential: the dedicated registry credential was not the one used"
# The login line must name the secret, not guess what it holds: CI has pointed
# ghcr_token at GITHUB_TOKEN and at a classic PAT at different times, and the
# script cannot tell which. (The failure guidance further down may still
# mention GITHUB_TOKEN - there it is explaining why that route cannot work.)
login_line="$(grep 'logging in to ghcr.io' <<<"$out" || true)"
assert_not_in "$login_line" "GITHUB_TOKEN" \
    "ghcr credential: the login line asserts what the secret holds, which it cannot know"
assert_in "$(cat "$case_dir/login-password" 2>/dev/null || true)" "job-token-value" \
    "ghcr credential: skopeo was handed the wrong token"
assert_not_in "$(cat "$case_dir/login-password" 2>/dev/null || true)" "release-pat-value" \
    "ghcr credential: the release-asset PAT reached the registry login"

# ...and the release-asset token only when there is no job token, because that
# route needs a classic PAT and the message has to say so.
case_dir="$test_root/ghcr-falls-back"
mkdir -p "$case_dir"
printf 'release-pat-value' > "$case_dir/pat"
out="$(run_images_fetch "$case_dir" \
    TOKEN_FILE="$case_dir/pat" GHCR_TOKEN_FILE="$case_dir/absent")"
assert_in "$out" "the release-asset credential (github_token)" \
    "ghcr fallback: the fallback credential was not announced"
assert_in "$(cat "$case_dir/login-password" 2>/dev/null || true)" "release-pat-value" \
    "ghcr fallback: skopeo was not handed the release-asset token"

case_dir="$test_root/ghcr-no-credential"
mkdir -p "$case_dir"
out="$(run_images_fetch "$case_dir" \
    TOKEN_FILE="$case_dir/absent" GHCR_TOKEN_FILE="$case_dir/absent")"
assert_in "$out" "no registry token" \
    "ghcr with no credential: the failure does not say what is missing"

# --- a package that cannot be read names both ways to fix it ------------------

case_dir="$test_root/ghcr-copy-fails"
mkdir -p "$case_dir"
printf 'job-token-value' > "$case_dir/ghcr"
out="$(run_images_fetch "$case_dir" \
    TOKEN_FILE="$case_dir/ghcr" GHCR_TOKEN_FILE="$case_dir/ghcr")"
# Every image is attempted, not just the first: ghcr grants are per package.
for name in swarm-node swarm-gatekeeper swarm-cloud-backend swarm-cloud-ui auth-service; do
    assert_in "$out" "ghcr.io/super-protocol/swarm-cloud/${name}: not readable" \
        "ghcr copy failure: ${name} is missing from the report"
done
# A half-written layout must not be left where a local build's cache would
# find it and look populated.
[[ ! -e "$case_dir/out/store" ]] \
    || fail "ghcr copy failure: a partial shared layout was left behind"
assert_in "$out" "5 baked container image(s) could not be copied" \
    "ghcr copy failure: the summary does not count every package"
assert_in "$out" "CLASSIC PAT carrying read:packages" \
    "ghcr copy failure: the credential the fix needs is not named"
# The failure must not send a reader at Manage Actions access: these packages
# inherit swarm-cloud's access, so GitHub offers no per-repository grant, and
# removing inheritance to get one overwrites what swarm-cloud's own builds and
# every user and team have today (SUP-983, CTO 2026-12-03).
assert_not_in "$out" "Manage Actions access" \
    "ghcr copy failure: the message still points at a route that is not available"

# --- a rejected token is told apart from a missing grant ----------------------

# The build hit HTTP 401 on all three assets with a freshly created PAT, which
# is "Bad credentials" - the token string, not its scopes. A secret stored with
# a stray space reads exactly like a revoked one unless the space is ruled out,
# so surrounding whitespace is stripped and the shape is reported.
case_dir="$test_root/releases-401"
mkdir -p "$case_dir/bin" "$case_dir/out"
mkdir -p "$case_dir/bin"
cat > "$case_dir/bin/curl" <<'STUB'
#!/usr/bin/env bash
body=""
prev=""
for arg in "$@"; do
    [ "$prev" = "-o" ] && body="$arg"
    # The token must reach curl with no whitespace around it.
    case "$arg" in
        "Authorization: token "*) printf '%s' "${arg#Authorization: token }" > "$TOKEN_SEEN_FILE" ;;
    esac
    prev="$arg"
done
: > "${body:-/dev/null}"
printf '401'
STUB
chmod 0755 "$case_dir/bin/curl"
printf '  ghp_%s 
' "$(printf 'a%.0s' {1..36})" > "$case_dir/pat"
out="$(env \
    PATH="$case_dir/bin:$PATH" \
    TOKEN_SEEN_FILE="$case_dir/token-seen" \
    BUILDROOT="$repository_root/src/rootfs" \
    TOKEN_FILE="$case_dir/pat" \
    OUTPUT_DIR="$case_dir/out" \
    bash "$scripts_dir/fetch_private_releases.sh" 2>&1)"

seen="$(cat "$case_dir/token-seen" 2>/dev/null || true)"
[[ "$seen" == "ghp_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]] \
    || fail "token whitespace: curl was handed '${seen}', not the stripped token"
assert_in "$out" "HTTP 401" "401: the status is not reported"
assert_in "$out" "the token itself, not a grant" \
    "401: it is not distinguished from a permission problem"
assert_in "$out" "40 characters, classic PAT (ghp_)" \
    "401: the token shape that would identify a truncated secret is not reported"
# The stray space is the single most likely cause and the cheapest to fix, so
# it is called out by name rather than left to be inferred from a length.
assert_in "$out" "carries 3 whitespace character(s) around it" \
    "401: surrounding whitespace in the stored secret was not reported"
# The shape is all that may be said about it.
assert_not_in "$out" "aaaaaaaa" "401: the token value leaked into the output"
# A grant problem must NOT claim the token is broken.
assert_not_in "$out" "read access to EVERY repository" \
    "401: a rejected token was reported as a missing grant as well"

# --- a release asset the token cannot see is reported as a missing grant ------

case_dir="$test_root/releases-404"
mkdir -p "$case_dir/bin" "$case_dir/out"
make_curl_stub "$case_dir/bin"
printf 'release-pat-value' > "$case_dir/pat"
out="$(env \
    PATH="$case_dir/bin:$PATH" \
    BUILDROOT="$repository_root/src/rootfs" \
    TOKEN_FILE="$case_dir/pat" \
    OUTPUT_DIR="$case_dir/out" \
    bash "$scripts_dir/fetch_private_releases.sh" 2>&1)"
assert_in "$out" "Super-Protocol/swarm-db" \
    "release 404: the unreadable repository is not named"
assert_in "$out" "HTTP 404" \
    "release 404: the status is not reported"
assert_in "$out" "no read grant" \
    "release 404: a 404 is not explained as a possible missing grant"
# The other two repositories must still have been attempted, or one missing
# grant hides the rest until the next build.
assert_in "$out" "swarm-host-agent" \
    "release 404: the run stopped at the first failure"
assert_in "$out" "provision_plugin_sdk" \
    "release 404: the run stopped before the last asset"
# One unreadable repository plus two assets whose bytes the stub corrupts: all
# three are reported, and the count is exact.
assert_in "$out" "3 baked release asset(s) could not be fetched" \
    "release failures: the summary does not count exactly the failures"

# A 404 on an internal repository has two causes with one status - no repo
# scope, or an account that is not an org member - so the report has to name
# the account and the scopes, or the reader cannot tell which. Learning that
# by elimination costs one build per guess.
assert_in "$out" "Both are INTERNAL repositories" \
    "release 404: the two causes of a 404 on an internal repo are not explained"
assert_in "$out" "authenticates as: sp-build-bot" \
    "release 404: the account behind the token is not named"
assert_in "$out" "carries scopes: repo, read:packages" \
    "release 404: the token's scopes are not reported"

# An asset that downloads but does not match its pin must fail, and must not be
# left in the output directory - which is a persistent cache for a local build.
assert_in "$out" "does not match its pinned SHA-256" \
    "release pin mismatch: a corrupt asset was not reported as a pin mismatch"
for kept in "$case_dir"/out/*; do
    [[ -e "$kept" ]] || continue
    fail "release pin mismatch: $(basename "$kept") failed its checksum and was kept"
done

if (( failures )); then
    echo "baked-artifact fetch suite: $failures failure(s)" >&2
    exit 1
fi
echo "baked-artifact fetch contract tests passed"
