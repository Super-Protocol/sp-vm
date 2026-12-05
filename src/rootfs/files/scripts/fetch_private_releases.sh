#!/bin/bash

# SUP-983: download the private GitHub release assets that get baked into the
# image, into /releases, using the build-time token at /run/secrets/github_token.
#
# The release-asset API, not the browser download URL: an internal repository
# answers the latter with a login page instead of a 404, and a checksum then
# reports that as a corrupt archive.
#
# Every record is attempted before the script gives up, and every failure names
# the repository and the HTTP status. A build token is scoped per repository and
# per permission, so one missing grant used to surface as a bare `curl exit 22`
# on one asset and hide the rest until the next hour-long build.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
TOKEN_FILE="${TOKEN_FILE:-/run/secrets/github_token}"
OUTPUT_DIR="${OUTPUT_DIR:-/releases}"

# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

[ -s "$TOKEN_FILE" ] \
    || { echo "no build token at $TOKEN_FILE: pass --secret id=github_token" >&2; exit 1; }
# All whitespace, not just newlines: a GitHub token contains none, and a
# secret pasted with a stray space or CR is rejected as HTTP 401 Bad
# Credentials - indistinguishable from a revoked token unless it is ruled out
# here.
token="$(tr -d '[:space:]' < "$TOKEN_FILE")"

mkdir -p "$OUTPUT_DIR"

# Echoes the HTTP status and leaves the body in $2.
api_get() {
    local url="$1" body="$2" accept="$3"
    curl -sSL \
        --retry 3 --retry-connrefused --retry-delay 2 \
        -H "Authorization: token ${token}" \
        -H "Accept: ${accept}" \
        -o "$body" \
        -w '%{http_code}' \
        "$url"
}

# Who the token is and what it may do. Both are answers GitHub gives for the
# token itself and neither is secret material - but without them a 404 cannot
# be localised, because "no repo scope" and "the account is not an org member"
# produce the identical status on an internal repository. One round trip here
# saves a build per guess.
describe_token_identity() {
    local file="$1" what="$2" token scopes login
    token="$(tr -d '[:space:]' < "$file")"
    scopes="$(curl -sSI -m 20 -H "Authorization: token ${token}" \
        https://api.github.com/rate_limit 2>/dev/null \
        | tr -d '\r' | sed -n 's/^[Xx]-[Oo][Aa]uth-[Ss]copes:[[:space:]]*//p')"
    login="$(curl -sS -m 20 -H "Authorization: token ${token}" \
        https://api.github.com/user 2>/dev/null | jq -r '.login // empty')"
    echo "  ${what} authenticates as: ${login:-<unknown>}" >&2
    if [ -n "$scopes" ]; then
        echo "  ${what} carries scopes: ${scopes}" >&2
    else
        echo "  ${what} reports no scopes (a fine-grained PAT or App token reports none here; a classic PAT always lists them)" >&2
    fi
}

# A 401 is the token string itself, not a grant, so the only useful thing to
# say about it is its shape - and that cannot be the value. A GitHub token has
# no whitespace in it, so surrounding whitespace is stripped above rather than
# reported; what is left is how long it is and which scheme it announces, which
# is enough to tell a truncated or mis-pasted secret from a revoked one.
# Printed only when something was actually rejected, so a healthy build says
# nothing about the credential at all.
describe_token() {
    local file="$1" what="$2" raw value scheme
    raw="$(cat "$file")"
    value="$(tr -d '[:space:]' < "$file")"
    if [ "${#raw}" -ne "${#value}" ]; then
        echo "  ${what}: the stored secret carries $(( ${#raw} - ${#value} )) whitespace character(s) around it - strip them where it is stored" >&2
    fi
    case "$value" in
        ghp_*)        scheme="classic PAT (ghp_)" ;;
        github_pat_*) scheme="fine-grained PAT (github_pat_) - CANNOT read ghcr" ;;
        gho_*)        scheme="OAuth app token (gho_)" ;;
        ghs_*)        scheme="Actions GITHUB_TOKEN (ghs_)" ;;
        ghu_*)        scheme="user-to-server token (ghu_)" ;;
        *_*)          scheme="unrecognised scheme ${value%%_*}_" ;;
        *)            scheme="no scheme prefix at all - not a GitHub token" ;;
    esac
    echo "  ${what}: ${#value} characters, ${scheme}" >&2
}

declare -a failures=()
note_failure() {
    failures+=("$1")
    echo "FAILED: $1" >&2
}

# A 401/403 is the token itself; a 404 on a repository a token cannot see is
# how GitHub hides existence, so it means "no grant for this repository" just
# as often as "wrong tag". Say both, because the reader has to check both.
explain() {
    local code="$1" owner_repo="$2" what="$3"
    case "$code" in
        401) echo "${what}: HTTP 401 - the build token is invalid or expired" ;;
        403) echo "${what}: HTTP 403 - the build token lacks permission on ${owner_repo}" ;;
        404) echo "${what}: HTTP 404 - either the build token has no read grant on ${owner_repo} (GitHub hides an unreadable repository as 404), or the tag/asset does not exist" ;;
        *)   echo "${what}: HTTP ${code}" ;;
    esac
}

body="$(mktemp)"
trap 'rm -f "$body"' EXIT

while read -r owner_repo release asset sha256; do
    [ -n "${owner_repo:-}" ] || continue
    baked_assert_sha256_pin "$sha256" "$asset"
    echo "fetching ${asset} from ${owner_repo}@${release}"

    code="$(api_get \
        "https://api.github.com/repos/${owner_repo}/releases/tags/${release}" \
        "$body" 'application/vnd.github+json')"
    if [ "$code" != 200 ]; then
        note_failure "$(explain "$code" "$owner_repo" "release ${owner_repo}@${release}")"
        continue
    fi

    asset_id="$(jq -r --arg name "$asset" \
        '.assets[]? | select(.name == $name) | .id' < "$body")"
    if [ -z "$asset_id" ] || [ "$asset_id" = "null" ]; then
        note_failure "asset ${asset} is not in ${owner_repo}@${release}; it has: $(jq -r '[.assets[]?.name] | join(", ")' < "$body")"
        continue
    fi

    code="$(api_get \
        "https://api.github.com/repos/${owner_repo}/releases/assets/${asset_id}" \
        "${OUTPUT_DIR}/${asset}" 'application/octet-stream')"
    if [ "$code" != 200 ]; then
        rm -f "${OUTPUT_DIR}/${asset}"
        note_failure "$(explain "$code" "$owner_repo" "asset ${asset} (id ${asset_id})")"
        continue
    fi

    if ! printf '%s  %s\n' "$sha256" "${OUTPUT_DIR}/${asset}" | sha256sum --check -; then
        # OUTPUT_DIR is a persistent cache for a local build, so an asset that
        # failed its pin must not be left where the next run could find it.
        rm -f "${OUTPUT_DIR}/${asset}"
        note_failure "${asset} does not match its pinned SHA-256"
    fi
done <<< "$RELEASE_ASSETS"

if [ "${#failures[@]}" -gt 0 ]; then
    echo >&2
    echo "${#failures[@]} baked release asset(s) could not be fetched:" >&2
    printf '  - %s\n' "${failures[@]}" >&2
    echo >&2
    if printf '%s\n' "${failures[@]}" | grep -q 'HTTP 40[34]'; then
        echo "The build token needs read access to EVERY repository above." >&2
        echo "Both are INTERNAL repositories, so a token reaches them only when its" >&2
        echo "account is a member of the Super-Protocol organisation AND the token" >&2
        echo "carries the repo scope. Either one missing reads as 404." >&2
        describe_token_identity "$TOKEN_FILE" "release-asset token"
    fi
    if printf '%s\n' "${failures[@]}" | grep -q 'HTTP 401'; then
        echo "A 401 is the token itself, not a grant - check it was stored whole:" >&2
        describe_token "$TOKEN_FILE" "release-asset token"
    fi
    exit 1
fi

echo "all baked release assets fetched and verified"
