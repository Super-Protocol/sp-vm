#!/usr/bin/env bash

# SUP-983: install_baked_artifacts.sh writes the version record the node reads
# and asserts that every image the pin table names is really in the shared
# layout it just copied in.
#
# It runs in the image BUILDER, which has neither python3 nor jq. The first
# version used python3 and so failed at stage 164 of 212 of run 47439296186 -
# and, worse, reported "the shared layout has no such ref" when the layout was
# perfect and only the interpreter was missing. A false cause in a build log is
# expensive, so this suite covers both halves: that no interpreter is used, and
# that the check still tells a missing ref from a present one.

set -uo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd -- "$script_dir/../../.." && pwd)"
scripts_dir="$repository_root/src/rootfs/files/scripts"
script="$scripts_dir/install_baked_artifacts.sh"

[[ -r "$script" ]] || { echo "FAIL: $script is missing" >&2; exit 1; }

test_root="$(mktemp -d -t sp-baked-install.XXXXXXXX)"
trap 'rm -rf "$test_root"' EXIT

failures=0
fail() { echo "FAIL: $*" >&2; failures=$(( failures + 1 )); }
assert_in() { [[ "$1" == *"$2"* ]] || fail "$3: expected '$2' in:
$1"; }
assert_not_in() { [[ "$1" != *"$2"* ]] || fail "$3: did not expect '$2' in:
$1"; }

names=(swarm-node swarm-gatekeeper swarm-cloud-backend swarm-cloud-ui auth-service)

# A rootfs with the artifacts in place, and a layout index holding $* as refs.
make_output_root() {
    local root="$1" style="$2"; shift 2
    local target="$root/usr/local/lib/swarm-baked"
    rm -rf "$root"
    mkdir -p "$target/bin" "$target/etc" "$target/images/store/blobs/sha256"
    printf 'db\n' > "$target/bin/swarm-db-linux-amd64"
    printf 'ha\n' > "$target/bin/swarm-host-agent"
    printf 'socketPath: /var/run/swarm-agent.sock\n' > "$target/etc/host-agent.yaml"
    printf '{"imageLayoutVersion":"1.0.0"}\n' > "$target/images/store/oci-layout"

    local index="$target/images/store/index.json" first=1 ref
    if [[ "$style" == pretty ]]; then
        # skopeo writes compact JSON, but an index that has been reformatted by
        # hand or by another tool must not break the check.
        {
            printf '{\n  "schemaVersion": 2,\n  "manifests": [\n'
            for ref in "$@"; do
                (( first )) || printf ',\n'
                first=0
                printf '    {\n      "digest": "sha256:%064d",\n      "annotations": {\n        "org.opencontainers.image.ref.name": "%s"\n      }\n    }' 0 "$ref"
            done
            printf '\n  ]\n}\n'
        } > "$index"
    else
        {
            printf '{"schemaVersion":2,"manifests":['
            for ref in "$@"; do
                (( first )) || printf ','
                first=0
                printf '{"digest":"sha256:%064d","annotations":{"org.opencontainers.image.ref.name":"%s"}}' 0 "$ref"
            done
            printf ']}'
        } > "$index"
    fi
}

# A python3 and a jq that scream if the script reaches for them. The builder
# stage has neither, so using one is the defect this stub detects.
make_interpreter_traps() {
    local dir="$1" tool
    mkdir -p "$dir"
    for tool in python3 python jq; do
        cat > "$dir/$tool" <<STUB
#!/usr/bin/env bash
echo "FORBIDDEN: install_baked_artifacts.sh called ${tool}, which the image builder does not have" >&2
exit 127
STUB
        chmod 0755 "$dir/$tool"
    done
}

run_install() {
    local root="$1"
    local buildroot="$test_root/buildroot"
    mkdir -p "$buildroot/files/scripts"
    cp "$repository_root/src/general/files/scripts/log.sh" "$buildroot/files/scripts/"
    cp "$scripts_dir/baked_artifacts.sh" "$buildroot/files/scripts/"
    env PATH="$test_root/traps:/usr/bin:/bin" \
        BUILDROOT="$buildroot" \
        OUTPUTDIR="$root" \
        bash "$script" 2>&1
}

make_interpreter_traps "$test_root/traps"

# --- the layout the build actually produces ----------------------------------

root="$test_root/ok"
make_output_root "$root" compact "${names[@]}"
out="$(run_install "$root")"
status=$?
(( status == 0 )) || fail "complete layout: the install failed ($status): $out"
assert_not_in "$out" "FORBIDDEN" \
    "complete layout: the script used an interpreter the builder does not have"
assert_not_in "$out" "command not found" \
    "complete layout: the script reached for a missing tool"
versions="$root/usr/local/lib/swarm-baked/versions.env"
for key in BAKED_SWARM_DB_VERSION BAKED_HOST_AGENT_VERSION BAKED_SDK_VERSION \
           BAKED_IMAGE_TAG BAKED_PKI_AUTHORITY_VERSION; do
    grep -q "^${key}=." "$versions" 2>/dev/null \
        || fail "complete layout: versions.env has no value for ${key}"
done
[[ -x "$root/usr/local/lib/swarm-baked/bin/swarm-db-linux-amd64" ]] \
    || fail "complete layout: the swarm-db binary was left non-executable"

# An index that has been reformatted must still match.
root="$test_root/pretty"
make_output_root "$root" pretty "${names[@]}"
out="$(run_install "$root")"
(( $? == 0 )) || fail "pretty-printed index: the install failed: $out"
assert_not_in "$out" "FORBIDDEN" "pretty-printed index: an interpreter was used"

# --- a ref the pin table names but the layout lacks --------------------------

root="$test_root/missing"
make_output_root "$root" compact swarm-node swarm-gatekeeper swarm-cloud-backend swarm-cloud-ui
out="$(run_install "$root")"
(( $? != 0 )) || fail "missing ref: the install succeeded with auth-service absent from the index"
assert_in "$out" "auth-service" "missing ref: the absent ref is not named"
assert_in "$out" "index.json has no ref by that name" \
    "missing ref: the message does not say where it looked"
assert_not_in "$out" "FORBIDDEN" "missing ref: an interpreter was used"

# --- a name that is only a prefix of a present one ---------------------------

# "swarm-node" must NOT be satisfied by "swarm-node-extra": a substring match
# would pass here and ship an image whose node pulls a ref that resolves to
# nothing.
root="$test_root/prefix"
make_output_root "$root" compact swarm-node-extra swarm-gatekeeper swarm-cloud-backend swarm-cloud-ui auth-service
out="$(run_install "$root")"
(( $? != 0 )) || fail "prefix collision: 'swarm-node' was matched by 'swarm-node-extra'"
assert_in "$out" "swarm-node" "prefix collision: the unmatched ref is not named"

if (( failures )); then
    echo "baked-artifact install suite: $failures failure(s)" >&2
    exit 1
fi
echo "baked-artifact install contract tests passed"
