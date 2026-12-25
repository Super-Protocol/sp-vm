#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Launch an sp-vm TDX Confidential VM on Azure and hand it the operator's
provider_config.

Everything belonging to one launch lives in its own resource group (VM, OS
disk, state disk, NIC, public IP and the storage account holding the
provider_config archive), so --delete removes all of it in one operation.

The provider_config directory is packed into a tar.gz, uploaded as a blob and
handed to the guest as a read-only SAS URL in the VM's userData. The guest
downloads it once, verifies its sha256 and unpacks it into /sp.

NOTE: the state disk is wiped and re-encrypted with a fresh key on every boot,
so after any reboot /sp is empty and the guest downloads the archive again. The
archive must therefore stay reachable for as long as the VM exists: it is kept
until --delete removes the resource group, and the SAS lives a year. Letting it
expire is what makes a rebooted node unrecoverable (SUP-343) — it then has no
config, no PKI keys and, on debug images, no /sp/authorized_keys either, so it
is silently lost while its Measurement API keeps answering on :9180.

Examples:
  ./run_custom_conf_vm.sh --release build-441-debug --provider-config ./provider_config
  ./run_custom_conf_vm.sh --image <version-id> --vm my-vm --state-disk-size 200
  ./run_custom_conf_vm.sh --vm gpu-vm --size Standard_NCC40ads_H100_v5 \
      --location centralus --state-disk-size 0   # use the built-in 800 GB disk
  ./run_custom_conf_vm.sh --vm my-vm --delete

Image source (one of; passed through to ensure_gallery_image.sh):
  --release <tag>        Read vm.json from the Super-Protocol/sp-vm release <tag>
  --vm-json <path|url>   Read vm.json from a file or URL
  --raw <path>           Use a local sp-vm-<tag>.img
  --image <version-id>   Use an existing gallery image version, skip the upload step

VM:
  --vm <name>                 Default: sp-conf-vm
  --vm-resource-group <name>  Default: sp-vm-<vm name>
  --location <region>         Default: westus3 (or $AZURE_LOCATION)
  --zone <n>                  Default: 3. Pass an empty value to create the VM
                              without an availability zone
  --size <vm-size>            Default: Standard_DC2es_v6
  --state-disk-size <GB>      Default: 100. 0 creates no managed data disk, so the
                              VM's own built-in disk becomes the state disk
  --data-disk-size <GB>       Default: 64 when --state-disk-size is larger than 64,
                              otherwise one GB smaller than the managed state disk.
                              Extra unused raw disk (LUN after the state disk) for
                              always-on Rook OSD. Must be smaller than
                              --state-disk-size so the guest does not pick it as
                              the LUKS state disk. 0 cannot raise Ceph or offer X3.
  --no-public-ip
  --force-overwrite-vm        Delete an existing VM of that name first
  --tag <key=value>           Tag for the resource group; repeatable

Gallery (only used when the image has to be ensured):
  --gallery <name>                 Default: sp_vm_images (or $AZURE_GALLERY)
  --gallery-resource-group <name>  Default: sp-vm-images (or $AZURE_RESOURCE_GROUP)

provider_config:
  --provider-config <dir>  Default: <script dir>/provider_config ($PROVIDER_CONFIG_DIR)
  --skip-provider-config   Launch without one (the VM will wait for it forever)
  --config-ttl-days <n>    Lifecycle rule deleting the archive after <n> days;
                           default 0 = no rule, the archive lives as long as the
                           resource group. Only set this for a VM you know will
                           never reboot — the guest needs the archive on every boot
  --sas-expiry-days <n>    SAS lifetime; default 365. Keep it above
                           --config-ttl-days so the rule stays the only deadline
  --refresh-provider-config  Re-upload the archive and update an existing VM's userData
  --no-restart             With --refresh-provider-config: do not restart the VM.
                           Use this to re-arm a healthy node's archive — a restart
                           wipes its state disk and makes it rejoin from scratch

Other:
  --update-network  Apply the inbound firewall rules to an existing VM and exit
  --delete     Delete the VM's whole resource group and exit
  --dry-run    Print commands without executing them
  --print-ip-only  Print only the VM's public IP on stdout; progress goes to stderr
EOF
}

die() { echo "ERROR: $*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Command not found: $1"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN=0
RAW=""
VM_JSON=""
RELEASE=""
IMAGE_ID=""
VM_NAME="sp-conf-vm"
VM_RESOURCE_GROUP=""
LOCATION="${AZURE_LOCATION:-westus3}"
ZONE="3"
VM_SIZE="Standard_DC2es_v6"
STATE_DISK_SIZE="100"
DATA_DISK_SIZE=""
NO_PUBLIC_IP=0
FORCE_OVERWRITE_VM=0
GALLERY="${AZURE_GALLERY:-sp_vm_images}"
GALLERY_RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-sp-vm-images}"
PROVIDER_CONFIG_DIR="${PROVIDER_CONFIG_DIR:-}"
SKIP_PROVIDER_CONFIG=0
CONFIG_TTL_DAYS="0"
SAS_EXPIRY_DAYS="365"
REFRESH_PROVIDER_CONFIG=0
NO_RESTART=0
DELETE=0
UPDATE_NETWORK=0
PRINT_IP_ONLY=0
GROUP_TAGS=()
CONTAINER="provider-config"

# Inbound ports the guest firewall accepts from anywhere
# (src/rootfs/files/configs/usr/local/bin/hardening-vm.sh). Azure's network
# security group drops everything else before it reaches the guest, so it has to
# allow the same set; keep the two lists in sync. SSH (22) gets its own rule from
# az vm create, and the guest opens it only on debug images.
INBOUND_TCP_PORTS=(80 443 7946 9180 9443)
INBOUND_UDP_PORTS=(53 7946 51820)

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release) RELEASE="${2:-}"; shift 2 ;;
    --vm-json) VM_JSON="${2:-}"; shift 2 ;;
    --raw) RAW="${2:-}"; shift 2 ;;
    --image) IMAGE_ID="${2:-}"; shift 2 ;;
    --vm) VM_NAME="${2:-}"; shift 2 ;;
    --vm-resource-group) VM_RESOURCE_GROUP="${2:-}"; shift 2 ;;
    --location) LOCATION="${2:-}"; shift 2 ;;
    --zone) ZONE="${2:-}"; shift 2 ;;
    --size) VM_SIZE="${2:-}"; shift 2 ;;
    --state-disk-size) STATE_DISK_SIZE="${2:-}"; shift 2 ;;
    --data-disk-size) DATA_DISK_SIZE="${2:-}"; shift 2 ;;
    --no-public-ip) NO_PUBLIC_IP=1; shift 1 ;;
    --force-overwrite-vm) FORCE_OVERWRITE_VM=1; shift 1 ;;
    --tag)
      [[ "${2:-}" == *=* ]] || die "--tag expects key=value, got '${2:-}'"
      GROUP_TAGS+=("$2"); shift 2 ;;
    --gallery) GALLERY="${2:-}"; shift 2 ;;
    --gallery-resource-group) GALLERY_RESOURCE_GROUP="${2:-}"; shift 2 ;;
    --provider-config) PROVIDER_CONFIG_DIR="${2:-}"; shift 2 ;;
    --skip-provider-config) SKIP_PROVIDER_CONFIG=1; shift 1 ;;
    --config-ttl-days) CONFIG_TTL_DAYS="${2:-}"; shift 2 ;;
    --sas-expiry-days) SAS_EXPIRY_DAYS="${2:-}"; shift 2 ;;
    --refresh-provider-config) REFRESH_PROVIDER_CONFIG=1; shift 1 ;;
    --no-restart) NO_RESTART=1; shift 1 ;;
    --delete) DELETE=1; shift 1 ;;
    --update-network) UPDATE_NETWORK=1; shift 1 ;;
    --dry-run) DRY_RUN=1; shift 1 ;;
    --print-ip-only) PRINT_IP_ONLY=1; shift 1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (see --help)" ;;
  esac
done

# fd 3 is the real stdout. In --print-ip-only mode everything the script would
# normally print is pushed to stderr, so stdout carries only the public IP.
if [[ "$PRINT_IP_ONLY" -eq 1 ]]; then
  exec 3>&1 1>&2
else
  exec 3>&1
fi

run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '+'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

[[ -n "$VM_NAME" ]] || die "--vm must not be empty"
VM_RESOURCE_GROUP="${VM_RESOURCE_GROUP:-sp-vm-${VM_NAME}}"
PROVIDER_CONFIG_DIR="${PROVIDER_CONFIG_DIR:-${SCRIPT_DIR}/provider_config}"

need_cmd az
need_cmd sha256sum
need_cmd tar

az account show >/dev/null 2>&1 || die "Not logged in to Azure (run: az login)"
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"

# Globally unique, <=24 chars, lowercase alphanumeric only.
STORAGE_ACCOUNT="spvmcfg$(printf '%s/%s' "$SUBSCRIPTION_ID" "$VM_NAME" | sha256sum | cut -c1-17)"

[[ "$CONFIG_TTL_DAYS" =~ ^[0-9]+$ ]] || die "--config-ttl-days takes a non-negative integer, got: ${CONFIG_TTL_DAYS}"
[[ "$SAS_EXPIRY_DAYS" =~ ^[0-9]+$ ]] || die "--sas-expiry-days takes a non-negative integer, got: ${SAS_EXPIRY_DAYS}"

WORK_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK_TMP"' EXIT

### Teardown ##################################################################

if [[ "$DELETE" -eq 1 ]]; then
  if ! az group show -n "$VM_RESOURCE_GROUP" >/dev/null 2>&1; then
    echo "Resource group ${VM_RESOURCE_GROUP} does not exist, nothing to delete"
    exit 0
  fi
  echo "==> deleting resource group ${VM_RESOURCE_GROUP} (VM, disks, NIC, IP and the provider_config storage account)"
  run az group delete -n "$VM_RESOURCE_GROUP" --yes -o none
  echo "==> deleted"
  exit 0
fi

### Network ###################################################################

# Allow the guest's service ports through the NSG attached to the VM's NIC.
# `az network nsg rule create` overwrites a rule of the same name, so this is
# safe to run again on an existing VM; rules take effect without a restart.
ensure_inbound_rules() {
  local nsg="${VM_NAME}NSG" nic_id
  if [[ "$DRY_RUN" -eq 0 ]]; then
    nic_id="$(az vm show -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" \
      --query 'networkProfile.networkInterfaces[0].id' -o tsv)"
    nsg="$(az network nic show --ids "$nic_id" --query 'networkSecurityGroup.id' -o tsv)"
    [[ -n "$nsg" ]] || die "No network security group is attached to the NIC of ${VM_NAME}"
    nsg="${nsg##*/}"
  fi
  echo "==> allowing inbound TCP ${INBOUND_TCP_PORTS[*]} and UDP ${INBOUND_UDP_PORTS[*]} in ${nsg}"
  run az network nsg rule create -g "$VM_RESOURCE_GROUP" --nsg-name "$nsg" \
    -n sp-vm-inbound-tcp --priority 1010 --direction Inbound --access Allow \
    --protocol Tcp --source-address-prefixes '*' --source-port-ranges '*' \
    --destination-address-prefixes '*' --destination-port-ranges "${INBOUND_TCP_PORTS[@]}" \
    -o none
  run az network nsg rule create -g "$VM_RESOURCE_GROUP" --nsg-name "$nsg" \
    -n sp-vm-inbound-udp --priority 1020 --direction Inbound --access Allow \
    --protocol Udp --source-address-prefixes '*' --source-port-ranges '*' \
    --destination-address-prefixes '*' --destination-port-ranges "${INBOUND_UDP_PORTS[@]}" \
    -o none
}

if [[ "$UPDATE_NETWORK" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 0 ]]; then
    az vm show -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" >/dev/null 2>&1 \
      || die "VM ${VM_NAME} not found in ${VM_RESOURCE_GROUP}"
  fi
  ensure_inbound_rules
  echo "==> network updated"
  exit 0
fi

### Image #####################################################################

sources=0
[[ -z "$RAW" ]] || sources=$((sources + 1))
[[ -z "$VM_JSON" ]] || sources=$((sources + 1))
[[ -z "$RELEASE" ]] || sources=$((sources + 1))
[[ -z "$IMAGE_ID" ]] || sources=$((sources + 1))
if [[ "$REFRESH_PROVIDER_CONFIG" -eq 0 ]]; then
  (( sources == 1 )) || die "Provide exactly one of --release, --vm-json, --raw, --image (see --help)"
else
  (( sources == 0 )) || die "--refresh-provider-config works on an existing VM; do not pass an image source"
fi

echo "Parameters:"
echo "  Subscription:   ${SUBSCRIPTION_ID}"
if [[ -n "$ZONE" ]]; then
  echo "  VM:             ${VM_NAME} (${VM_SIZE}, ${LOCATION} zone ${ZONE})"
else
  echo "  VM:             ${VM_NAME} (${VM_SIZE}, ${LOCATION}, no availability zone)"
fi
echo "  Resource group: ${VM_RESOURCE_GROUP}"
echo "  Storage:        ${STORAGE_ACCOUNT}/${CONTAINER}"
if [[ "$SKIP_PROVIDER_CONFIG" -eq 0 ]]; then
  echo "  Provider config: ${PROVIDER_CONFIG_DIR}"
fi
echo

if [[ "$REFRESH_PROVIDER_CONFIG" -eq 0 ]] && [[ -z "$IMAGE_ID" ]]; then
  echo "==> making sure the image version exists in the gallery"
  source_args=()
  [[ -z "$RELEASE" ]] || source_args+=(--release "$RELEASE")
  [[ -z "$VM_JSON" ]] || source_args+=(--vm-json "$VM_JSON")
  [[ -z "$RAW" ]] || source_args+=(--raw "$RAW")
  if [[ "$DRY_RUN" -eq 1 ]]; then
    run "${SCRIPT_DIR}/ensure_gallery_image.sh" "${source_args[@]}" \
      --resource-group "$GALLERY_RESOURCE_GROUP" \
      --location "$LOCATION" \
      --gallery "$GALLERY" \
      --print-id-only
    IMAGE_ID="<image-version-id>"
  else
    IMAGE_ID="$("${SCRIPT_DIR}/ensure_gallery_image.sh" "${source_args[@]}" \
      --resource-group "$GALLERY_RESOURCE_GROUP" \
      --location "$LOCATION" \
      --gallery "$GALLERY" \
      --print-id-only)"
    [[ -n "$IMAGE_ID" ]] || die "ensure_gallery_image.sh did not return an image version id"
  fi
fi

### provider_config payload ###################################################

USER_DATA_FILE="${WORK_TMP}/userdata.json"
BLOB_NAME=""
STORAGE_KEY=""

# Every refresh uploads a new <vm>-<timestamp>.tar.gz, and nothing expires them
# any more. Drop the superseded ones once the VM's userData points at the new
# blob — call this only after that update succeeded, never before, or a failed
# update would leave the VM pointing at a blob that is already gone.
prune_old_provider_config_blobs() {
  local stale
  [[ -n "$BLOB_NAME" ]] || return 0
  [[ "$DRY_RUN" -eq 0 ]] || { echo "==> would delete superseded provider_config blobs"; return 0; }

  stale="$(az storage blob list \
    --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" \
    --container-name "$CONTAINER" --query "[?name!='${BLOB_NAME}'].name" -o tsv 2>/dev/null || true)"
  [[ -n "$stale" ]] || return 0

  echo "==> deleting $(wc -l <<<"$stale") superseded provider_config blob(s)"
  while IFS= read -r blob; do
    [[ -n "$blob" ]] || continue
    az storage blob delete \
      --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" \
      --container-name "$CONTAINER" --name "$blob" -o none 2>/dev/null \
      || echo "    WARNING: could not delete ${blob}; it is harmless, remove it by hand" >&2
  done <<<"$stale"
}

prepare_provider_config() {
  local archive sha256 expiry sas_url storage_key policy_file

  [[ -d "$PROVIDER_CONFIG_DIR" ]] \
    || die "Provider config directory not found: ${PROVIDER_CONFIG_DIR} (use --provider-config or --skip-provider-config)"
  [[ -n "$(ls -A "$PROVIDER_CONFIG_DIR" 2>/dev/null)" ]] \
    || die "Provider config directory is empty: ${PROVIDER_CONFIG_DIR}"
  if [[ ! -f "${PROVIDER_CONFIG_DIR}/swarm/config.yaml" ]]; then
    echo "WARNING: ${PROVIDER_CONFIG_DIR}/swarm/config.yaml is missing; the VM will not start swarm services" >&2
  fi

  echo "==> packing ${PROVIDER_CONFIG_DIR}"
  archive="${WORK_TMP}/provider_config.tar.gz"
  # "-C dir ." so the archive root is what becomes /sp
  tar -czf "$archive" -C "$PROVIDER_CONFIG_DIR" .
  sha256="$(sha256sum "$archive" | awk '{print $1}')"

  echo "==> ensuring storage account ${STORAGE_ACCOUNT}"
  if ! az storage account show -g "$VM_RESOURCE_GROUP" -n "$STORAGE_ACCOUNT" >/dev/null 2>&1; then
    run az storage account create \
      -g "$VM_RESOURCE_GROUP" -n "$STORAGE_ACCOUNT" -l "$LOCATION" \
      --sku Standard_LRS --kind StorageV2 \
      --min-tls-version TLS1_2 \
      --allow-blob-public-access false \
      -o none \
      || die "Failed to create storage account ${STORAGE_ACCOUNT} (the name must be globally unique)"
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    storage_key="<storage-key>"
  else
    storage_key="$(az storage account keys list -g "$VM_RESOURCE_GROUP" \
      -n "$STORAGE_ACCOUNT" --query "[0].value" -o tsv)"
  fi
  STORAGE_KEY="$storage_key"

  run az storage container create \
    --account-name "$STORAGE_ACCOUNT" --account-key "$storage_key" \
    --name "$CONTAINER" --public-access off -o none

  # The guest re-downloads the archive on every boot (the state disk is wiped),
  # so an expiry rule is a deadline on the VM's ability to reboot at all. By
  # default there is none; --delete takes the whole account with it anyway.
  # The archive is the only thing in this account, so the rule cannot reach
  # anything else; the filters are belt and braces.
  if [[ "$CONFIG_TTL_DAYS" -le 0 ]]; then
    # Also clears a rule left by an earlier run of this script, so re-running it
    # against an existing stand makes that stand reboot-survivable.
    if [[ "$DRY_RUN" -eq 1 ]] || az storage account management-policy show \
        -g "$VM_RESOURCE_GROUP" --account-name "$STORAGE_ACCOUNT" >/dev/null 2>&1; then
      echo "==> removing the archive expiry rule (the guest needs it on every boot)"
      run az storage account management-policy delete \
        -g "$VM_RESOURCE_GROUP" --account-name "$STORAGE_ACCOUNT" -o none
    fi
  else
    echo "==> setting the ${CONFIG_TTL_DAYS}-day lifecycle rule"
    echo "    WARNING: the VM cannot reboot after that — it needs the archive on every boot"
    policy_file="${WORK_TMP}/lifecycle.json"
    cat >"$policy_file" <<EOF
{
  "rules": [
    {
      "enabled": true,
      "name": "expire-provider-config",
      "type": "Lifecycle",
      "definition": {
        "filters": {
          "blobTypes": ["blockBlob"],
          "prefixMatch": ["${CONTAINER}/"]
        },
        "actions": {
          "baseBlob": {
            "delete": { "daysAfterCreationGreaterThan": ${CONFIG_TTL_DAYS} }
          }
        }
      }
    }
  ]
}
EOF
    run az storage account management-policy create \
      -g "$VM_RESOURCE_GROUP" --account-name "$STORAGE_ACCOUNT" \
      --policy "@${policy_file}" -o none
  fi

  BLOB_NAME="${VM_NAME}-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
  echo "==> uploading ${BLOB_NAME}"
  run az storage blob upload \
    --account-name "$STORAGE_ACCOUNT" --account-key "$storage_key" \
    --container-name "$CONTAINER" --name "$BLOB_NAME" \
    --file "$archive" --overwrite \
    --no-progress --only-show-errors -o none

  expiry="$(date -u -d "+${SAS_EXPIRY_DAYS} days" '+%Y-%m-%dT%H:%MZ')"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    sas_url="https://${STORAGE_ACCOUNT}.blob.core.windows.net/${CONTAINER}/${BLOB_NAME}?<sas>"
  else
    sas_url="$(az storage blob generate-sas \
      --account-name "$STORAGE_ACCOUNT" --account-key "$storage_key" \
      --container-name "$CONTAINER" --name "$BLOB_NAME" \
      --permissions r --expiry "$expiry" --https-only --full-uri -o tsv)"
  fi

  umask 077
  cat >"$USER_DATA_FILE" <<EOF
{
  "provider_config": {
    "url": "${sas_url}",
    "sha256": "${sha256}"
  }
}
EOF
}

### Refresh an existing VM ####################################################

if [[ "$REFRESH_PROVIDER_CONFIG" -eq 1 ]]; then
  az vm show -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" >/dev/null 2>&1 \
    || die "VM ${VM_NAME} not found in ${VM_RESOURCE_GROUP}"
  prepare_provider_config
  echo "==> updating userData"
  # Unlike `az vm create`, `az vm update` does not read a file path given to
  # --user-data: it stores the path itself as userData. Pass the contents.
  run az vm update -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" \
    --user-data "$(cat "$USER_DATA_FILE")" -o none
  prune_old_provider_config_blobs
  if [[ "$NO_RESTART" -eq 1 ]]; then
    echo "==> not restarting ${VM_NAME} (--no-restart)"
    echo "    The running node keeps the /sp it already has; the new archive is"
    echo "    what it will download on its next boot."
  else
    echo "==> restarting ${VM_NAME} so it picks the new provider_config up"
    run az vm restart -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" -o none
  fi
  echo
  echo "==> provider_config refreshed"
  exit 0
fi

### Create ####################################################################

echo "==> ensuring resource group ${VM_RESOURCE_GROUP}"
group_args=(az group create -n "$VM_RESOURCE_GROUP" -l "$LOCATION" -o none)
[[ ${#GROUP_TAGS[@]} -eq 0 ]] || group_args+=(--tags "${GROUP_TAGS[@]}")
run "${group_args[@]}"

if az vm show -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" >/dev/null 2>&1; then
  if [[ "$FORCE_OVERWRITE_VM" -eq 1 ]]; then
    echo "==> deleting the existing VM ${VM_NAME}"
    run az vm delete -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" --yes -o none
  else
    die "VM ${VM_NAME} already exists in ${VM_RESOURCE_GROUP} (use --force-overwrite-vm or --delete)"
  fi
fi

if [[ "$SKIP_PROVIDER_CONFIG" -eq 0 ]]; then
  prepare_provider_config
else
  echo "WARNING: launching without a provider_config; the guest will wait for /sp forever" >&2
fi

# `az vm create` insists on an SSH key for a Linux VM even though --specialized
# makes it drop the whole osProfile, so the key never reaches Azure. Without
# this it would silently pick up ~/.ssh/id_rsa.pub, which is absent in the
# container. Real VM access comes from /sp/authorized_keys in the provider
# config, which is what sshd reads.
echo "==> creating ${VM_NAME}"
if [[ "$DRY_RUN" -eq 1 ]]; then
  THROWAWAY_KEY="${WORK_TMP}/unused_vm_key.pub"
else
  need_cmd ssh-keygen
  ssh-keygen -t ed25519 -N '' -C 'unused-specialized-image-placeholder' \
    -f "${WORK_TMP}/unused_vm_key" -q
  THROWAWAY_KEY="${WORK_TMP}/unused_vm_key.pub"
fi

[[ "$STATE_DISK_SIZE" =~ ^[0-9]+$ ]] || die "--state-disk-size takes a non-negative integer, got: ${STATE_DISK_SIZE}"
if [[ -z "$DATA_DISK_SIZE" ]]; then
  if (( STATE_DISK_SIZE > 64 )); then
    DATA_DISK_SIZE=64
  elif (( STATE_DISK_SIZE > 1 )); then
    DATA_DISK_SIZE=$((STATE_DISK_SIZE - 1))
  else
    DATA_DISK_SIZE=0
  fi
fi
[[ "$DATA_DISK_SIZE" =~ ^[0-9]+$ ]] || die "--data-disk-size takes a non-negative integer, got: ${DATA_DISK_SIZE}"
if [[ "$DATA_DISK_SIZE" == "0" ]]; then
  echo "WARNING: --data-disk-size 0 attaches no OSD disk; always-on rook-ceph cannot start and X3 is unavailable." >&2
else
  [[ "$STATE_DISK_SIZE" != "0" ]] || die "--data-disk-size needs a managed --state-disk-size larger than the data disk"
  (( DATA_DISK_SIZE < STATE_DISK_SIZE )) || die "--data-disk-size (${DATA_DISK_SIZE}) must be smaller than --state-disk-size (${STATE_DISK_SIZE}) so the guest does not use it as the LUKS state disk"
fi

create_args=(
  az vm create
  -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" -l "$LOCATION"
  --size "$VM_SIZE"
  --image "$IMAGE_ID" --specialized
  --security-type ConfidentialVM
  --os-disk-security-encryption-type VMGuestStateOnly
  --enable-vtpm true --enable-secure-boot false
  --os-disk-delete-option Delete
  --nic-delete-option Delete
  --ssh-key-values "$THROWAWAY_KEY"
)
if [[ -n "$ZONE" ]]; then
  create_args+=(--zone "$ZONE")
fi
data_disk_sizes=()
if [[ "$STATE_DISK_SIZE" != "0" ]]; then
  data_disk_sizes+=("$STATE_DISK_SIZE")
fi
if [[ "$DATA_DISK_SIZE" != "0" ]]; then
  data_disk_sizes+=("$DATA_DISK_SIZE")
fi
if [[ ${#data_disk_sizes[@]} -gt 0 ]]; then
  create_args+=(--data-disk-sizes-gb "${data_disk_sizes[@]}" --data-disk-delete-option Delete)
fi
if [[ "$NO_PUBLIC_IP" -eq 1 ]]; then
  create_args+=(--public-ip-address "")
else
  create_args+=(--public-ip-sku Standard)
fi
if [[ "$SKIP_PROVIDER_CONFIG" -eq 0 ]]; then
  create_args+=(--user-data "$USER_DATA_FILE")
fi
create_args+=(-o none)

run "${create_args[@]}"
# A --force-overwrite-vm relaunch reuses the storage account, so the previous
# VM's archives can still be sitting there; the new VM's userData is in place.
[[ "$SKIP_PROVIDER_CONFIG" -eq 1 ]] || prune_old_provider_config_blobs
ensure_inbound_rules

PUBLIC_IP=""
if [[ "$DRY_RUN" -eq 0 ]] && [[ "$NO_PUBLIC_IP" -eq 0 ]]; then
  # The address is not always attached to the VM view the moment create
  # returns, so give it a few seconds rather than printing nothing.
  for _ in 1 2 3 4 5; do
    PUBLIC_IP="$(az vm show -d -g "$VM_RESOURCE_GROUP" -n "$VM_NAME" \
      --query publicIps -o tsv 2>/dev/null || true)"
    [[ -z "$PUBLIC_IP" ]] || break
    sleep 3
  done
fi

echo
echo "==> VM ready"
echo "  Name:           ${VM_NAME}"
echo "  Resource group: ${VM_RESOURCE_GROUP}"
echo "  Image version:  ${IMAGE_ID}"
[[ -z "$PUBLIC_IP" ]] || echo "  Public IP:      ${PUBLIC_IP}"
if [[ -n "$BLOB_NAME" ]]; then
  if [[ "$CONFIG_TTL_DAYS" -le 0 ]]; then
    echo "  Config blob:    ${CONTAINER}/${BLOB_NAME} (kept until --delete)"
  else
    echo "  Config blob:    ${CONTAINER}/${BLOB_NAME} (deleted after ${CONFIG_TTL_DAYS}d)"
  fi
fi
echo
echo "Serial console:"
echo "  az serial-console connect -g ${VM_RESOURCE_GROUP} -n ${VM_NAME}"
echo
echo "Delete everything (VM, disks, NIC, IP, config storage):"
echo "  ${BASH_SOURCE[0]} --vm ${VM_NAME} --vm-resource-group ${VM_RESOURCE_GROUP} --delete"
echo
echo "A reboot wipes the state disk, so the VM re-downloads the config archive and"
echo "rejoins from scratch. Keep that archive: if it is gone when the VM reboots,"
echo "the node is lost silently (:9180 still answers, :9443 never comes back)."

if [[ "$PRINT_IP_ONLY" -eq 1 ]]; then
  [[ -n "$PUBLIC_IP" || "$DRY_RUN" -eq 1 ]] || die "${VM_NAME} has no public IP"
  printf '%s\n' "${PUBLIC_IP:-<public-ip>}" >&3
fi
