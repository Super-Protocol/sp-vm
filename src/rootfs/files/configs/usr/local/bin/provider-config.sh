#!/bin/bash
set -euo pipefail

# Populates /sp with the operator-supplied provider_config.
#
# Three delivery paths exist:
#   - on-premise: the initramfs already mounted a disk labelled provider_config
#     at /sp, so there is nothing to do here;
#   - GCP: credentials arrive as instance metadata and /sp is a live s3fs mount;
#   - Azure: userData carries the config, in one of two descriptor shapes, and
#     /sp (which lives on the encrypted state disk) is populated from it:
#       {"provider_config":{"url","sha256"}}  an archive in a storage account,
#         downloaded once and checked against the digest. What
#         scripts/azure/run_custom_conf_vm.sh and cluster.sh use;
#       {"provider_config":{"inline":{"<path>":"<base64>"}}}  the files
#         themselves, carried in userData. What the one-click ARM template uses
#         (scripts/azure/template, docs/09-self-assembly.md D7): once the config
#         holds no secret it needs no storage account, no SAS and no expiry, so
#         it cannot go missing before a reboot the way an archive can (SUP-343).
#         There is no digest because there is nothing to fetch - the bytes
#         travel inside the descriptor, and userData is as durable as the VM.

log() { echo "[provider-config] $*"; }
log_err() { echo "[provider-config] ERROR: $*" >&2; }

# These four are overridable only so src/rootfs/tests can exercise this script
# off a real VM; on a node they always resolve to the production paths.
SP_DIR="${SP_PROVIDER_CONFIG_SP_DIR:-/sp}"
PASSWD_FILE="${SP_PROVIDER_CONFIG_PASSWD_FILE:-/etc/passwd-s3fs}"
DMI_DIR="${SP_PROVIDER_CONFIG_DMI_DIR:-/sys/class/dmi/id}"
# /run is tmpfs, so the downloaded payload never touches unencrypted storage.
STAGE_ROOT="${SP_PROVIDER_CONFIG_STAGE_ROOT:-/run}"

IMDS_HOST="169.254.169.254"
AZURE_IMDS_COMPUTE="http://${IMDS_HOST}/metadata/instance/compute"
AZURE_CHASSIS_ASSET_TAG="7783-7084-3265-9085-8269-3286-77"
GCP_METADATA_URL="http://${IMDS_HOST}/computeMetadata/v1/instance/attributes"
GCP_META_HEADER="Metadata-Flavor: Google"

# A release guest has no SSH, and on an Azure confidential VM the serial console
# is empty - boot diagnostics returns only the UEFI screen clear. QA found
# (SUP-984) that a node whose /sp never gets populated therefore reports nothing
# but `node-serving:no-local-evidence` for the whole 1800s budget: the single
# failure this script exists to explain is the one nobody outside can see.
# :9180/api/v1/nodeHealth aggregates /run/sp-health/*.json, so publish there.
#
# `gate` is true while this unit still has work to do, which is what makes a
# terminal failure roll up to `blocked` - a state cluster.sh stops waiting on
# (SUP-376) instead of timing out. It is false once /sp is populated: this is a
# oneshot with RemainAfterExit, so it never publishes again, and a GATE record
# that stops being refreshed is read as stale, which would turn a healthy node
# `degraded` after ttl_sec. Nothing is left to gate on once the work is done.
#
# reason and reason_class are publisher-authored literals - the COMPOSED, never
# CAPTURED rule of sp-health-publish. No URL, path or descriptor goes in them:
# :9180 is unauthenticated and world-open.
SP_HEALTH_PUBLISH_CMD="${SP_HEALTH_PUBLISH:-/usr/local/bin/sp-health-publish}"
HEALTH_UNIT="provider-config.service"
# Three times the unit's RestartSec, so a record stays fresh across one retry.
HEALTH_TTL_SEC=180

# publish_health <attempting|ok|failed> <terminal> <gate> <reason-class> <reason>
publish_health() {
    [[ -x "$SP_HEALTH_PUBLISH_CMD" ]] || return 0
    "$SP_HEALTH_PUBLISH_CMD" \
        --unit "$HEALTH_UNIT" \
        --state "$1" \
        --terminal "$2" \
        --gate "$3" \
        --reason-class "$4" \
        --reason "$5" \
        --ttl-sec "$HEALTH_TTL_SEC" \
        || log_err "could not publish health state for ${HEALTH_UNIT}"
}

STAGE_DIR=""
cleanup() {
    if [[ -n "$STAGE_DIR" ]] && [[ -d "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
}
trap cleanup EXIT

dmi_value() {
    local path="${DMI_DIR}/$1"
    if [[ -r "$path" ]]; then
        tr -d '\0' <"$path" 2>/dev/null || true
    fi
}

# Both clouds answer on 169.254.169.254, so identify the platform offline via
# DMI first and never send one cloud's metadata header to the other. Keeping the
# happy path down to a single IMDS request also matters because
# pki_configure_helper.py detects "Azure confidential VM" with a 0.5s IMDS
# timeout and silently treats any failure as "not a CVM".
detect_cloud() {
    if [[ "$(dmi_value chassis_asset_tag)" == "$AZURE_CHASSIS_ASSET_TAG" ]]; then
        echo "azure"
        return 0
    fi
    if [[ "$(dmi_value sys_vendor)" == *Google* ]]; then
        echo "gcp"
        return 0
    fi

    log "DMI did not identify the platform, probing metadata services" >&2
    if curl -sf --max-time 3 -H 'Metadata: true' \
        "${AZURE_IMDS_COMPUTE}/azEnvironment?api-version=2021-02-01&format=text" \
        >/dev/null 2>&1; then
        echo "azure"
        return 0
    fi
    if curl -sf --max-time 3 -H "$GCP_META_HEADER" \
        "http://${IMDS_HOST}/computeMetadata/v1/instance/id" >/dev/null 2>&1; then
        echo "gcp"
        return 0
    fi
    return 0
}

do_azure() {
    local user_data descriptor

    user_data="$(curl -sf --max-time 10 -H 'Metadata: true' \
        "${AZURE_IMDS_COMPUTE}/userData?api-version=2021-01-01&format=text" || true)"
    if [[ -z "$user_data" ]]; then
        log_err "Azure userData is empty — no provider_config was supplied when the VM was created."
        log_err "Recreate the VM with scripts/azure/run_custom_conf_vm.sh, or redeploy the ARM template."
        publish_health failed true true userdata-empty \
            "this VM was created with no provider_config in userData, so it has no swarm configuration to boot from"
        exit 1
    fi

    descriptor="$(printf '%s' "$user_data" | base64 -d 2>/dev/null || true)"

    # /run is tmpfs, so a payload never touches unencrypted storage; /sp is on
    # the LUKS-encrypted state disk. Both shapes stage into the same directory
    # and are installed by the same code, so neither can populate /sp in a way
    # the other does not.
    umask 077
    STAGE_DIR="$(mktemp -d "${STAGE_ROOT}/provider-config.XXXXXX")"
    mkdir -p "${STAGE_DIR}/unpacked"

    if printf '%s' "$descriptor" | jq -e '.provider_config.inline | objects' >/dev/null 2>&1; then
        stage_inline "$descriptor"
    elif printf '%s' "$descriptor" | jq -e '.provider_config | has("url")' >/dev/null 2>&1; then
        stage_archive "$descriptor"
    else
        log_err "Azure userData carries no provider_config descriptor this image understands."
        log_err "Expected either {\"provider_config\":{\"url\",\"sha256\"}} (an archive in a"
        log_err "storage account) or {\"provider_config\":{\"inline\":{\"<path>\":\"<base64>\"}}}"
        log_err "(the files themselves)."
        log_err "If the descriptor is the inline shape, this image predates it: the script that"
        log_err "reads it is baked into the image, so the template has to pin a newer one."
        # Terminal: the image is signed and immutable, so no restart will teach
        # it a descriptor shape it was not built with. This is the exact failure
        # SUP-984's first paid QA run spent 46 minutes not being able to see.
        publish_health failed true true descriptor-unsupported \
            "userData carries a provider_config descriptor shape this image cannot read; pin an image that supports it"
        exit 1
    fi

    install_staged
}

# The config in userData itself. Every value is base64 so that a YAML document
# survives the trip through JSON unchanged, and every key is a path relative to
# /sp.
stage_inline() {
    local descriptor="$1" count path content target

    count="$(printf '%s' "$descriptor" | jq -r '.provider_config.inline | length')"
    if [[ "$count" -eq 0 ]]; then
        log_err "The inline provider_config descriptor is empty — this node would boot blank."
        publish_health failed true true inline-empty \
            "the inline provider_config descriptor in userData holds no files, so this node has no swarm configuration"
        exit 1
    fi
    log "Installing ${count} inline provider_config file(s) from userData"

    while IFS= read -r path; do
        # A path out of /sp would let whoever writes userData overwrite the
        # rootfs. Nothing legitimate needs one, so reject rather than sanitise.
        case "/${path}/" in
            "//"|*/../*)
                log_err "Refusing inline provider_config path '${path}': it must be a non-empty path relative to ${SP_DIR}, with no '..' component."
                publish_health failed true true inline-path-rejected \
                    "an inline provider_config path would have been written outside the config directory"
                exit 1 ;;
        esac
        case "$path" in
            /*)
                log_err "Refusing inline provider_config path '${path}': it must be relative to ${SP_DIR}, not absolute."
                publish_health failed true true inline-path-rejected \
                    "an inline provider_config path was absolute, not relative to the config directory"
                exit 1 ;;
        esac

        target="${STAGE_DIR}/unpacked/${path}"
        mkdir -p "$(dirname "$target")"
        content="$(printf '%s' "$descriptor" | jq -r --arg p "$path" '.provider_config.inline[$p]')"
        if ! printf '%s' "$content" | base64 -d >"$target" 2>/dev/null; then
            log_err "Inline provider_config file '${path}' is not valid base64 — refusing to write a truncated config."
            publish_health failed true true inline-undecodable \
                "an inline provider_config file in userData is not valid base64; writing it would truncate the configuration"
            exit 1
        fi
        log "  ${path} ($(wc -c <"$target") bytes)"
    done < <(printf '%s' "$descriptor" | jq -r '.provider_config.inline | keys_unsorted[]')
}

# The archive in a per-VM storage account, reached through a read-only SAS URL.
stage_archive() {
    local descriptor="$1" url sha256

    url="$(printf '%s' "$descriptor" | jq -r '.provider_config.url // empty' 2>/dev/null || true)"
    sha256="$(printf '%s' "$descriptor" | jq -r '.provider_config.sha256 // empty' 2>/dev/null || true)"
    if [[ -z "$url" ]] || [[ -z "$sha256" ]]; then
        log_err "Azure userData does not carry a provider_config descriptor (expected .provider_config.url and .sha256)."
        publish_health failed true true descriptor-unsupported \
            "the provider_config archive descriptor in userData is missing its url or its digest"
        exit 1
    fi

    log "Downloading provider_config archive"
    local http_code=""
    http_code="$(curl -sSL --max-time 300 --retry 3 --retry-delay 5 \
        -o "${STAGE_DIR}/payload.tar.gz" -w '%{http_code}' "$url" || true)"
    if [[ "$http_code" != "200" ]]; then
        # 404 = the blob is gone (storage lifecycle policy), 403 = the SAS
        # expired. Either way no retry can ever succeed, and this VM is now a
        # blank node: no /sp, so no swarm config, no PKI key material and no
        # /sp/authorized_keys. Say so unambiguously — from the outside the only
        # symptom is that :9443 never opens while :9180 keeps answering.
        case "$http_code" in
            404|403|410)
                log_err "UNRECOVERABLE: the provider_config archive is gone (HTTP ${http_code})."
                log_err "This node booted blank and cannot rejoin the swarm. Re-upload the archive with"
                log_err "  scripts/azure/run_custom_conf_vm.sh --vm <name> --refresh-provider-config"
                log_err "or replace the node. Retrying will not help."
                publish_health failed true true archive-gone \
                    "the provider_config archive this node re-downloads on every boot is gone; it booted blank and cannot rejoin"
                ;;
            *)
                log_err "Failed to download the provider_config archive (HTTP ${http_code:-none})."
                log_err "If this is transient the next retry succeeds; if it is 404/403 the archive"
                log_err "expired and the node must be re-armed with --refresh-provider-config."
                # Not terminal: the next restart may well succeed.
                publish_health failed false true archive-unreachable \
                    "the provider_config archive could not be downloaded; the next retry may succeed"
                ;;
        esac
        exit 1
    fi

    if ! printf '%s  %s\n' "$sha256" "${STAGE_DIR}/payload.tar.gz" \
        | sha256sum --check --strict --status; then
        log_err "provider_config archive failed the sha256 check — refusing to unpack it."
        publish_health failed true true archive-corrupt \
            "the provider_config archive does not match the digest in userData and was refused"
        exit 1
    fi

    tar -xzf "${STAGE_DIR}/payload.tar.gz" -C "${STAGE_DIR}/unpacked" --no-same-owner
}

# Populate /sp from the staging directory, and only from a complete one: a
# non-empty /sp is the idempotence guard, so a half-written /sp would
# permanently short-circuit every retry.
install_staged() {
    mkdir -p "$SP_DIR"
    cp -a "${STAGE_DIR}/unpacked/." "${SP_DIR}/"
    chown -R root:root "$SP_DIR"
    find "$SP_DIR" -type d -exec chmod 0755 {} +
    find "$SP_DIR" -type f -exec chmod 0644 {} +
    if [[ -f "${SP_DIR}/authorized_keys" ]]; then
        # sshd reads /sp/authorized_keys and enforces StrictModes.
        chmod 0400 "${SP_DIR}/authorized_keys"
    fi

    log "Provider config ready. Contents: $(ls "$SP_DIR" 2>/dev/null | head -10 | tr '\n' ' ')"
    publish_health ok false false ready \
        "the provider_config is in place and every service that reads it can start"
}

do_gcp() {
    local ACCESS_KEY SECRET_KEY BUCKET ENDPOINT S3_PATH S3FS_BUCKET

    ACCESS_KEY="$(curl -sf "${GCP_METADATA_URL}/s3-access-key" -H "${GCP_META_HEADER}" || true)"
    SECRET_KEY="$(curl -sf "${GCP_METADATA_URL}/s3-secret-key" -H "${GCP_META_HEADER}" || true)"
    BUCKET="$(curl -sf    "${GCP_METADATA_URL}/s3-bucket"     -H "${GCP_META_HEADER}" || true)"
    ENDPOINT="$(curl -sf  "${GCP_METADATA_URL}/s3-endpoint"   -H "${GCP_META_HEADER}" || true)"
    ENDPOINT="${ENDPOINT:-https://storage.googleapis.com}"
    S3_PATH="$(curl -sf   "${GCP_METADATA_URL}/s3-path"       -H "${GCP_META_HEADER}" || true)"

    if [[ -z "$ACCESS_KEY" || -z "$SECRET_KEY" || -z "$BUCKET" ]]; then
        log "S3 credentials not found in GCP metadata — /sp will remain empty."
        publish_health failed false true gcp-credentials-missing \
            "the instance metadata of this VM carries no provider_config storage credentials"
        exit 1
    fi

    mkdir -p "$SP_DIR"

    # Write s3fs credentials file
    printf '%s:%s\n' "${ACCESS_KEY}" "${SECRET_KEY}" > "${PASSWD_FILE}"
    chmod 600 "${PASSWD_FILE}"

    log "Mounting gs://${BUCKET}${S3_PATH} → ${SP_DIR} (endpoint: ${ENDPOINT})"

    # s3fs syntax for subdirectory: "BUCKET:/prefix" mounts only that prefix
    if [[ -n "${S3_PATH}" ]]; then
        S3FS_BUCKET="${BUCKET}:${S3_PATH}"
    else
        S3FS_BUCKET="${BUCKET}"
    fi

    s3fs "${S3FS_BUCKET}" "$SP_DIR" \
        -o url="${ENDPOINT}" \
        -o passwd_file="${PASSWD_FILE}" \
        -o use_path_request_style \
        -o compat_dir \
        -o ro \
        -o allow_other \
        -o nonempty \
        -o retries=5 \
        -o connect_timeout=30 \
        -o uid=0 \
        -o gid=0 \
        -o umask=0022 \
        -o logfile=/var/log/s3fs-provider-config.log

    log "Mounted OK. Contents: $(ls "$SP_DIR" 2>/dev/null | head -10 | tr '\n' ' ')"
    publish_health ok false false ready \
        "the provider_config is mounted and every service that reads it can start"
}

do_start() {
    local cloud

    if [[ -d "$SP_DIR" ]] && [[ -n "$(ls -A "$SP_DIR" 2>/dev/null)" ]]; then
        log "${SP_DIR} already exists and is not empty, nothing to do"
        publish_health ok false false ready \
            "the provider_config was already in place and every service that reads it can start"
        exit 0
    fi

    # Published before the work, not after it: everything below can hang on a
    # metadata service or a download, and a gate record that says "attempting"
    # is what makes the node report `booting` rather than looking finished.
    publish_health attempting false true pending \
        "reading the provider_config this VM was created with"

    cloud="$(detect_cloud)"
    case "$cloud" in
        azure) log "Detected Azure"; do_azure ;;
        gcp)   log "Detected GCP";   do_gcp ;;
        *)
            log_err "No provider_config disk and no supported metadata service — ${SP_DIR} will remain empty."
            publish_health failed true true no-platform \
                "this VM has no provider_config disk and no metadata service this image supports"
            exit 1
            ;;
    esac
}

# Only the GCP path leaves a FUSE mount behind; on the other paths /sp holds
# plain files that must survive a restart of the units that Requires= this one.
do_stop() {
    if mountpoint -q "$SP_DIR" 2>/dev/null; then
        fusermount -uz "$SP_DIR" || true
    fi
    exit 0
}

case "${1:-start}" in
    start) do_start ;;
    stop)  do_stop ;;
    *)
        log_err "Usage: $0 [start|stop]"
        exit 2
        ;;
esac
