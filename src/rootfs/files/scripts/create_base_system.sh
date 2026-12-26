#!/bin/bash

# bash unofficial strict mode;
set -euo pipefail;

# public, required
# VERSION_CODENAME
# OUTPUTDIR
# UBUNTU_SNAPSHOT_ID
# UBUNTU_SNAPSHOT_PROBE_PATH
# SOURCE_DATE_EPOCH

# private
BUILDROOT="/buildroot";
TARGET_ARCH="amd64";

BASE_PACKAGES="init,openssh-server,netplan.io,curl,htop,open-iscsi,cryptsetup,ca-certificates,gnupg2,kmod,gcc-13,build-essential,chrony,iptables,dbus,cryptsetup-bin,e2fsprogs,gettext,wireguard"

# Build-time only. The shipped /etc/apt/apt.conf.d/50snapshot keeps its own
# Acquire::Retries - it is part of the image and changing it would move
# rootfs_hash.txt - so the shortened budget is passed on the command line.
# Rationale and measurements: SUP-1007.
snapshot_http_timeout=20;
[[ -z "${APT_SNAPSHOT_MIRROR:-}" ]] || snapshot_http_timeout=180;
SNAPSHOT_APT_OPTIONS=(
    -o "Acquire::Retries=3"
    -o "Acquire::http::Timeout=$snapshot_http_timeout"
    -o "Acquire::https::Timeout=20"
);

# init loggggging;
source "$BUILDROOT/files/scripts/log.sh";
source "$BUILDROOT/files/scripts/snapshot_sources.sh";

function validate_reproducibility_inputs() {
    if [[ ! "$UBUNTU_SNAPSHOT_ID" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]; then
        log_fail "UBUNTU_SNAPSHOT_ID must use the YYYYMMDDTHHMMSSZ format";
        return 1;
    fi

    local snapshot_date;
    snapshot_date="${UBUNTU_SNAPSHOT_ID:0:4}-${UBUNTU_SNAPSHOT_ID:4:2}-${UBUNTU_SNAPSHOT_ID:6:2} ${UBUNTU_SNAPSHOT_ID:9:2}:${UBUNTU_SNAPSHOT_ID:11:2}:${UBUNTU_SNAPSHOT_ID:13:2} UTC";

    local calculated_epoch;
    calculated_epoch="$(date -u --date="$snapshot_date" +%s)" \
        || log_fail "failed to convert UBUNTU_SNAPSHOT_ID to epoch";

    if [[ "$calculated_epoch" != "$SOURCE_DATE_EPOCH" ]]; then
        log_fail "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH does not match UBUNTU_SNAPSHOT_ID=$UBUNTU_SNAPSHOT_ID (expected $calculated_epoch)";
        return 1;
    fi
}

function configure_snapshot_sources() {
    log_info "configuring Ubuntu snapshot $UBUNTU_SNAPSHOT_ID";

    rm -f "${OUTPUTDIR}/etc/apt/sources.list.d/ubuntu.sources";
    write_snapshot_sources "$OUTPUTDIR" "${APT_SNAPSHOT_MIRROR:-}" "$VERSION_CODENAME";

    cat > "${OUTPUTDIR}/etc/apt/apt.conf.d/50snapshot" <<EOF
APT::Snapshot "${UBUNTU_SNAPSHOT_ID}";
APT::Get::Always-Include-Phased-Updates "true";
Acquire::Languages "none";
Acquire::Retries "12";
EOF
}

function apply_snapshot_updates() {
    log_info "applying release, updates, and security packages from the pinned snapshot";

    cat > "${OUTPUTDIR}/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
    chmod 0755 "${OUTPUTDIR}/usr/sbin/policy-rc.d";

    local attempt;
    for attempt in 1 2 3; do
        if chroot "$OUTPUTDIR" /usr/bin/env \
            DEBIAN_FRONTEND=noninteractive \
            LC_ALL=C \
            TZ=UTC \
            apt-get update "${SNAPSHOT_APT_OPTIONS[@]}" \
            -o APT::Update::Error-Mode=any; then
            break;
        fi
        if [[ "$attempt" -eq 3 ]]; then
            log_fail "apt-get update failed after ${attempt} attempts";
            return 1;
        fi
        log_info "apt-get update failed (attempt ${attempt}), retrying in 15s";
        sleep 15;
    done
    chroot "$OUTPUTDIR" /usr/bin/env \
        DEBIAN_FRONTEND=noninteractive \
        LC_ALL=C \
        TZ=UTC \
        apt-get dist-upgrade "${SNAPSHOT_APT_OPTIONS[@]}" \
        -y -o APT::Install-Recommends=false;
    chroot "$OUTPUTDIR" apt-get clean;

    rm -f "${OUTPUTDIR}/usr/sbin/policy-rc.d";
}

function sanitize_generated_state() {
    log_info "removing build-time identities, keys, logs, and caches";

    # Host keys must be unique per VM. Generate missing keys when ssh.service starts.
    rm -f "${OUTPUTDIR}"/etc/ssh/ssh_host_*_key*;
    install -d -m 0755 "${OUTPUTDIR}/etc/systemd/system/ssh.service.d";
    cat > "${OUTPUTDIR}/etc/systemd/system/ssh.service.d/10-generate-host-keys.conf" <<'EOF'
[Service]
ExecStartPre=
ExecStartPre=/usr/bin/ssh-keygen -A
ExecStartPre=/usr/sbin/sshd -t
EOF

    : > "${OUTPUTDIR}/etc/machine-id";
    rm -f "${OUTPUTDIR}/var/lib/dbus/machine-id";
    install -d -m 0755 "${OUTPUTDIR}/var/lib/dbus";
    ln -s /etc/machine-id "${OUTPUTDIR}/var/lib/dbus/machine-id";

    # open-iscsi generates a random initiator IQN in its post-install script.
    # Defer it to iscsid's first startup so cloned VMs do not share an identity.
    cat > "${OUTPUTDIR}/etc/iscsi/initiatorname.iscsi" <<'EOF'
## Generated uniquely when iscsid starts for the first time.
GenerateName=yes
EOF
    chmod 0600 "${OUTPUTDIR}/etc/iscsi/initiatorname.iscsi";

    find "${OUTPUTDIR}/var/log" -type f -exec truncate --size=0 {} +;
    rm -f "${OUTPUTDIR}/var/lib/systemd/random-seed";
    rm -rf "${OUTPUTDIR}/tmp"/*;
    rm -rf "${OUTPUTDIR}/var/tmp"/*;
    rm -rf "${OUTPUTDIR}/var/cache/apt/archives"/*.deb;
    # ldconfig's auxiliary cache embeds filesystem-specific stat data. It is
    # optional and will be recreated by ldconfig when packages change.
    rm -f "${OUTPUTDIR}/var/cache/ldconfig/aux-cache";

    printf 'sp-vm\n' > "${OUTPUTDIR}/etc/hostname";

    # debootstrap copies the builder resolver configuration. Replace it with
    # the repository-owned configuration.
    install -m 0644 \
        "$BUILDROOT/files/configs/etc/resolv.conf" \
        "${OUTPUTDIR}/etc/resolv.conf";
}

# The pinned snapshot is the only mirror this rootfs may be built from. There
# used to be a fallback to live archive.ubuntu.com here: it made an outage of
# snapshot.ubuntu.com survivable, but it produced a rootfs that silently did
# not match its own pin. debootstrap installs whatever archive.ubuntu.com
# serves today, and the apply_snapshot_updates() dist-upgrade that follows
# cannot downgrade it back to the snapshot, so the build SUCCEEDED with
# packages newer than UBUNTU_SNAPSHOT_ID in the image. With a persistent
# BuildKit cache (SUP-1007) one such build would also poison the layer every
# later build reuses. A failed build is recoverable; an image that lies about
# what it contains is not.
function create_base_system() {
    log_info "creating base system";
    local snapshot_mirror="https://snapshot.ubuntu.com/ubuntu/${UBUNTU_SNAPSHOT_ID}/";
    if [[ -n "${APT_SNAPSHOT_MIRROR:-}" ]]; then
        snapshot_mirror="${APT_SNAPSHOT_MIRROR%/}/${UBUNTU_SNAPSHOT_ID}/";
    else
        "$BUILDROOT/files/scripts/snapshot_preflight.sh" || return 1;
    fi
    local attempt;
    for attempt in 1 2 3 4; do
        if debootstrap \
            "--arch=$TARGET_ARCH" \
            --variant=minbase \
            --force-check-gpg \
            "--include=$BASE_PACKAGES" \
            --components=main,universe \
            "$VERSION_CODENAME" \
            "$OUTPUTDIR" \
            "$snapshot_mirror"; then
            configure_snapshot_sources;
            apply_snapshot_updates;
            sanitize_generated_state;
            return 0;
        fi
        if [[ -f "${OUTPUTDIR}/debootstrap/debootstrap.log" ]]; then
            tail -n 100 "${OUTPUTDIR}/debootstrap/debootstrap.log" >&2;
        fi
        if [[ "$attempt" -lt 4 ]]; then
            log_info "debootstrap from snapshot failed (attempt ${attempt}), retrying in 15s";
            rm -rf "$OUTPUTDIR";
            mkdir -p "$OUTPUTDIR";
            sleep 15;
        fi
    done

    log_fail "debootstrap from the pinned snapshot ${UBUNTU_SNAPSHOT_ID} failed after 4 attempts";
    return 1;
}

validate_reproducibility_inputs;
create_base_system;
