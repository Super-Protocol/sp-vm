#!/bin/bash

# bash unofficial strict mode;
set -euo pipefail;

# public, required
# VERSION_CODENAME
# OUTPUTDIR
# UBUNTU_SNAPSHOT_ID
# SOURCE_DATE_EPOCH
# public, optional
# APT_MIRROR — base URL whose <mirror>/<UBUNTU_SNAPSHOT_ID>/ tree matches
# snapshot.ubuntu.com. Empty keeps the official snapshot service.

# private
BUILDROOT="${BUILDROOT:-/buildroot}";
TARGET_ARCH="amd64";

BASE_PACKAGES="init,openssh-server,netplan.io,curl,htop,open-iscsi,cryptsetup,ca-certificates,gnupg2,kmod,gcc-13,build-essential,chrony,iptables,dbus,cryptsetup-bin,e2fsprogs,gettext,wireguard"

# init loggggging;
source "$BUILDROOT/files/scripts/log.sh";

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

function normalize_apt_mirror() {
    local mirror="${1%/}";
    if [[ ! "$mirror" =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._:/-]+)?$ ]]; then
        log_fail "APT_MIRROR must be an http(s) base URL";
        return 1;
    fi
    printf '%s\n' "$mirror";
}

function write_canonical_apt_sources() {
    rm -f "${OUTPUTDIR}/etc/apt/sources.list.d/ubuntu.sources";
    cat > "${OUTPUTDIR}/etc/apt/sources.list" <<EOF
deb http://archive.ubuntu.com/ubuntu/ ${VERSION_CODENAME} main universe
deb http://archive.ubuntu.com/ubuntu/ ${VERSION_CODENAME}-updates main universe
deb http://security.ubuntu.com/ubuntu/ ${VERSION_CODENAME}-security main universe
EOF

    cat > "${OUTPUTDIR}/etc/apt/apt.conf.d/50snapshot" <<EOF
APT::Snapshot "${UBUNTU_SNAPSHOT_ID}";
APT::Get::Always-Include-Phased-Updates "true";
Acquire::Languages "none";
Acquire::Retries "12";
EOF
}

function write_mirror_apt_sources() {
    local mirror="$1";
    local snapshot_root="${mirror}/${UBUNTU_SNAPSHOT_ID}";
    rm -f "${OUTPUTDIR}/etc/apt/sources.list.d/ubuntu.sources";
    cat > "${OUTPUTDIR}/etc/apt/sources.list" <<EOF
deb ${snapshot_root} ${VERSION_CODENAME} main universe
deb ${snapshot_root} ${VERSION_CODENAME}-updates main universe
deb ${snapshot_root} ${VERSION_CODENAME}-security main universe
EOF

    # Leave APT::Snapshot unset: it rewrites only the official Ubuntu hosts,
    # which would send a later apt-get back to snapshot.ubuntu.com.
    cat > "${OUTPUTDIR}/etc/apt/apt.conf.d/50snapshot" <<EOF
APT::Get::Always-Include-Phased-Updates "true";
Acquire::Languages "none";
Acquire::Retries "12";
EOF
}

function configure_snapshot_sources() {
    if [[ -n "${APT_MIRROR:-}" ]]; then
        local mirror;
        mirror="$(normalize_apt_mirror "$APT_MIRROR")" || return 1;
        log_info "configuring apt mirror ${mirror} at snapshot ${UBUNTU_SNAPSHOT_ID}";
        write_mirror_apt_sources "$mirror";
        return 0;
    fi

    log_info "configuring Ubuntu snapshot $UBUNTU_SNAPSHOT_ID";
    write_canonical_apt_sources;
}

function restore_official_apt_sources_if_mirrored() {
    if [[ -z "${APT_MIRROR:-}" ]]; then
        return 0;
    fi
    log_info "restoring official apt sources pinned to Ubuntu snapshot ${UBUNTU_SNAPSHOT_ID}";
    write_canonical_apt_sources;
}

function apply_snapshot_updates() {
    log_info "applying release, updates, and security packages from the pinned snapshot";

    cat > "${OUTPUTDIR}/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
    chmod 0755 "${OUTPUTDIR}/usr/sbin/policy-rc.d";

    local attempt;
    for attempt in 1 2 3 4 5 6; do
        if chroot "$OUTPUTDIR" /usr/bin/env \
            DEBIAN_FRONTEND=noninteractive \
            LC_ALL=C \
            TZ=UTC \
            apt-get update -o APT::Update::Error-Mode=any; then
            break;
        fi
        if [[ "$attempt" -eq 6 ]]; then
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
        apt-get dist-upgrade -y -o APT::Install-Recommends=false;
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

function debootstrap_base_system() {
    local mirror="$1";
    debootstrap \
        "--arch=$TARGET_ARCH" \
        --variant=minbase \
        "--include=$BASE_PACKAGES" \
        --components=main,universe \
        "$VERSION_CODENAME" \
        "$OUTPUTDIR" \
        "$mirror";
}

function create_base_system() {
    log_info "creating base system";
    local snapshot_mirror="https://snapshot.ubuntu.com/ubuntu/${UBUNTU_SNAPSHOT_ID}/";
    local archive_mirror="http://archive.ubuntu.com/ubuntu/";
    local attempt;
    local bootstrapped=0;
    if [[ -n "${APT_MIRROR:-}" ]]; then
        local mirror_base;
        mirror_base="$(normalize_apt_mirror "$APT_MIRROR")" || return 1;
        snapshot_mirror="${mirror_base}/${UBUNTU_SNAPSHOT_ID}/";
        for attempt in 1 2 3 4; do
            if debootstrap_base_system "$snapshot_mirror"; then
                bootstrapped=1;
                break;
            fi
            if [[ -f "${OUTPUTDIR}/debootstrap/debootstrap.log" ]]; then
                tail -n 100 "${OUTPUTDIR}/debootstrap/debootstrap.log" >&2;
            fi
            if [[ "$attempt" -lt 4 ]]; then
                log_info "debootstrap from apt mirror failed (attempt ${attempt}), retrying in 15s";
                rm -rf "$OUTPUTDIR";
                mkdir -p "$OUTPUTDIR";
                sleep 15;
            fi
        done
        if [[ "$bootstrapped" -ne 1 ]]; then
            log_fail "failed to create base system from apt mirror ${mirror_base}";
            return 1;
        fi
        configure_snapshot_sources;
        apply_snapshot_updates;
        sanitize_generated_state;
        return 0;
    fi
    for attempt in 1 2 3 4; do
        if debootstrap_base_system "$snapshot_mirror"; then
            bootstrapped=1;
            break;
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
    if [[ "$bootstrapped" -ne 1 ]]; then
        log_info "snapshot mirror failed, retrying debootstrap from archive.ubuntu.com";
        rm -rf "$OUTPUTDIR";
        mkdir -p "$OUTPUTDIR";
        if ! debootstrap_base_system "$archive_mirror"; then
            if [[ -f "${OUTPUTDIR}/debootstrap/debootstrap.log" ]]; then
                tail -n 100 "${OUTPUTDIR}/debootstrap/debootstrap.log" >&2;
            fi
            log_fail "failed to create base system";
            return 1;
        fi
    fi

    configure_snapshot_sources;
    apply_snapshot_updates;
    sanitize_generated_state;
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    validate_reproducibility_inputs;
    create_base_system;
fi
