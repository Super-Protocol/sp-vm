# syntax=docker/dockerfile:1-labs@sha256:7d49dad25a050e14338ba7028b0460243f9d911dedc160a8fe20c34738fef3af

### Start rootfs ###
FROM ubuntu:noble-20250714@sha256:a08e551cb33850e4740772b38217fc1796a66da2506d312abe51acda354ff061 AS rootfs_base

ARG UBUNTU_SNAPSHOT_ID=20260714T000000Z
ARG UBUNTU_SNAPSHOT_PROBE_PATH=pool/main/a/adduser/adduser_3.137ubuntu1_all.deb
ARG SOURCE_DATE_EPOCH=1783987200
ADD general/files/scripts/snapshot_preflight.sh /buildroot/files/scripts/
RUN snapshot_apt_options='-o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20' \
    && rm -f /etc/apt/sources.list.d/ubuntu.sources \
    && printf 'deb http://archive.ubuntu.com/ubuntu/ noble main\n' > /etc/apt/sources.list \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates \
    && printf '%s\n' \
        'deb http://archive.ubuntu.com/ubuntu/ noble main universe' \
        'deb http://archive.ubuntu.com/ubuntu/ noble-updates main universe' \
        'deb http://security.ubuntu.com/ubuntu/ noble-security main universe' \
        > /etc/apt/sources.list \
    && printf 'APT::Snapshot "%s";\nAPT::Get::Always-Include-Phased-Updates "true";\nAcquire::Languages "none";\nAcquire::Retries "12";\n' \
        "$UBUNTU_SNAPSHOT_ID" > /etc/apt/apt.conf.d/50snapshot \
    && /buildroot/files/scripts/snapshot_preflight.sh \
    && attempt=1 \
    && until apt-get update $snapshot_apt_options -o APT::Update::Error-Mode=any; do \
        if [ "$attempt" -ge 3 ]; then exit 1; fi; \
        echo "apt-get update failed (attempt ${attempt}), retrying in 15s"; \
        attempt=$((attempt + 1)); \
        sleep 15; \
    done \
    && DEBIAN_FRONTEND=noninteractive apt-get install $snapshot_apt_options \
        -y --no-install-recommends \
        wget gcc make build-essential debootstrap gettext \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ARG PROVIDER_CONFIG_DST=/sp
ARG VERSION_CODENAME=noble
ARG OUTPUTROOT=/output
ARG OUTPUTDIR=${OUTPUTROOT}/rootfs
ARG SP_VM_BUILD_TYPE=debug

WORKDIR /buildroot

ADD general/files/scripts/log.sh /buildroot/files/scripts/

# SUP-983: the debootstrap below is minutes of work, and only the stages that
# build the guest rootfs need it. Splitting it off leaves rootfs_base as what
# the stages that merely fetch and verify a pinned artifact actually use - apt
# pointed at the pinned snapshot, and nothing else - so --target on one of them
# is seconds rather than a whole base system.
FROM rootfs_base AS rootfs_base_debootstrapped
ADD rootfs/files/scripts/create_base_system.sh /buildroot/files/scripts/
ADD rootfs/files/configs/etc/resolv.conf /buildroot/files/configs/etc/resolv.conf
RUN /buildroot/files/scripts/create_base_system.sh

### Start low-level release assets ###
FROM rootfs_base_debootstrapped AS low_level_release_download
ARG LOW_LEVEL_RELEASE=sp-vm-low-level-v11
ARG LOW_LEVEL_SHA256SUMS=20a7234ea37c9e27cd53619bde7dbd49cfce3557cdca46257e89aa442e2a491a
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN set -eu; \
    [[ "$LOW_LEVEL_RELEASE" =~ ^sp-vm-low-level-v[0-9]+$ ]] \
        || { echo "Invalid LOW_LEVEL_RELEASE: $LOW_LEVEL_RELEASE" >&2; exit 1; }; \
    [[ "$LOW_LEVEL_SHA256SUMS" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "LOW_LEVEL_SHA256SUMS must contain the pinned SHA-256 of SHA256SUMS" >&2; exit 1; }; \
    base_url="https://github.com/Super-Protocol/sp-vm/releases/download/${LOW_LEVEL_RELEASE}"; \
    mkdir -p /low-level-release; \
    cd /low-level-release; \
    wget --https-only --output-document=SHA256SUMS "${base_url}/SHA256SUMS"; \
    printf '%s  %s\n' "$LOW_LEVEL_SHA256SUMS" SHA256SUMS | sha256sum --check -; \
    while read -r checksum filename extra; do \
        [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] && [[ -z "${extra:-}" ]] \
            || { echo "Invalid SHA256SUMS entry" >&2; exit 1; }; \
        case "$filename" in \
            vmlinuz|OVMF.fd|OVMF_AMD.fd|OVMF_TDX.fd|*.deb) ;; \
            *) echo "Unexpected low-level asset in SHA256SUMS: $filename" >&2; exit 1 ;; \
        esac; \
        wget --https-only --output-document="$filename" "${base_url}/${filename}"; \
    done < SHA256SUMS; \
    sha256sum --check SHA256SUMS

# A named BuildKit context called low_level_assets overrides this stage and may
# point directly to a flat local low-level export directory.
FROM scratch AS low_level_assets
COPY --from=low_level_release_download /low-level-release/ /

### Start swarm-db schema (GitHub Release from swarm-cloud) ###
FROM rootfs_base_debootstrapped AS swarm_db_schema_download
ARG SWARM_DB_SCHEMA_RELEASE=schema-v1.1.0
ARG SWARM_DB_SCHEMA_SHA256=cf20aa0329c0738c5995a7e3e36b1cc16f6714dfcd94ec795954e19430c76715
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN set -eu; \
    [[ "$SWARM_DB_SCHEMA_RELEASE" =~ ^schema-v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || { echo "Invalid SWARM_DB_SCHEMA_RELEASE: $SWARM_DB_SCHEMA_RELEASE" >&2; exit 1; }; \
    [[ "$SWARM_DB_SCHEMA_SHA256" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "SWARM_DB_SCHEMA_SHA256 must be a SHA-256 hex digest" >&2; exit 1; }; \
    mkdir -p /swarm-db-schema; \
    wget --https-only --output-document=/swarm-db-schema/schema.yaml \
        "https://github.com/Super-Protocol/swarm-cloud/releases/download/${SWARM_DB_SCHEMA_RELEASE}/schema.yaml"; \
    printf '%s  %s\n' "$SWARM_DB_SCHEMA_SHA256" /swarm-db-schema/schema.yaml | sha256sum --check -

# A named BuildKit context called swarm_db_schema overrides this stage and may
# point to a directory that contains schema.yaml (for local or private-repo builds).
FROM scratch AS swarm_db_schema
COPY --from=swarm_db_schema_download /swarm-db-schema/schema.yaml /schema.yaml

FROM rootfs_base_debootstrapped AS swarm_db_schema_validated
ARG SWARM_DB_SCHEMA_SHA256=cf20aa0329c0738c5995a7e3e36b1cc16f6714dfcd94ec795954e19430c76715
COPY --from=swarm_db_schema /schema.yaml /swarm-db-schema/schema.yaml
RUN set -eu; \
    test -s /swarm-db-schema/schema.yaml; \
    printf '%s  %s\n' "$SWARM_DB_SCHEMA_SHA256" /swarm-db-schema/schema.yaml | sha256sum --check -
### End swarm-db schema ###

### Start baked private runtime artifacts (SUP-983) ###
# A one-click Azure deployment must form a cluster from a provider config that
# carries no Super Protocol credential, so every private runtime artifact is
# fetched HERE, at image-build time, and installed into the rootfs. The build
# is handed a read-only token through a BuildKit secret, which never reaches a
# layer; the running node never holds a credential. `tags.*` and `github.token`
# survive untouched as optional overrides, so an operator config that sets them
# still downloads at runtime exactly as before.
#
# Nothing is published by any of this: swarm-cloud and swarm-db stay internal
# and the ghcr packages stay private. The pin table and the reasoning live in
# rootfs/files/scripts/baked_artifacts.sh; see docs/09-self-assembly.md D4.
#
# Two named BuildKit contexts replace the two download stages for a build that
# has the artifacts on disk instead of a token (scripts/build_image.sh):
#   --build-context swarm_private_releases=<dir with the release assets>
#   --build-context swarm_baked_images=<dir with the oci-archive tars>
# Both override paths are re-verified against the same pins.
FROM rootfs_base AS swarm_private_release_download
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl jq \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*
ADD rootfs/files/scripts/baked_artifacts.sh /buildroot/files/scripts/
ADD rootfs/files/scripts/fetch_private_releases.sh /buildroot/files/scripts/
RUN --mount=type=secret,id=github_token,required=true \
    bash /buildroot/files/scripts/fetch_private_releases.sh

FROM scratch AS swarm_private_releases
COPY --from=swarm_private_release_download /releases/ /

FROM rootfs_base AS swarm_private_releases_validated
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ADD rootfs/files/scripts/baked_artifacts.sh /buildroot/files/scripts/
ADD rootfs/files/scripts/validate_private_releases.sh /buildroot/files/scripts/
COPY --from=swarm_private_releases / /releases/
RUN bash /buildroot/files/scripts/validate_private_releases.sh

# Both the copy and the re-verification need skopeo and nothing else, so it is
# installed once here rather than in each. Two installs doubled the exposure to
# a degraded archive, and that is what failed run 47353917930 - the release
# assets were already fetched and verified by then.
FROM rootfs_base AS skopeo_base
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends skopeo \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

FROM skopeo_base AS swarm_image_download
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ADD rootfs/files/scripts/baked_artifacts.sh /buildroot/files/scripts/
ADD rootfs/files/scripts/fetch_baked_images.sh /buildroot/files/scripts/
# ghcr_token is optional so a local build can pass one credential. CI passes a
# separate one, which today holds the same classic PAT: the five packages
# inherit swarm-cloud's access, so no per-repository grant is on offer and the
# job's own GITHUB_TOKEN cannot read them (SUP-983, CTO 2026-12-03). Absent,
# the script falls back to github_token.
RUN --mount=type=secret,id=github_token,required=true \
    --mount=type=secret,id=ghcr_token,required=false \
    bash /buildroot/files/scripts/fetch_baked_images.sh

FROM scratch AS swarm_baked_images
COPY --from=swarm_image_download /images/ /

FROM skopeo_base AS swarm_baked_images_validated
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ADD rootfs/files/scripts/baked_artifacts.sh /buildroot/files/scripts/
ADD rootfs/files/scripts/validate_baked_images.sh /buildroot/files/scripts/
COPY --from=swarm_baked_images / /images/
RUN bash /buildroot/files/scripts/validate_baked_images.sh
### End baked private runtime artifacts ###

FROM rootfs_base_debootstrapped AS low_level_assets_validated
COPY --from=low_level_assets / /low-level/
RUN set -eu; \
    test -s /low-level/vmlinuz; \
    test -s /low-level/OVMF.fd; \
    test -s /low-level/OVMF_AMD.fd; \
    test -s /low-level/OVMF_TDX.fd; \
    test -n "$(find /low-level -maxdepth 1 -type f -name 'linux-image*.deb' -print -quit)"; \
    unexpected="$(find /low-level -mindepth 1 ! -type f -print -quit)"; \
    test -z "$unexpected" \
        || { echo "Low-level export must be flat, found: $unexpected" >&2; exit 1; }
### End low-level release assets ###

FROM rootfs_base_debootstrapped AS rootfs_builder

COPY --from=low_level_assets_validated /low-level/*.deb ${OUTPUTDIR}/kernel_deb/
ADD rootfs/files/scripts/install_kernel.sh /buildroot/files/scripts/
RUN /buildroot/files/scripts/install_kernel.sh

ADD general/files/scripts/chroot.sh /buildroot/files/scripts/
ADD rootfs/files/scripts/install_nvidia.sh /buildroot/files/scripts/
RUN --security=insecure /buildroot/files/scripts/install_nvidia.sh
ADD rootfs/files/scripts/install_gve.sh /buildroot/files/scripts/install_gve.sh
RUN --security=insecure /buildroot/files/scripts/install_gve.sh

RUN mkdir -p "${OUTPUTDIR}/etc/super/var/lib/rancher/rke2/server/manifests"
ADD rootfs/files/configs/etc/super/var/lib/rancher/rke2/server/manifests/k8s-swarm.yaml \
    ${OUTPUTDIR}/etc/super/var/lib/rancher/rke2/server/manifests/k8s-swarm.yaml
RUN mkdir -p "${OUTPUTDIR}/etc/super/var/lib/rancher/rke2/agent/etc/containerd"
ADD rootfs/files/configs/etc/super/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl \
    ${OUTPUTDIR}/etc/super/var/lib/rancher/rke2/agent/etc/containerd/config.toml.tmpl

ADD rootfs/files/configs/usr/local/bin/sync-varlib.sh ${OUTPUTDIR}/usr/local/bin/sync-varlib.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/sync-varlib.sh
ADD rootfs/files/configs/etc/systemd/system/sync-varlib.service \
    ${OUTPUTDIR}/etc/systemd/system/sync-varlib.service
RUN ln -sf /etc/systemd/system/sync-varlib.service \
    "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/sync-varlib.service"

# ensure system boots into multi-user.target instead of graphical.target
RUN ln -sf "/lib/systemd/system/multi-user.target" "${OUTPUTDIR}/etc/systemd/system/default.target"

RUN cp "${OUTPUTDIR}/usr/share/systemd/tmp.mount" "${OUTPUTDIR}/etc/systemd/system/tmp.mount";

ADD rootfs/files/configs/01-netplan.yaml ${OUTPUTDIR}/etc/netplan/
ADD rootfs/files/configs/fstab ${OUTPUTDIR}/etc/
ADD rootfs/files/configs/tdx-attest.conf ${OUTPUTDIR}/etc/

ADD rootfs/files/configs/chrony/chrony.conf ${OUTPUTDIR}/etc/chrony/
ADD rootfs/files/configs/chrony/chrony.service ${OUTPUTDIR}/etc/systemd/system/chrony.service
RUN ln -sf /etc/systemd/system/chrony.service \
    "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/chrony.service"

RUN if [ "$SP_VM_BUILD_TYPE" = "release" ]; then \
        sed -i '1 s|^.*$|-:root:ALL|' "${OUTPUTDIR}/etc/security/access.conf"; \
        sed -i '1 s|^.*$|account required pam_access.so|' "${OUTPUTDIR}/etc/pam.d/login"; \
    fi
ADD rootfs/files/configs/nvidia-persistenced.service ${OUTPUTDIR}/usr/lib/systemd/system/
ADD rootfs/files/configs/usr/local/bin/sp-nvidia-gpu-present \
    ${OUTPUTDIR}/usr/local/bin/sp-nvidia-gpu-present
ADD rootfs/files/configs/usr/local/bin/sp-nvidia-fabricmanager-condition \
    ${OUTPUTDIR}/usr/local/bin/sp-nvidia-fabricmanager-condition
ADD rootfs/files/configs/usr/local/bin/sp-nvidia-persistenced-condition \
    ${OUTPUTDIR}/usr/local/bin/sp-nvidia-persistenced-condition
ADD rootfs/files/configs/usr/local/bin/sp-nvidia-enable-cc-ready \
    ${OUTPUTDIR}/usr/local/bin/sp-nvidia-enable-cc-ready
ADD rootfs/files/configs/usr/local/bin/sp-nvidia-wait-cx7-linkup \
    ${OUTPUTDIR}/usr/local/bin/sp-nvidia-wait-cx7-linkup
ADD rootfs/files/configs/usr/local/bin/sp-nvidia-gpu-ready \
    ${OUTPUTDIR}/usr/local/bin/sp-nvidia-gpu-ready
RUN chmod 0755 ${OUTPUTDIR}/usr/local/bin/sp-nvidia-*

# SUP-376: the /run/sp-health publishing convention. sp-health-publish is the
# single writer of the sp.unit-health/v1 record format; sp-node-serving-probe is
# the only positive witness that this node serves, which is what makes the
# rollup's `serving` verdict reachable at all.
ADD rootfs/files/configs/usr/local/bin/sp-health-publish \
    ${OUTPUTDIR}/usr/local/bin/sp-health-publish
ADD rootfs/files/configs/usr/local/bin/sp-node-serving-probe \
    ${OUTPUTDIR}/usr/local/bin/sp-node-serving-probe
RUN chmod 0755 ${OUTPUTDIR}/usr/local/bin/sp-health-publish \
    ${OUTPUTDIR}/usr/local/bin/sp-node-serving-probe
ADD rootfs/files/configs/etc/systemd/system/sp-node-serving.service \
    ${OUTPUTDIR}/etc/systemd/system/sp-node-serving.service
ADD rootfs/files/configs/etc/systemd/system/sp-node-serving.timer \
    ${OUTPUTDIR}/etc/systemd/system/sp-node-serving.timer
RUN mkdir -p ${OUTPUTDIR}/etc/systemd/system/timers.target.wants
RUN ln -sf /etc/systemd/system/sp-node-serving.timer \
    ${OUTPUTDIR}/etc/systemd/system/timers.target.wants/sp-node-serving.timer
RUN mkdir -p ${OUTPUTDIR}/etc/systemd/system/nvidia-fabricmanager.service.d \
    ${OUTPUTDIR}/etc/systemd/system/nvidia-cdi-refresh.service.d \
    ${OUTPUTDIR}/etc/systemd/system/nvidia-imex.service.d
ADD rootfs/files/configs/etc/systemd/system/nvidia-fabricmanager.service.d/10-sp-nvlink-condition.conf \
    ${OUTPUTDIR}/etc/systemd/system/nvidia-fabricmanager.service.d/10-sp-nvlink-condition.conf
ADD rootfs/files/configs/etc/systemd/system/nvidia-cdi-refresh.service.d/10-sp-gpu-ready.conf \
    ${OUTPUTDIR}/etc/systemd/system/nvidia-cdi-refresh.service.d/10-sp-gpu-ready.conf
ADD rootfs/files/configs/etc/systemd/system/nvidia-imex.service.d/10-sp-gpu-ready.conf \
    ${OUTPUTDIR}/etc/systemd/system/nvidia-imex.service.d/10-sp-gpu-ready.conf
ADD rootfs/files/configs/etc/systemd/system/sp-nvidia-gpu-ready.service \
    ${OUTPUTDIR}/etc/systemd/system/sp-nvidia-gpu-ready.service
RUN ln -sf /etc/systemd/system/sp-nvidia-gpu-ready.service \
    ${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/sp-nvidia-gpu-ready.service
ADD rootfs/tests/test_nvidia_service_ordering.sh /buildroot/tests/test_nvidia_service_ordering.sh
RUN chmod 0755 /buildroot/tests/test_nvidia_service_ordering.sh
RUN set -eu; \
    test -x ${OUTPUTDIR}/usr/local/bin/sp-nvidia-fabricmanager-condition; \
    test -x ${OUTPUTDIR}/usr/local/bin/sp-nvidia-gpu-present; \
    test "$(cat ${OUTPUTDIR}/etc/modules-load.d/ib_umad.conf)" = ib_umad; \
    test -x ${OUTPUTDIR}/usr/bin/lspci; \
    grep -qx 'ExecCondition=/usr/local/bin/sp-nvidia-fabricmanager-condition' \
        ${OUTPUTDIR}/etc/systemd/system/nvidia-fabricmanager.service.d/10-sp-nvlink-condition.conf; \
    condition_test_root=/tmp/sp-fabricmanager-condition-test; \
    mkdir -p "$condition_test_root/pci/0000:ab:00.0" "$condition_test_root/dev"; \
    printf '%s\n' 0x15b3 > "$condition_test_root/pci/0000:ab:00.0/vendor"; \
    printf '%s\n' 0x1021 > "$condition_test_root/pci/0000:ab:00.0/device"; \
    : > "$condition_test_root/pci/0000:ab:00.0/vpd"; \
    ! SP_SYSFS_PCI_DEVICES_DIR="$condition_test_root/pci" \
        SP_DEVICE_ROOT="$condition_test_root/dev" \
        ${OUTPUTDIR}/usr/local/bin/sp-nvidia-fabricmanager-condition; \
    printf '%s\n' SW_MNG > "$condition_test_root/pci/0000:ab:00.0/vpd"; \
    SP_SYSFS_PCI_DEVICES_DIR="$condition_test_root/pci" \
        SP_DEVICE_ROOT="$condition_test_root/dev" \
        ${OUTPUTDIR}/usr/local/bin/sp-nvidia-fabricmanager-condition; \
    rm -rf "$condition_test_root"

RUN printf 'sp-vm\n' > "${OUTPUTDIR}/etc/hostname"
RUN mkdir -p "${OUTPUTDIR}/etc/rancher/rke2"
ADD rootfs/files/configs/etc/cni/podman/net.d/87-podman-bridge.conflist \
    ${OUTPUTDIR}/etc/cni/podman/net.d/87-podman-bridge.conflist
ADD rootfs/files/configs/etc/containers/containers.conf.d/99-podman-cni-dir.conf \
    ${OUTPUTDIR}/etc/containers/containers.conf.d/99-podman-cni-dir.conf
ADD rootfs/files/configs/usr/local/bin/configure-podman-cni.sh ${OUTPUTDIR}/usr/local/bin/configure-podman-cni.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/configure-podman-cni.sh
ADD rootfs/files/configs/etc/systemd/system/configure-podman-cni.service \
    ${OUTPUTDIR}/etc/systemd/system/configure-podman-cni.service
RUN ln -sf /etc/systemd/system/configure-podman-cni.service \
    "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/configure-podman-cni.service"
RUN mkdir -p "${OUTPUTDIR}/etc/apt/apt.conf.d"
ADD rootfs/files/configs/etc/apt/apt.conf.d/99-sp-configure-podman-cni \
    ${OUTPUTDIR}/etc/apt/apt.conf.d/99-sp-configure-podman-cni

# flannel overlay recovery after a wg0 removal (SUP-350/SUP-355): deleting wg0
# cascade-deletes flannel.1 and flanneld never rebuilds it.
ADD rootfs/files/configs/usr/local/bin/sp-cni-after-wg0 \
    ${OUTPUTDIR}/usr/local/bin/sp-cni-after-wg0
RUN chmod 0755 ${OUTPUTDIR}/usr/local/bin/sp-cni-after-wg0
RUN mkdir -p "${OUTPUTDIR}/etc/systemd/system/wg-quick@wg0.service.d"
ADD rootfs/files/configs/etc/systemd/system/wg-quick@wg0.service.d/10-cni-recovery.conf \
    ${OUTPUTDIR}/etc/systemd/system/wg-quick@wg0.service.d/10-cni-recovery.conf
ADD rootfs/files/configs/etc/systemd/system/sp-cni-after-wg0.service \
    ${OUTPUTDIR}/etc/systemd/system/sp-cni-after-wg0.service
ADD rootfs/files/configs/etc/systemd/system/sp-cni-after-wg0.timer \
    ${OUTPUTDIR}/etc/systemd/system/sp-cni-after-wg0.timer
RUN mkdir -p "${OUTPUTDIR}/etc/systemd/system/timers.target.wants"
RUN ln -sf /etc/systemd/system/sp-cni-after-wg0.timer \
    "${OUTPUTDIR}/etc/systemd/system/timers.target.wants/sp-cni-after-wg0.timer"
ADD rootfs/tests/test_cni_after_wg0.sh /buildroot/tests/test_cni_after_wg0.sh
RUN chmod 0755 /buildroot/tests/test_cni_after_wg0.sh
RUN SP_CNI_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_cni_after_wg0.sh

# copy iscsi configs, cause this partition will be remounted with empty dir
RUN mkdir -p "${OUTPUTDIR}/etc/iscsi"
RUN cp -r "${OUTPUTDIR}/etc/iscsi/" "${OUTPUTDIR}/etc/super/etc/";
ADD rootfs/files/scripts/setup_sshd_config.sh /buildroot/files/scripts/setup_sshd_config.sh
RUN /buildroot/files/scripts/setup_sshd_config.sh

RUN mkdir -p "${OUTPUTDIR}/usr/local/bin";

# copy pki service files
RUN mkdir -p "${OUTPUTDIR}/usr/local/bin/pki-authority"
ADD rootfs/files/configs/pki-service/scripts/*.py "${OUTPUTDIR}/usr/local/bin/pki-authority/"
ADD rootfs/files/configs/pki-service/scripts/*.sh "${OUTPUTDIR}/usr/local/bin/pki-authority/"
ADD rootfs/files/configs/pki-service/systemd/pki-authority-sync.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/pki-cert-init.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/pki-vm-mode.service "${OUTPUTDIR}/etc/systemd/system"
# SUP-1186: the two phases of a sealed restore. Both are ExecCondition-gated on
# vm-mode `restore`, so on every other boot they go inactive with
# Result=success - which is what lets pki-cert-init and swarm-services order
# against them unconditionally.
ADD rootfs/files/configs/pki-service/systemd/swarm-restore.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/swarm-restore-rows.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/tdx-collateral.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/pki-vm-measurements.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/pki-vm-measurements-healthcheck.service "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/pki-service/systemd/pki-vm-measurements-healthcheck.timer "${OUTPUTDIR}/etc/systemd/system"
ADD rootfs/files/configs/usr/local/bin/pki-authority-sync.sh "${OUTPUTDIR}/usr/local/bin/pki-authority-sync.sh"
# SUP-375: the shared bounded-attempt runner behind swarm-init, pki-cert-init
# and pki-vm-mode, plus the two scripts that replaced the `until` loops those
# units used to carry in their own ExecStart.
ADD rootfs/files/configs/usr/local/bin/sp-boot-attempt.sh "${OUTPUTDIR}/usr/local/bin/sp-boot-attempt.sh"
ADD rootfs/files/configs/usr/local/bin/pki-cert-init.sh "${OUTPUTDIR}/usr/local/bin/pki-cert-init.sh"
ADD rootfs/files/configs/usr/local/bin/pki-vm-mode.sh "${OUTPUTDIR}/usr/local/bin/pki-vm-mode.sh"
ADD rootfs/files/configs/usr/local/bin/tdx-collateral.sh "${OUTPUTDIR}/usr/local/bin/tdx-collateral.sh"
ADD rootfs/files/configs/usr/local/bin/swarm-restore.sh "${OUTPUTDIR}/usr/local/bin/swarm-restore.sh"
ADD rootfs/files/configs/usr/local/bin/swarm-restore-rows.sh "${OUTPUTDIR}/usr/local/bin/swarm-restore-rows.sh"
RUN chmod 0755 "${OUTPUTDIR}/usr/local/bin/pki-authority-sync.sh" \
          "${OUTPUTDIR}/usr/local/bin/sp-boot-attempt.sh" \
          "${OUTPUTDIR}/usr/local/bin/pki-cert-init.sh" \
          "${OUTPUTDIR}/usr/local/bin/pki-vm-mode.sh" \
          "${OUTPUTDIR}/usr/local/bin/swarm-restore.sh" \
          "${OUTPUTDIR}/usr/local/bin/swarm-restore-rows.sh" \
          "${OUTPUTDIR}/usr/local/bin/tdx-collateral.sh"
RUN mkdir -p "${OUTPUTDIR}/etc/super/pki-authority-sync"
ADD rootfs/files/configs/pki-service/conf/secrets-config.yaml "${OUTPUTDIR}/etc/super/pki-authority-sync/secrets-config.yaml"
RUN mkdir -p "${OUTPUTDIR}/etc/super/pki-cert-generator"
ADD rootfs/files/configs/pki-service/conf/cert-gen-config-template.yaml "${OUTPUTDIR}/etc/super/pki-cert-generator/cert-gen-config-template.yaml"
RUN chmod +x "${OUTPUTDIR}"/usr/local/bin/pki-authority/*.py
RUN mkdir -p "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants" "${OUTPUTDIR}/etc/systemd/system/timers.target.wants"
RUN ln -s /etc/systemd/system/tdx-collateral.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/tdx-collateral.service"
RUN ln -s /etc/systemd/system/pki-authority-sync.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/pki-authority-sync.service"
RUN ln -s /etc/systemd/system/pki-cert-init.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/pki-cert-init.service"
RUN ln -s /etc/systemd/system/swarm-restore.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-restore.service"
RUN ln -s /etc/systemd/system/swarm-restore-rows.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-restore-rows.service"
RUN ln -s /etc/systemd/system/pki-vm-measurements.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/pki-vm-measurements.service"
RUN ln -s /etc/systemd/system/pki-vm-measurements-healthcheck.timer "${OUTPUTDIR}/etc/systemd/system/timers.target.wants/pki-vm-measurements-healthcheck.timer"
RUN SP_NVIDIA_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_nvidia_service_ordering.sh
ADD rootfs/tests/test_health_publishers.sh /buildroot/tests/test_health_publishers.sh
RUN chmod 0755 /buildroot/tests/test_health_publishers.sh
RUN SP_HEALTH_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_health_publishers.sh

ADD rootfs/tests/test_pki_authority_sync.sh /buildroot/tests/test_pki_authority_sync.sh
# Real artefacts, shared byte-for-byte with the tee-pki endpoint's redaction
# tripwire: a hand-written line is not acceptable evidence here (SUP-376 §5).
ADD rootfs/tests/fixtures/sp-health-redaction /buildroot/tests/fixtures/sp-health-redaction
RUN chmod 0755 /buildroot/tests/test_pki_authority_sync.sh
RUN SP_PKI_SYNC_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_pki_authority_sync.sh
# SUP-981: the CA discovery half of the same publisher's contract. Separate
# file, same installed-rootfs run: the record it publishes is the only thing
# that tells an operator which of four discovery failures a node hit.
ADD rootfs/tests/test_pki_authority_sync_ca_discovery.sh /buildroot/tests/test_pki_authority_sync_ca_discovery.sh
RUN chmod 0755 /buildroot/tests/test_pki_authority_sync_ca_discovery.sh
RUN SP_PKI_SYNC_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_pki_authority_sync_ca_discovery.sh
ADD rootfs/tests/test_sp_boot_attempt.sh /buildroot/tests/test_sp_boot_attempt.sh
ADD rootfs/tests/test_boot_gate_helpers.sh /buildroot/tests/test_boot_gate_helpers.sh
RUN chmod 0755 /buildroot/tests/test_sp_boot_attempt.sh /buildroot/tests/test_boot_gate_helpers.sh
RUN SP_BOOT_ATTEMPT_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_sp_boot_attempt.sh
RUN SP_BOOT_GATE_HELPERS_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_boot_gate_helpers.sh

ADD rootfs/files/configs/etc/multipath.conf.append /buildroot/files/configs/etc/multipath.conf.append
ADD rootfs/files/configs/etc/sysctl.conf.append /buildroot/files/configs/etc/sysctl.conf.append

# SUP-1054: path-MTU discovery hardening. sysctl.conf.append above is ADDed to
# /buildroot and never consumed, so it reaches no guest -- this one goes into
# the rootfs through sysctl.d, which systemd-sysctl actually reads at boot.
RUN mkdir -p "${OUTPUTDIR}/etc/sysctl.d"
ADD rootfs/files/configs/etc/sysctl.d/90-sp-pmtu.conf \
    ${OUTPUTDIR}/etc/sysctl.d/90-sp-pmtu.conf
ADD rootfs/tests/test_sysctl_pmtu.sh /buildroot/tests/test_sysctl_pmtu.sh
RUN chmod 0755 /buildroot/tests/test_sysctl_pmtu.sh
RUN SP_SYSCTL_PMTU_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_sysctl_pmtu.sh

RUN mkdir -p "${OUTPUTDIR}/sp"
ADD rootfs/files/configs/etc/systemd/system/hardening-vm.service ${OUTPUTDIR}/etc/systemd/system/hardening-vm.service
ADD rootfs/files/configs/usr/local/bin/hardening-vm.sh ${OUTPUTDIR}/usr/local/bin/hardening-vm.sh
RUN ln -sf /etc/systemd/system/hardening-vm.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/hardening-vm.service"

# provider-config service: populates /sp when there is no physical
# provider_config disk (GCP s3fs mount / Azure blob download)
ADD rootfs/files/configs/etc/systemd/system/provider-config.service ${OUTPUTDIR}/etc/systemd/system/provider-config.service
ADD rootfs/files/configs/usr/local/bin/provider-config.sh ${OUTPUTDIR}/usr/local/bin/provider-config.sh
ADD rootfs/files/configs/etc/systemd/system/sp-tap-network.service ${OUTPUTDIR}/etc/systemd/system/sp-tap-network.service
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/provider-config.sh
RUN ln -sf /etc/systemd/system/provider-config.service \
    "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/provider-config.service"
RUN ln -sf /etc/systemd/system/sp-tap-network.service \
    "${OUTPUTDIR}/etc/systemd/system/sysinit.target.wants/sp-tap-network.service"
ADD rootfs/files/configs/usr/local/bin/sp-tap-network.sh ${OUTPUTDIR}/usr/local/bin/sp-tap-network.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/sp-tap-network.sh

# swarm services
ADD rootfs/files/configs/etc/systemd/system/swarm-db.service ${OUTPUTDIR}/etc/systemd/system/swarm-db.service
RUN ln -sf /etc/systemd/system/swarm-db.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-db.service"
ADD rootfs/files/configs/usr/local/bin/swarm-cloud-api.sh ${OUTPUTDIR}/usr/local/bin/swarm-cloud-api.sh
ADD rootfs/files/configs/etc/systemd/system/swarm-node.service ${OUTPUTDIR}/etc/systemd/system/swarm-node.service
RUN ln -sf /etc/systemd/system/swarm-node.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-node.service"
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/swarm-cloud-api.sh
# run-state directories are prepared in state_disk_mount.sh; bind mounts via fstab
# Temporary debug: Keep default securetty to allow ttyS0 root login
# ADD rootfs/files/configs/etc/securetty "${OUTPUTDIR}/etc/securetty"

# swarm-init: downloads binaries and seeds swarm-db (restarts until MySQL is available)
# generate-swarm-db-config: generates /etc/swarm-db/config.yaml at swarm-db start (ExecStartPre)
# configuration is read from /sp/swarm/config.yaml (attached via provider config disk at boot)
RUN mkdir -p "${OUTPUTDIR}/etc/swarm" "${OUTPUTDIR}/etc/swarm-db" "${OUTPUTDIR}/etc/swarm-node"
RUN case "$SP_VM_BUILD_TYPE" in \
        debug) printf 'untrusted\n' > "${OUTPUTDIR}/etc/swarm/swarm-network-type" ;; \
        release) printf 'trusted\n' > "${OUTPUTDIR}/etc/swarm/swarm-network-type" ;; \
        *) echo "Unsupported SP_VM_BUILD_TYPE: $SP_VM_BUILD_TYPE" >&2; exit 1 ;; \
    esac
ADD rootfs/files/configs/etc/swarm-node/config.yaml ${OUTPUTDIR}/etc/swarm-node/config.yaml
ADD rootfs/files/configs/usr/local/bin/swarm-init.sh ${OUTPUTDIR}/usr/local/bin/swarm-init.sh
ADD rootfs/files/configs/usr/local/bin/generate-swarm-db-config.sh ${OUTPUTDIR}/usr/local/bin/generate-swarm-db-config.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/swarm-init.sh \
          ${OUTPUTDIR}/usr/local/bin/generate-swarm-db-config.sh
ADD rootfs/files/configs/etc/systemd/system/swarm-init.service ${OUTPUTDIR}/etc/systemd/system/swarm-init.service
RUN ln -sf /etc/systemd/system/swarm-init.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-init.service"

# swarm-host-agent: placeholder service file (binary + real service installed by swarm-init at boot)
COPY rootfs/files/configs/etc/systemd/system/swarm-host-agent.service ${OUTPUTDIR}/etc/systemd/system/swarm-host-agent.service

RUN mkdir -p "${OUTPUTDIR}/etc/swarm-service-launchers"
COPY swarm-scripts ${OUTPUTDIR}/etc/swarm-service-launchers/

# swarm one-shot services runner
ADD rootfs/files/configs/etc/systemd/system/swarm-services.service ${OUTPUTDIR}/etc/systemd/system/swarm-services.service
ADD rootfs/files/configs/usr/local/bin/swarm-services.sh ${OUTPUTDIR}/usr/local/bin/swarm-services.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/swarm-services.sh
RUN ln -sf /etc/systemd/system/swarm-services.service "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-services.service"
# SUP-1186: the restore ordering contract, run against the INSTALLED rootfs as
# well as against the tree. The three-phase order is the whole correctness
# argument of a restore and it lives in unit files, which nothing else here
# checks after they have been copied. It has to run after swarm-db.service,
# swarm-init.service, swarm-services.service and the launchers are in the
# rootfs: those are the units the contract names, and they are copied later
# than the PKI restore units above.
#
# UNITS_ONLY: the rest of the suite executes the restore scripts, which read
# JSON and YAML through python3. The builder has neither python3 nor PyYAML.
ADD rootfs/tests/test_swarm_restore.sh /buildroot/tests/test_swarm_restore.sh
RUN chmod 0755 /buildroot/tests/test_swarm_restore.sh
RUN SP_SWARM_RESTORE_TEST_INSTALLED_ROOT="${OUTPUTDIR}" \
    SP_SWARM_RESTORE_TEST_UNITS_ONLY=1 \
    /buildroot/tests/test_swarm_restore.sh

# Enable interactive serial console login only for debug builds.
RUN if [ "$SP_VM_BUILD_TYPE" = "debug" ]; then \
        mkdir -p "${OUTPUTDIR}/etc/systemd/system/getty.target.wants"; \
        ln -sf "/lib/systemd/system/serial-getty@.service" "${OUTPUTDIR}/etc/systemd/system/getty.target.wants/serial-getty@ttyS0.service"; \
        if [ -f "${OUTPUTDIR}/etc/securetty" ] && ! grep -qx ttyS0 "${OUTPUTDIR}/etc/securetty"; then \
            echo ttyS0 >> "${OUTPUTDIR}/etc/securetty"; \
        fi; \
        printf '%s\n' 'root:$6$spvmdebug$PTGAQP81GCtHRi/j3PTmp6yrKvvXGrTUILaTvAQnI.bH6M.baPLiVwYuasyXrK8sECBZ49p1N/cMqK5/jvYLS0' \
            | chpasswd --encrypted -R "${OUTPUTDIR}"; \
    else \
        ln -sf /dev/null "${OUTPUTDIR}/etc/systemd/system/serial-getty@ttyS0.service"; \
        rm -f "${OUTPUTDIR}/etc/systemd/system/getty.target.wants/serial-getty@ttyS0.service"; \
    fi

# swarm binaries into VM rootfs
RUN mkdir -p "${OUTPUTDIR}/usr/local/lib/swarm-cloud" "${OUTPUTDIR}/usr/local/bin"
ADD rootfs/files/configs/usr/local/bin/swarm-cloud-ui.sh ${OUTPUTDIR}/usr/local/bin/swarm-cloud-ui.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/swarm-cloud-ui.sh
ADD rootfs/files/configs/usr/local/bin/kubectl ${OUTPUTDIR}/usr/local/bin/kubectl
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/kubectl
# The swarm-db and swarm-host-agent binaries now ship inside the image (see
# "baked private runtime artifacts"); swarm-init copies them into place unless
# tags.swarm_db / tags.host_agent ask for a runtime download instead.
# provision plugins at /etc/swarm-cloud/services are mounted into the swarm-node container at runtime
RUN mkdir -p "${OUTPUTDIR}/etc/swarm-db" "${OUTPUTDIR}/etc/swarm-services"
COPY --from=swarm_db_schema_validated /swarm-db-schema/schema.yaml ${OUTPUTDIR}/etc/swarm-db/schema.yaml

# SUP-983: the built-in copies of every private runtime artifact, plus the
# version record swarm-init reads to decide what the absence of a tags.* entry
# means. Copied straight into the rootfs rather than staged first: the archives
# are ~2.5 GB, and a staging copy would hold a second one on the builder's disk
# for the rest of the build.
ARG BAKED_ROOT_IN_IMAGE=/usr/local/lib/swarm-baked
COPY --from=swarm_private_releases_validated /baked/bin/ ${OUTPUTDIR}${BAKED_ROOT_IN_IMAGE}/bin/
COPY --from=swarm_private_releases_validated /baked/etc/ ${OUTPUTDIR}${BAKED_ROOT_IN_IMAGE}/etc/
COPY --from=swarm_baked_images_validated /images/ ${OUTPUTDIR}${BAKED_ROOT_IN_IMAGE}/images/
ADD rootfs/files/scripts/baked_artifacts.sh /buildroot/files/scripts/
ADD rootfs/files/scripts/install_baked_artifacts.sh /buildroot/files/scripts/
RUN bash /buildroot/files/scripts/install_baked_artifacts.sh

# swarm-images-load: imports the baked oci-archives into podman's store before
# anything tries to pull them. A separate unit on purpose - the state disk is
# reformatted on every boot (initramfs init.sh), so the import is minutes of
# disk work on every boot and must not spend swarm-init's bounded attempt
# (SUP-375).
ADD rootfs/files/configs/etc/systemd/system/swarm-images-load.service ${OUTPUTDIR}/etc/systemd/system/swarm-images-load.service
ADD rootfs/files/configs/usr/local/bin/swarm-images-load.sh ${OUTPUTDIR}/usr/local/bin/swarm-images-load.sh
RUN chmod +x ${OUTPUTDIR}/usr/local/bin/swarm-images-load.sh
RUN ln -sf /etc/systemd/system/swarm-images-load.service \
    "${OUTPUTDIR}/etc/systemd/system/multi-user.target.wants/swarm-images-load.service"

# make /opt/swarm-cloud-api point to built swarm-cloud artifacts
RUN mkdir -p ${OUTPUTDIR}/opt && ln -s /usr/local/lib/swarm-cloud-api ${OUTPUTDIR}/opt/swarm-cloud-api

# swarm-cloud-api runtime wrappers (Node.js entrypoints)
RUN mkdir -p ${OUTPUTDIR}/usr/local/lib/swarm-cloud-api
ADD rootfs/files/configs/usr/local/lib/swarm-cloud-api/swarm-cloud-api ${OUTPUTDIR}/usr/local/lib/swarm-cloud-api/swarm-cloud-api
ADD rootfs/files/configs/usr/local/lib/swarm-cloud-api/schema-sync ${OUTPUTDIR}/usr/local/lib/swarm-cloud-api/schema-sync
RUN chmod +x \
    ${OUTPUTDIR}/usr/local/lib/swarm-cloud-api/swarm-cloud-api \
    ${OUTPUTDIR}/usr/local/lib/swarm-cloud-api/schema-sync

# install Node.js (required by PCCS npm install and swarm-cloud-api)
ADD rootfs/files/scripts/install_nodejs.sh /buildroot/files/scripts/
RUN --security=insecure bash /buildroot/files/scripts/install_nodejs.sh

# install PCCS
ADD rootfs/files/scripts/install_pccs.sh /buildroot/files/scripts/
RUN --security=insecure /buildroot/files/scripts/install_pccs.sh
ADD rootfs/files/configs/pki-service/sgx_default_qcnl.conf ${OUTPUTDIR}/etc/sgx_default_qcnl.conf
RUN mkdir -p "${OUTPUTDIR}/etc/systemd/system/pccs.service.d"
ADD rootfs/files/configs/pccs/10-generate-keys.conf "${OUTPUTDIR}/etc/systemd/system/pccs.service.d/10-generate-keys.conf"
ADD rootfs/files/configs/pccs/pccs-generate-keys.sh "${OUTPUTDIR}/usr/local/bin/pccs-generate-keys.sh"
RUN chmod 0755 "${OUTPUTDIR}/usr/local/bin/pccs-generate-keys.sh"

# Custom swarm services
RUN mkdir -p ${OUTPUTDIR}/etc/swarm-services/

# Prevent package installation from starting daemons inside the chroot
ADD rootfs/files/scripts/setup_runtime_tools.sh /buildroot/files/scripts/
RUN chmod +x /buildroot/files/scripts/setup_runtime_tools.sh
RUN --security=insecure /buildroot/files/scripts/setup_runtime_tools.sh

# System packages used by VM services and provision plugins
ADD rootfs/files/configs/etc/dpkg/dpkg.cfg.d/force-confold ${OUTPUTDIR}/etc/dpkg/dpkg.cfg.d/force-confold
ADD rootfs/files/scripts/install_extra_packages.sh /buildroot/files/scripts/
RUN --security=insecure bash /buildroot/files/scripts/install_extra_packages.sh

# install PKI npm components from the deployment lock
ADD rootfs/files/configs/npm/pki-components/package.json /buildroot/files/configs/npm/pki-components/package.json
ADD rootfs/files/configs/npm/pki-components/package-lock.json /buildroot/files/configs/npm/pki-components/package-lock.json
ADD rootfs/files/scripts/install_pki_components.sh /buildroot/files/scripts/
RUN chmod +x /buildroot/files/scripts/install_pki_components.sh
RUN --security=insecure /buildroot/files/scripts/install_pki_components.sh

# SUP-922: the installed pki-vm-measurements must be one that serves
# /v1/getQuote, and :9181 must stay closed in the firewall. Run here rather
# than only in rootfs-tests.yml because only the built rootfs can show that the
# pin bump actually landed in the image; install_pki_components.sh deletes the
# manifest from the output root, so the pin files are read from /buildroot.
ADD rootfs/tests/test_quote_api_exposure.sh /buildroot/tests/test_quote_api_exposure.sh
RUN SP_QUOTE_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_quote_api_exposure.sh

# Azure TDX quote CLI used by tdx-azure PKI (pki-cert-generator / pki-vm-measurements)
ADD rootfs/files/scripts/install_azure_guest_attest.sh /buildroot/files/scripts/
RUN chmod +x /buildroot/files/scripts/install_azure_guest_attest.sh
RUN --security=insecure /buildroot/files/scripts/install_azure_guest_attest.sh

# Python runtime dependencies used by Swarm services and provision plugins
ADD rootfs/files/configs/python/requirements.lock /buildroot/files/configs/python/requirements.lock
ADD rootfs/files/scripts/install_python_deps.sh /buildroot/files/scripts/
RUN --security=insecure bash /buildroot/files/scripts/install_python_deps.sh

# SUP-983: provision-plugin-sdk, which every provision plugin imports and which
# is on no package index, so nothing could install it at boot without a token.
COPY --from=swarm_private_releases_validated /baked/python/ /buildroot/files/configs/python/sdk/
ADD rootfs/files/scripts/install_provision_plugin_sdk.sh /buildroot/files/scripts/
RUN --security=insecure bash /buildroot/files/scripts/install_provision_plugin_sdk.sh

# Build info
ARG SP_VM_IMAGE_VERSION
RUN bash -c '[[ -n "$SP_VM_IMAGE_VERSION" ]] && echo "$SP_VM_IMAGE_VERSION" > "${OUTPUTDIR}/etc/sp-release"'

# SUP-375: the cross-unit boot-gate contract reads the whole unit graph - which
# unit Requires= which - so it can only run once every unit file is in place.
ADD rootfs/tests/test_boot_gate_units.sh /buildroot/tests/test_boot_gate_units.sh
RUN chmod 0755 /buildroot/tests/test_boot_gate_units.sh
RUN SP_BOOT_GATE_TEST_INSTALLED_ROOT="${OUTPUTDIR}" /buildroot/tests/test_boot_gate_units.sh

# after all!
# cleanup apt lists and policy-rc.d
RUN rm -f ${OUTPUTDIR}/usr/sbin/policy-rc.d
ADD rootfs/files/scripts/cleanup_rootfs.sh /buildroot/files/scripts/
RUN --security=insecure /buildroot/files/scripts/cleanup_rootfs.sh
### End rootfs ###

### Start logical rootfs reproducibility export ###
FROM rootfs_builder AS rootfs_artifact
ADD rootfs/files/scripts/export_base_system.sh /buildroot/files/scripts/
RUN /buildroot/files/scripts/export_base_system.sh

FROM scratch AS rootfs_export
COPY --from=rootfs_artifact /output/rootfs-artifacts/ /
### End logical rootfs reproducibility export ###

### Start image ###
FROM ubuntu:noble-20250714@sha256:a08e551cb33850e4740772b38217fc1796a66da2506d312abe51acda354ff061 AS image_builder
ARG DEBIAN_FRONTEND=noninteractive
ARG UBUNTU_SNAPSHOT_ID=20260714T000000Z
ARG UBUNTU_SNAPSHOT_PROBE_PATH=pool/main/a/adduser/adduser_3.137ubuntu1_all.deb
ARG SOURCE_DATE_EPOCH=1783987200
ARG ROOTFS_UUID=9d8ae77c-0f99-4b4c-a919-0de57b426ced
ARG ROOTFS_DIR_HASH_SEED=7ebf1975-28bf-544d-948f-5bb483eff52e
ARG ROOTFS_VERITY_UUID=0ff7f592-c526-46f7-83d5-f47ad3f69e89
ARG ROOTFS_VERITY_SALT=7ebf197528bf544d348f5bb483eff52ea41e0f99dac93882965f65924d1f87a6
ARG BOOT_UUID=53e6f641-37c0-46d2-a729-7d9f49fcf589
ARG BOOT_DIR_HASH_SEED=696833d7-b1d1-4f05-8ede-1a62f2e0a70d
ARG ESP_VOLUME_ID=A1B2C3D4
ARG DISK_GUID=6f873c23-1b65-4b5c-8e67-8f4f3c3419a1
ARG BOOT_PART_GUID=4389386d-d949-4b54-942d-3f6b1148c8d1
ARG BIOS_PART_GUID=f4958893-2686-4bca-8251-1499197a2774
ARG ESP_PART_GUID=58f79298-702d-4a8b-b53c-73a76da19e77
ARG ROOTFS_PART_GUID=ec6a4d3f-0f19-47df-9c1f-8f221bbf175b
ARG ROOTFS_HASH_PART_GUID=672b89b6-76c3-45a5-af55-0a401f2d5a6f
ADD general/files/scripts/snapshot_preflight.sh /buildroot/files/scripts/
RUN snapshot_apt_options='-o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20' \
    && rm -f /etc/apt/sources.list.d/ubuntu.sources \
    && printf 'deb http://archive.ubuntu.com/ubuntu/ noble main\n' > /etc/apt/sources.list \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates \
    && printf '%s\n' \
        'deb http://archive.ubuntu.com/ubuntu/ noble main universe' \
        'deb http://archive.ubuntu.com/ubuntu/ noble-updates main universe' \
        'deb http://security.ubuntu.com/ubuntu/ noble-security main universe' \
        > /etc/apt/sources.list \
    && printf 'APT::Snapshot "%s";\nAPT::Get::Always-Include-Phased-Updates "true";\nAcquire::Languages "none";\nAcquire::Retries "12";\n' \
        "$UBUNTU_SNAPSHOT_ID" > /etc/apt/apt.conf.d/50snapshot \
    && rm -rf /var/lib/apt/lists/* \
    && /buildroot/files/scripts/snapshot_preflight.sh \
    && attempt=1 \
    && until apt-get update $snapshot_apt_options -o APT::Update::Error-Mode=any; do \
        if [ "$attempt" -ge 3 ]; then exit 1; fi; \
        echo "apt-get update failed (attempt ${attempt}), retrying in 15s"; \
        attempt=$((attempt + 1)); \
        sleep 15; \
    done \
    && apt-get install $snapshot_apt_options -y --no-install-recommends \
        cryptsetup-bin dosfstools e2fsprogs faketime gdisk gettext-base \
        grub-pc-bin grub-efi-amd64-bin grub2-common kpartx mtools util-linux \
        zstd \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ARG OUTPUTROOT=/output
ARG OUTPUTDIR=${OUTPUTROOT}/rootfs

# is required by passing build arg, value example: SP_VM_IMAGE_VERSION=build-1
ARG SP_VM_IMAGE_VERSION
# selects build-specific kernel parameters embedded into GRUB
ARG SP_VM_BUILD_TYPE=debug

WORKDIR /output
ADD general/files/scripts/log.sh /buildroot/files/scripts/

ADD image/files/scripts/create_image.sh /buildroot/files/scripts/
ADD image/files/scripts/create_rootfs_verity.sh /buildroot/files/scripts/
ADD image/files/configs/grub.cfg.tmpl /buildroot/files/configs/
ADD image/files/configs/grub-bios.cfg.tmpl /buildroot/files/configs/
RUN --mount=type=bind,target=/output/rootfs,readonly,from=rootfs_builder,source=/output/rootfs --security=insecure \
    /buildroot/files/scripts/create_image.sh

# The compressed image is what gets published; a single thread keeps the
# archive byte-identical for the same image and zstd version.
ARG IMAGE_ARCHIVE_LEVEL=10
RUN zstd --quiet --force --threads=1 "-${IMAGE_ARCHIVE_LEVEL}" \
        "${OUTPUTROOT}/sp-vm-${SP_VM_IMAGE_VERSION}.img" \
        -o "${OUTPUTROOT}/sp-vm-${SP_VM_IMAGE_VERSION}.img.zst" \
    && zstd --test "${OUTPUTROOT}/sp-vm-${SP_VM_IMAGE_VERSION}.img.zst"
### End image ###

### Start vm_json_builder ###
FROM ubuntu:noble-20250714@sha256:a08e551cb33850e4740772b38217fc1796a66da2506d312abe51acda354ff061 AS vm_json_builder
ARG SP_VM_IMAGE_VERSION
ARG S3_BUCKET
COPY --from=image_builder /output /output
COPY --from=low_level_assets_validated /low-level/OVMF_AMD.fd /output/OVMF_AMD.fd
COPY --from=low_level_assets_validated /low-level/OVMF.fd /output/OVMF.fd
COPY --from=low_level_assets_validated /low-level/OVMF_TDX.fd /output/OVMF_TDX.fd
COPY --from=low_level_assets_validated /low-level/vmlinuz /output/vmlinuz
ADD bundle/files/scripts/generate_vm_json.sh /buildroot/files/scripts/
RUN /buildroot/files/scripts/generate_vm_json.sh
### End vm_json_builder ###


### Start sp_vm ###
FROM scratch AS sp_vm
COPY --from=vm_json_builder /output /
### End sp_vm ###
