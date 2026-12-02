#!/bin/bash

# SUP-983: install provision-plugin-sdk into the rootfs.
#
# Every provision plugin imports it (swarm-cloud services/openresty/main.py,
# services/dns-manager/main.py), it is on no package index, and nothing in this
# build used to install it - so the "built-in provision-plugin-sdk" that
# swarm-init.sh advertised when tags.sdk was empty did not exist. Installing it
# here rather than at boot makes that sentence true and costs the node nothing.
#
# The wheel is dependency-free pure Python, so --no-index --no-deps installs it
# with no network and no resolver.

set -euo pipefail

BUILDROOT="${BUILDROOT:-/buildroot}"
SDK_DIR="${SDK_DIR:-$BUILDROOT/files/configs/python/sdk}"

# shellcheck source=log.sh
source "$BUILDROOT/files/scripts/log.sh"
# shellcheck source=chroot.sh
source "$BUILDROOT/files/scripts/chroot.sh"
# shellcheck source=baked_artifacts.sh
source "$BUILDROOT/files/scripts/baked_artifacts.sh"

: "${OUTPUTDIR:?OUTPUTDIR is required}"

function install_provision_plugin_sdk() {
    log_info "installing provision-plugin-sdk ${SDK_RELEASE}"
    test -s "${SDK_DIR}/${SDK_ASSET}"
    cp "${SDK_DIR}/${SDK_ASSET}" "$OUTPUTDIR/tmp/${SDK_ASSET}"
    chroot "$OUTPUTDIR" python3 -m pip install \
        --break-system-packages \
        --disable-pip-version-check \
        --ignore-installed \
        --no-cache-dir \
        --no-compile \
        --no-deps \
        --no-index \
        "/tmp/${SDK_ASSET}"
    rm -f "$OUTPUTDIR/tmp/${SDK_ASSET}"
    chroot "$OUTPUTDIR" python3 -c 'import provision_plugin_sdk; print(provision_plugin_sdk.__file__)'
    log_info "provision-plugin-sdk installed successfully"
}

chroot_init
install_provision_plugin_sdk
chroot_deinit
