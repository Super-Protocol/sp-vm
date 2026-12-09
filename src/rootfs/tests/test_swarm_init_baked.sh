#!/usr/bin/env bash

# SUP-983: swarm-init decides, for every private runtime artifact, between the
# copy built into the image and a runtime download. Both halves of that
# decision are load-bearing and neither is observable from a node without a
# full cluster, so both run here against a fixture tree with stubbed curl,
# podman, pip3 and systemctl.
#
# The two shapes under test are the only two that exist:
#
#   no tags.*, no github.token  the one-click shape. Nothing may be fetched,
#                               the built-in binaries must land in place, and
#                               every image tag must come from the image.
#   every tags.* set            the shape cluster.sh, OpenStack, GCP and bare
#                               metal render today (D6). It must behave exactly
#                               as it did before: everything downloaded,
#                               nothing imported from disk.
#
# The second one is the regression guard. An image that quietly preferred its
# built-in swarm-db over the version an operator pinned would be a silent
# component downgrade on every existing cluster.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
if [[ -n "${SP_SWARM_INIT_TEST_INSTALLED_ROOT:-}" ]]; then
    bin_dir="$SP_SWARM_INIT_TEST_INSTALLED_ROOT/usr/local/bin"
else
    bin_dir="$repository_root/src/rootfs/files/configs/usr/local/bin"
fi
# The baked root is always a fixture, never the real one from the image: the
# real archives are gigabytes, and what this suite tests is the decision, not
# the bytes. install_baked_artifacts.sh asserts the real layout at build time.
swarm_init="$bin_dir/swarm-init.sh"
images_load="$bin_dir/swarm-images-load.sh"

[[ -r "$swarm_init" ]] || { echo "FAIL: $swarm_init is missing" >&2; exit 1; }
[[ -r "$images_load" ]] || { echo "FAIL: $images_load is missing" >&2; exit 1; }

test_root="$(mktemp -d -t sp-swarm-init-baked.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

failures=0
fail() {
    echo "FAIL: $*" >&2
    failures=$(( failures + 1 ))
}

# The five images the build bakes. swarm-gatekeeper backs two tags.
baked_image_names=(swarm-node swarm-gatekeeper swarm-cloud-backend swarm-cloud-ui auth-service)
baked_tag="pin-testimage"
baked_swarm_db="v9.9.9"
baked_host_agent="release-pin-testagent"
baked_sdk="sdk-pin-testsdk"
baked_pki="v9.9.9-pki"

# --- fixtures -----------------------------------------------------------------

make_baked_root() {
    local root="$1"
    mkdir -p "$root/bin" "$root/etc" "$root/images/store/blobs/sha256"
    printf '#!/bin/sh\necho baked-swarm-db\n' > "$root/bin/swarm-db-linux-amd64"
    printf '#!/bin/sh\necho baked-host-agent\n' > "$root/bin/swarm-host-agent"
    chmod 0755 "$root/bin/swarm-db-linux-amd64" "$root/bin/swarm-host-agent"
    printf 'socketPath: /var/run/swarm-agent.sock\n' > "$root/etc/host-agent.yaml"
    # One shared OCI layout whose refs are the package names, as the build
    # writes it. swarm-node and swarm-cloud-backend deliberately carry the same
    # digest: after SUP-987 they are one image under two package names.
    printf '{"imageLayoutVersion":"1.0.0"}\n' > "$root/images/store/oci-layout"
    python3 -I -c '
import json, sys
names = sys.argv[2:]
shared = "sha256:" + "a" * 64
own = {n: ("sha256:" + format(i, "064x")) for i, n in enumerate(names, start=1)}
manifests = [
    {
        "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "digest": shared if n in ("swarm-node", "swarm-cloud-backend") else own[n],
        "size": 1023,
        "annotations": {"org.opencontainers.image.ref.name": n},
    }
    for n in names
]
json.dump({"schemaVersion": 2, "manifests": manifests}, open(sys.argv[1], "w"))
' "$root/images/store/index.json" "${baked_image_names[@]}"
    cat > "$root/versions.env" <<ENV
BAKED_SWARM_DB_VERSION=${baked_swarm_db}
BAKED_HOST_AGENT_VERSION=${baked_host_agent}
BAKED_SDK_VERSION=${baked_sdk}
BAKED_IMAGE_TAG=${baked_tag}
BAKED_PKI_AUTHORITY_VERSION=${baked_pki}
ENV
}

# The release assets a downloading run must find, laid out exactly as the real
# ones are: swarm-db bare at the archive root, the host agent one level down.
make_download_assets() {
    local dir="$1" stage
    mkdir -p "$dir"
    stage="$(mktemp -d)"
    printf '#!/bin/sh\necho downloaded-swarm-db\n' > "$stage/swarm-db"
    chmod 0755 "$stage/swarm-db"
    tar czf "$dir/swarm-db-v1.2.3-linux-amd64.tar.gz" -C "$stage" swarm-db
    rm -rf "$stage"

    stage="$(mktemp -d)"
    mkdir -p "$stage/swarm-host-agent-develop-linux-amd64"
    printf '#!/bin/sh\necho downloaded-host-agent\n' \
        > "$stage/swarm-host-agent-develop-linux-amd64/swarm-host-agent"
    chmod 0755 "$stage/swarm-host-agent-develop-linux-amd64/swarm-host-agent"
    printf 'socketPath: /var/run/downloaded.sock\n' \
        > "$stage/swarm-host-agent-develop-linux-amd64/host-agent.yaml"
    tar czf "$dir/swarm-host-agent-release-v1.2.3-linux-amd64.tar.gz" \
        -C "$stage" swarm-host-agent-develop-linux-amd64
    rm -rf "$stage"

    stage="$(mktemp -d)"
    printf 'name = "provision-plugin-sdk"\n' > "$stage/pyproject.toml"
    tar czf "$dir/provision-plugin-sdk-v1.2.3.tar.gz" -C "$stage" pyproject.toml
    rm -rf "$stage"

    # One swarm-service bundle plus the index that points at it. The index is
    # written after the zip because it carries the zip's sha256.
    stage="$(mktemp -d)"
    mkdir -p "$stage/pkg"
    printf 'name: knot\n' > "$stage/pkg/manifest.yaml"
    printf 'print("knot")\n' > "$stage/pkg/main.py"
    # python3 rather than zip(1): the suite runs wherever the rootfs tests run,
    # and python3 is the one of the two that is always there.
    python3 -I -c 'import sys, zipfile, pathlib
src, out = pathlib.Path(sys.argv[1]), sys.argv[2]
with zipfile.ZipFile(out, "w") as z:
    for f in sorted(src.iterdir()):
        z.write(f, f.name)' "$stage/pkg" "$dir/knot.zip"
    rm -rf "$stage"
    local zip_sha
    zip_sha="$(sha256sum "$dir/knot.zip" | cut -d' ' -f1)"
    printf '{"services":[{"name":"knot","file":"knot.zip","sha256":"%s"}]}\n' \
        "$zip_sha" > "$dir/index.json"
}

# curl stub: answers the release-asset API, the asset download and the
# GitHub Pages service bundle, and records every call. Anything it does not
# recognise is a failure, not a silent 200 - an unrecognised URL would
# otherwise look like a passing test.
make_stubs() {
    local stub_dir="$1" assets="$2" log_dir="$3"
    mkdir -p "$stub_dir"

    cat > "$stub_dir/curl" <<STUB
#!/usr/bin/env bash
set -uo pipefail
assets="$assets"
log="$log_dir/curl.log"
STUB
    cat >> "$stub_dir/curl" <<'STUB'
dest=""
url=""
prev=""
for arg in "$@"; do
    case "$prev" in
        -o) dest="$arg" ;;
    esac
    case "$arg" in
        http*) url="$arg" ;;
    esac
    prev="$arg"
done
printf '%s\n' "$url" >> "$log"
emit() { if [ -n "$dest" ]; then cat > "$dest"; else cat; fi; }
copy() { if [ -n "$dest" ]; then cp "$1" "$dest"; else cat "$1"; fi; }
case "$url" in
    *api.github.com/repos/Super-Protocol/swarm-db/releases/tags/*)
        emit <<'JSON'
{"assets":[{"name":"swarm-db-v1.2.3-linux-amd64.tar.gz","id":11}]}
JSON
        ;;
    *api.github.com/repos/Super-Protocol/swarm-cloud/releases/tags/release-v1.2.3)
        emit <<'JSON'
{"assets":[{"name":"swarm-host-agent-release-v1.2.3-linux-amd64.tar.gz","id":22}]}
JSON
        ;;
    *api.github.com/repos/Super-Protocol/swarm-cloud/releases/tags/sdk-v1.2.3)
        emit <<'JSON'
{"assets":[{"name":"provision-plugin-sdk-v1.2.3.tar.gz","id":33}]}
JSON
        ;;
    *releases/assets/11) copy "$assets/swarm-db-v1.2.3-linux-amd64.tar.gz" ;;
    *releases/assets/22) copy "$assets/swarm-host-agent-release-v1.2.3-linux-amd64.tar.gz" ;;
    *releases/assets/33) copy "$assets/provision-plugin-sdk-v1.2.3.tar.gz" ;;
    *swarm-cloud-services/*/index.json*) copy "$assets/index.json" ;;
    *swarm-cloud-services/*/knot.zip*) copy "$assets/knot.zip" ;;
    *)
        echo "curl stub: unexpected URL $url" >&2
        exit 22
        ;;
esac
STUB

    local tool
    for tool in podman systemctl pip3; do
        cat > "$stub_dir/$tool" <<STUB
#!/usr/bin/env bash
printf '%s\n' "$tool \$*" >> "$log_dir/commands.log"
# podman login reads the token from stdin; drain it so the writer cannot block.
if [ "\$1" = login ]; then cat >/dev/null; fi
exit 0
STUB
    done
    chmod 0755 "$stub_dir"/*
}

# --- the runner ---------------------------------------------------------------

# Runs swarm-init.sh against one config in its own tree and leaves the result
# in $case_root for the assertions.
run_swarm_init() {
    local case_name="$1" config_body="$2" with_baked="$3"
    case_root="$test_root/$case_name"
    rm -rf "$case_root"
    mkdir -p "$case_root"/{sp/swarm,bin,etc/swarm,etc/swarm-services,stubs,log}
    printf '%s' "$config_body" > "$case_root/sp/swarm/config.yaml"
    make_download_assets "$case_root/assets"
    make_stubs "$case_root/stubs" "$case_root/assets" "$case_root/log"
    baked_root="$case_root/baked"
    if [[ "$with_baked" == baked ]]; then
        make_baked_root "$baked_root"
    fi
    PATH="$case_root/stubs:$PATH" \
    SWARM_INIT_CONFIG="$case_root/sp/swarm/config.yaml" \
    SWARM_INIT_BIN_DIR="$case_root/bin" \
    SWARM_INIT_ETC_SWARM="$case_root/etc/swarm" \
    SWARM_INIT_SERVICES_DIR="$case_root/etc/swarm-services" \
    SWARM_INIT_BAKED_ROOT="$baked_root" \
        bash "$swarm_init" > "$case_root/log/swarm-init.log" 2>&1
    init_status=$?
}

env_value() {
    sed -n "s/^$2=//p" "$1" | tail -n1
}

assert_contains() {
    grep -q -- "$2" "$1" || fail "$3"
}

assert_absent() {
    ! grep -q -- "$2" "$1" || fail "$3"
}

# Config shapes. The one-click shape is literally what the ADR says a customer
# config reduces to: domains and the swarm_db section, and not one credential.
one_click_config='swarm_db:
  node_name: ""
  bootstrap: true
base_domain: "example.com"
swarm_domain: "swarm.example.com"
pki_domain: "ca.swarm.example.com"
'

# Today'"'"'s shape: every tags.* entry and a token, as cluster_config.py and
# spvm_cloud.py render it.
operator_config='github:
  token: "ghp_operator_token"

tags:
  swarm_db: "v1.2.3"
  host_agent: "host-agent-v1.2.3"
  swarm_node: "operator-node"
  sdk: "v1.2.3"
  services: "operator-services"
  swarm_cloud_api: "operator-api"
  swarm_cloud_ui: "operator-ui"
  auth_service: "operator-auth"
  pki_authority: "operator-pki"
  gatekeeper_s3_image: "operator-gk-s3"
  gatekeeper_harbor_image: "operator-gk-harbor"

swarm_db:
  bootstrap: true
powerdns_api_url: "http://ns1.example.com:8081"
powerdns_api_key: "pdns-key"
base_domain: "example.com"
'

# --- case 1: the one-click shape on an image that carries the built-ins -------

run_swarm_init one-click "$one_click_config" baked
(( init_status == 0 )) \
    || fail "one-click: swarm-init failed ($init_status): $(tail -3 "$case_root/log/swarm-init.log")"

# Nothing may be fetched, and no registry login may be attempted.
[[ ! -s "$case_root/log/curl.log" ]] \
    || fail "one-click: curl was called: $(tr '\n' ' ' < "$case_root/log/curl.log")"
if [[ -s "$case_root/log/commands.log" ]]; then
    assert_absent "$case_root/log/commands.log" "podman login" \
        "one-click: a ghcr.io login was attempted with no token"
fi

# The built-in binaries have to be the ones in place. swarm-db.service is
# ConditionPathExists on this path, so a missing file is a node with no
# database and no error.
grep -q baked-swarm-db "$case_root/bin/swarm-db-linux-amd64" 2>/dev/null \
    || fail "one-click: the built-in swarm-db binary was not installed"
[[ -x "$case_root/bin/swarm-db-linux-amd64" ]] \
    || fail "one-click: the installed swarm-db binary is not executable"
grep -q baked-host-agent "$case_root/bin/swarm-host-agent" 2>/dev/null \
    || fail "one-click: the built-in swarm-host-agent binary was not installed"
[[ -s "$case_root/etc/swarm/host-agent.yaml" ]] \
    || fail "one-click: host-agent.yaml was not installed"
assert_contains "$case_root/log/commands.log" "systemctl enable swarm-host-agent.service" \
    "one-click: swarm-host-agent.service was never enabled"

# Every image tag must resolve to the built-in tag...
node_env="$case_root/etc/swarm/swarm-node.env"
agent_env="$case_root/etc/swarm/swarm-host-agent.env"
for pair in \
    "$node_env:SWARM_NODE_TAG" \
    "$node_env:SWARM_CLOUD_API_TAG" \
    "$node_env:SWARM_CLOUD_UI_TAG" \
    "$node_env:AUTH_SERVICE_TAG" \
    "$node_env:GATEKEEPER_S3_IMAGE" \
    "$node_env:GATEKEEPER_HARBOR_IMAGE" \
    "$agent_env:PKI_AUTHORITY_TAG"
do
    file="${pair%%:*}"; key="${pair#*:}"
    got="$(env_value "$file" "$key")"
    want="$baked_tag"
    # The PKI authority image is public, so its built-in default is a version
    # to pull rather than an archive to import.
    [[ "$key" == PKI_AUTHORITY_TAG ]] && want="$baked_pki"
    [[ "$got" == "$want" ]] \
        || fail "one-click: ${key}='${got}', expected '${want}'"
done

# ...and every archive behind those tags must be queued for import, once each.
list="$case_root/etc/swarm/baked-images"
[[ -s "$list" ]] || fail "one-click: no import list was written"
want_count=${#baked_image_names[@]}
got_count="$(grep -c . "$list" 2>/dev/null || true)"
[[ "$got_count" == "$want_count" ]] \
    || fail "one-click: import list has $got_count entries, expected $want_count"
[[ "$(sort -u "$list" | grep -c .)" == "$want_count" ]] \
    || fail "one-click: the import list repeats an archive"
for name in "${baked_image_names[@]}"; do
    grep -qx -- "$name" "$list" \
        || fail "one-click: ${name} is missing from the import list"
done
# Names, not paths: the images share one layout, so there is no per-image file
# to point at and a path here would mean the loader was still reading archives.
! grep -q '/' "$list" \
    || fail "one-click: the import list holds paths rather than image names: $(tr '\n' ' ' < "$list")"

# --- case 2: today'"'"'s operator shape, same image ---------------------------

run_swarm_init operator "$operator_config" baked
(( init_status == 0 )) \
    || fail "operator: swarm-init failed ($init_status): $(tail -3 "$case_root/log/swarm-init.log")"

# The pinned versions must be the ones installed, not the built-in ones.
grep -q downloaded-swarm-db "$case_root/bin/swarm-db-linux-amd64" 2>/dev/null \
    || fail "operator: tags.swarm_db=v1.2.3 did not install the downloaded binary"
grep -q downloaded-host-agent "$case_root/bin/swarm-host-agent" 2>/dev/null \
    || fail "operator: tags.host_agent did not install the downloaded binary"
assert_contains "$case_root/etc/swarm/host-agent.yaml" "downloaded.sock" \
    "operator: host-agent.yaml came from the image instead of the release"
assert_contains "$case_root/log/commands.log" "pip3 install" \
    "operator: tags.sdk did not install the downloaded SDK"
assert_contains "$case_root/log/commands.log" "podman login" \
    "operator: github.token did not produce a ghcr.io login"
[[ -s "$case_root/etc/swarm-services/knot/manifest.yaml" ]] \
    || fail "operator: tags.services did not install the service bundle"

# Every tag must be the operator's, and nothing may be imported from disk.
node_env="$case_root/etc/swarm/swarm-node.env"
agent_env="$case_root/etc/swarm/swarm-host-agent.env"
for pair in \
    "$node_env:SWARM_NODE_TAG:operator-node" \
    "$node_env:SWARM_CLOUD_API_TAG:operator-api" \
    "$node_env:SWARM_CLOUD_UI_TAG:operator-ui" \
    "$node_env:AUTH_SERVICE_TAG:operator-auth" \
    "$node_env:GATEKEEPER_S3_IMAGE:operator-gk-s3" \
    "$node_env:GATEKEEPER_HARBOR_IMAGE:operator-gk-harbor" \
    "$agent_env:PKI_AUTHORITY_TAG:operator-pki"
do
    file="${pair%%:*}"; rest="${pair#*:}"; key="${rest%%:*}"; want="${rest#*:}"
    got="$(env_value "$file" "$key")"
    [[ "$got" == "$want" ]] \
        || fail "operator: ${key}='${got}', expected the config's '${want}'"
done
[[ ! -s "$case_root/etc/swarm/baked-images" ]] \
    || fail "operator: images were queued for import although every tag is pinned: $(tr '\n' ' ' < "$case_root/etc/swarm/baked-images")"

# --- case 3: an image with no built-ins still demands the tags ----------------

run_swarm_init legacy-image "$one_click_config" bare
(( init_status != 0 )) \
    || fail "legacy-image: a config with no tags.* succeeded on an image that bakes nothing"
assert_contains "$case_root/log/swarm-init.log" "no built-in swarm-db binary" \
    "legacy-image: the failure does not say which component is missing"

# --- case 4: the importer turns the list into tagged images ------------------

load_root="$test_root/load"
mkdir -p "$load_root"/{etc/swarm,stubs,log}
make_baked_root "$load_root/baked"
printf '%s\n' swarm-node swarm-cloud-ui > "$load_root/etc/swarm/baked-images"
cat > "$load_root/stubs/podman" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PODMAN_LOG"
case "$1" in
    "image")  exit 1 ;;                      # nothing is present yet
    "pull")   echo "sha256:deadbeefcafe" ;;  # --quiet prints only the image ID
esac
exit 0
STUB
chmod 0755 "$load_root/stubs/podman"
PODMAN_LOG="$load_root/log/podman.log" \
SWARM_IMAGES_ETC_SWARM="$load_root/etc/swarm" \
SWARM_IMAGES_BAKED_ROOT="$load_root/baked" \
SWARM_IMAGES_LAYOUT="$load_root/baked/images/store" \
SWARM_IMAGES_PODMAN="$load_root/stubs/podman" \
    bash "$images_load" > "$load_root/log/load.log" 2>&1
load_status=$?
(( load_status == 0 )) \
    || fail "import: swarm-images-load failed ($load_status): $(tail -3 "$load_root/log/load.log")"
for name in swarm-node swarm-cloud-ui; do
    # One shared layout, addressed by ref - not an archive per image, which is
    # what made the rootfs pay for every shared layer five times (SUP-987).
    assert_contains "$load_root/log/podman.log" \
        "pull --quiet oci:$load_root/baked/images/store:${name}" \
        "import: ${name} was not imported from the shared layout"
    # The tag has to be the exact string swarm-init wrote into the env files,
    # because that is what swarm-node.service composes its reference from.
    assert_contains "$load_root/log/podman.log" \
        "tag sha256:deadbeefcafe ghcr.io/super-protocol/swarm-cloud/${name}:${baked_tag}" \
        "import: ${name} was not tagged with the built-in tag"
done
assert_absent "$load_root/log/podman.log" "auth-service" \
    "import: an archive that was not on the list got imported"

# An image already in the store must not be imported twice: the unit runs
# again on every systemctl start, and a re-import is minutes of disk work.
cat > "$load_root/stubs/podman" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PODMAN_LOG"
case "$1" in
    "image")  exit 0 ;;                      # everything is already present
    "pull")   echo "sha256:deadbeefcafe" ;;
esac
exit 0
STUB
chmod 0755 "$load_root/stubs/podman"
: > "$load_root/log/podman.log"
PODMAN_LOG="$load_root/log/podman.log" \
SWARM_IMAGES_ETC_SWARM="$load_root/etc/swarm" \
SWARM_IMAGES_BAKED_ROOT="$load_root/baked" \
SWARM_IMAGES_LAYOUT="$load_root/baked/images/store" \
SWARM_IMAGES_PODMAN="$load_root/stubs/podman" \
    bash "$images_load" > "$load_root/log/load2.log" 2>&1 \
    || fail "import: a re-run over an already-populated store failed"
assert_absent "$load_root/log/podman.log" "pull " \
    "import: an image already in the store was imported again"

if (( failures )); then
    echo "swarm-init baked-artifact suite: $failures failure(s)" >&2
    exit 1
fi
echo "swarm-init baked-artifact contract tests passed"
