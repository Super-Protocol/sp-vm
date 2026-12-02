#!/bin/bash

# SUP-983: import the container images built into this release into podman's
# local store, so a node whose provider config carries no github.token can run
# them. swarm-init.sh decides which ones are needed and writes the list; this
# script only imports it.
#
# This runs on every boot, not once per image: the initramfs reformats the
# state disk with a fresh LUKS key each time (src/initramfs/files/init.sh), so
# /var/lib/containers starts empty. It replaces a registry pull of the same
# images, which is what the node did before and could only do with a
# credential.
#
# Imported by digest-identified ID and then tagged, rather than trusting the
# archive's embedded reference: the tag is what swarm-node.service and the
# provision plugins compose their image references from, so it has to be the
# exact string swarm-init put in /etc/swarm/*.env.

set -uo pipefail

ETC_SWARM="${SWARM_IMAGES_ETC_SWARM:-/etc/swarm}"
BAKED_ROOT="${SWARM_IMAGES_BAKED_ROOT:-/usr/local/lib/swarm-baked}"
BAKED_IMAGE_LIST="${SWARM_IMAGES_LIST:-$ETC_SWARM/baked-images}"
IMAGE_REPOSITORY="${SWARM_IMAGES_REPOSITORY:-ghcr.io/super-protocol/swarm-cloud}"
PODMAN="${SWARM_IMAGES_PODMAN:-podman}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [swarm-images-load] $*"; }

if [ ! -r "$BAKED_IMAGE_LIST" ]; then
    log "no import list at $BAKED_IMAGE_LIST, nothing to do"
    exit 0
fi

baked_tag=""
if [ -r "$BAKED_ROOT/versions.env" ]; then
    # shellcheck source=/dev/null
    . "$BAKED_ROOT/versions.env"
    baked_tag="${BAKED_IMAGE_TAG:-}"
fi

imported=0
status=0
while read -r archive; do
    [ -n "$archive" ] || continue
    name="$(basename "$archive" .tar)"
    if [ -z "$baked_tag" ]; then
        log "ERROR: $archive is listed but this image records no built-in tag"
        status=1
        continue
    fi
    ref="${IMAGE_REPOSITORY}/${name}:${baked_tag}"
    if "$PODMAN" image exists "$ref"; then
        log "$ref already present, skipping"
        continue
    fi
    if [ ! -s "$archive" ]; then
        log "ERROR: $archive is listed but missing from the image"
        status=1
        continue
    fi
    log "importing $archive"
    started="$(date +%s)"
    if ! image_id="$("$PODMAN" pull --quiet "oci-archive:$archive")"; then
        log "ERROR: failed to import $archive"
        status=1
        continue
    fi
    if ! "$PODMAN" tag "$image_id" "$ref"; then
        log "ERROR: failed to tag $image_id as $ref"
        status=1
        continue
    fi
    log "imported $ref in $(( $(date +%s) - started ))s"
    imported=$(( imported + 1 ))
done < "$BAKED_IMAGE_LIST"

if [ "$status" -ne 0 ]; then
    log "finished with errors after importing $imported image(s)"
    exit 1
fi

log "imported $imported built-in image(s)"
