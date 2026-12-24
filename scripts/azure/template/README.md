# One-click Super Swarm on Azure

An ARM/Bicep template that creates a whole Super Swarm — three or more Azure
confidential VMs that assemble themselves into one cluster — from a single
deployment. No external orchestrator runs the bring-up, no Super Protocol
credential appears anywhere in the configuration, and the only thing left to do
afterwards is publish one DNS delegation in your own domain.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2FSuper-Protocol%2Fsp-vm%2Fmain%2Fscripts%2Fazure%2Ftemplate%2FmainTemplate.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2FSuper-Protocol%2Fsp-vm%2Fmain%2Fscripts%2Fazure%2Ftemplate%2FcreateUiDefinition.json)

| File | What it is |
|---|---|
| `main.bicep` | the template: network, identity, outputs |
| `nodes.bicep` | the confidential VMs and the config each one boots with |
| `mainTemplate.json` | `main.bicep` compiled. **This** is what the button and the Marketplace consume, so it is committed; regenerate it with `./build.sh` |
| `createUiDefinition.json` | the portal form |
| `build.sh` | compile, check the committed JSON is in sync, run `what-if` / ARM-TTK |

The design is `docs/09-self-assembly.md`. Read D1 (the config surface), D3 (the
seed rule and why a redeploy has to be idempotent) and D7 (why the config goes
inline in `userData`) before changing anything here.

## The image comes first — read this before changing anything under `src/`

**The guest half of this template is baked into the image, not read at deploy
time.** `src/rootfs/files/configs/usr/local/bin/provider-config.sh` is what
reads the `userData` descriptor, and it ships inside the sp-vm image. So the
order is always:

1. land the guest-side change under `src/`;
2. build an sp-vm release from a commit that contains it;
3. only then point this template's `imageId` at that build.

Getting that backwards is not a soft failure, and it has cost two paid QA runs.
The first pinned `517.0.0`, built three hours *before* the commit that taught
`provider-config.sh` the inline descriptor: all three guests ran the older
script, found no `.provider_config.url`, left `/sp` empty, and sat in
`pki-vm-mode` retry for 46 minutes. The deployment itself reported success
throughout. The second pinned `518.0.0`, which read the descriptor correctly and
still never formed a cluster — the seed's swarm-db was handed a bootstrap list
of peers that could not be listening yet, treated the failed join as fatal, and
restarted every 5 s, taking the PKI authority with it. Both were guest defects
under `src/rootfs/`; the template was correct both times.

That failure is now **visible** rather than silent — `provider-config.sh`
publishes a terminal `provider-config:descriptor-unsupported` record, so
`:9180/api/v1/nodeHealth` reports the node `blocked` within seconds and
`cluster.sh` stops waiting on it. It is still a failure. The rule stands.

**The pin today is `523.0.0` (`build-523-release`)**, cut from `50d2aea` on
`main` — the first tree that carries both the guest half of this template and
SUP-1054's `net.ipv4.tcp_mtu_probing = 2`, without which a request body larger
than the path MTU, sent through a node's own NodePort, is blackholed instead of
answered. `build-520-release` has the guest half and not the PMTU fix,
`build-521-release` has it the other way round, so neither of them could be the
image this template ships: one release has to carry both, and cutting it from
`main` was the only way to get one (SUP-1056). `517.0.0` and earlier cannot read
what this template renders at all; `518.0.0` could read it but could not form a
cluster, because the seed's gossip bootstrap list deadlocked its own swarm-db
(`docs/09-self-assembly.md` D1). Both faults lived in `src/rootfs/`, neither was
reachable from the template, and each cost a paid QA run to find. Whoever moves
the pin forward also checks that the newer build still contains the guest half
— which, once it is on `main`, every later build does.

The same rule covers every future change to anything under `src/rootfs/` that
this template depends on: the config shape, the self-assembly gate, the seed
rule, the health reasons. A template change alone can never deliver one.

**A rebuild always changes the measurements, even with identical sources.** The
build tag is stamped into the rootfs — `src/Dockerfile` writes
`$SP_VM_IMAGE_VERSION` to `/etc/sp-release` inside the tree dm-verity covers —
and it also appears in the measured kernel cmdline as `build=build-N-release`.
So `build-519-release` and `build-520-release`, built from trees whose `src/` is
byte-for-byte identical, produced the same OVMF and `vmlinuz` hashes and
*different* rootfs hashes, cmdlines, launch digests and `mrEnclave` values.

Two consequences. A release cannot be renamed or re-tagged into another; and
because signing an `mrEnclave` is a manual step by the key holder, **which build
is going to ship has to be settled before anything is signed** — a rebuild after
signing spends that step twice.

**The pin must be signed before it ships.** A self-assembly worker verifies the
seed's root CA against the `mrEnclave` registry, fetched at runtime from
`signatures/<platform>/{latest,pre-release}/` on sp-vm `main`
(`pki-sync-client` `verifyRootCertificateTrust` → `attestation-common`
`verifyMrEnclaveSignature`). Nothing here waits for a signature the way
`cluster.sh`'s `wait_registry` does, so pinning an unsigned build deploys a
cluster whose seed serves and whose workers reject its root with
`ca-discovery-root-rejected` - it never forms. The order is therefore: build,
boot once to read the Azure measurements (`:9180/api/v1/getMeasure`), sign both
`sev-snp-azure` and `tdx-azure`, and only then move the pin.

`build-523-release` is the first pin signed straight into `latest/` rather than
`pre-release/` (SUP-985 step 1, SUP-1056). That promotion moved the previous
`latest/` files — `build-488-release` — into `pre-release/` and revoked nothing;
`getMrEnclaveSignature` reads both folders, so clusters already running on an
older signed release keep working.

## What it creates

One resource group holds everything:

- one VNet `10.0.0.0/16` with a single subnet `10.0.0.0/24`, nodes on static
  private addresses from `10.0.0.4` up;
- one NSG allowing exactly the ports the guest firewall accepts
  (`src/rootfs/files/configs/usr/local/bin/hardening-vm.sh`) and nothing else —
  TCP 80, 443, 53, 7946, 9180, 9443 and UDP 53, 7946, 51820. No SSH: a release
  image closes it;
- one **static** Standard public IP per node, spread round-robin across the
  availability zones you pick;
- N confidential VMs (TDX `Standard_DC*es_v6` or SEV-SNP `Standard_DC*as_v5`)
  from one pinned sp-vm release, each with a 300 GB Premium SSD state disk.
  `dataDiskSizeGb` attaches a smaller unused raw disk for Rook OSD (default 64).

### Why the nodes use their public addresses inside the Swarm

`swarm_db.advertise_addr` is not only how a node is reached by its peers: it is
the address SwarmDB gossips for that node, and swarm-cloud turns that same value
into the `NS` glue of the cluster's DNS zone and into the gateway's `A` records
(`services/knot/main.py`, `services/dns-manager/main.py`). A private address
there would publish a delegation nobody on the Internet can follow. So
`advertise_addr` and `swarm_db.peers` carry the public addresses, exactly as
every cluster `cluster.sh` runs today does; the static private addresses are
Azure plumbing and appear in no config.

## Before you deploy

**Confidential VM quota.** These sizes have their own vCPU quota, and a
subscription that has never run one usually has none at all. Three
`Standard_DC8as_v5` need 24 vCPUs of `Standard DCASv5 Family`; three
`Standard_DC8es_v6` need 24 of `Standard DCEV6 Family`. `Total Regional vCPUs`
has to have room for them too. Check with
`az vm list-usage -l <region>` and request quota first — without it the
deployment fails part-way, after the network exists.

**Region and zones.** A VM can only boot a gallery image version in a region the
version is replicated to, and a confidential size exists in a subset of each
region's zones. Measured 2026-12-05 for the pinned release:

| Region | TDX `Standard_DC*es_v6` | SEV-SNP `Standard_DC*as_v5` |
|---|---|---|
| `eastus` | not offered | zones 1, 2 |
| `westus3` | zone 3 only | not offered |

So the default — `eastus`, `Standard_DC8as_v5`, zones `1,2` — spreads three
nodes as 1, 2, 1. TDX in `westus3` has to run with `availabilityZones: ['3']`,
which is a single zone: one zone outage takes the whole cluster. That is a
limit of Azure's placement, not of the template. Ask Super Protocol to
replicate the release to another region if you need a different spread.

**You need a domain.** The cluster generates its own zone label and becomes
authoritative for `<globalId>.<baseDomain>`. You publish the delegation.

## Deploying

From the portal, use the button above. From a shell:

```bash
az group create -n my-swarm -l eastus

az deployment group create -g my-swarm -n swarm \
  --template-file scripts/azure/template/mainTemplate.json \
  --parameters clusterIdentity=new baseDomain=example.com clusterName=my-swarm

# everything you need afterwards:
az deployment group show -g my-swarm -n swarm --query properties.outputs -o json
```

### Then publish the delegation — the one manual step

The `dnsDelegation` output is a zone-file snippet to create in your own DNS, in
the `example.com` zone:

```
my-zone-label.example.com.      300  IN  NS  ns1.my-zone-label.example.com.
my-zone-label.example.com.      300  IN  NS  ns2.my-zone-label.example.com.
my-zone-label.example.com.      300  IN  NS  ns3.my-zone-label.example.com.
ns1.my-zone-label.example.com.  300  IN  A   <node 1 public IP>
ns2.my-zone-label.example.com.  300  IN  A   <node 2 public IP>
ns3.my-zone-label.example.com.  300  IN  A   <node 3 public IP>
```

The `A` records are glue: the name servers live inside the zone they serve, so a
resolver can only reach them if the parent zone hands out their addresses with
the referral. The names are the template's own `ns1..nsN`, not the cluster's
internal ones — those are hashes of node ids that do not exist until the Swarm
forms, and a resolver never needs the child to confirm an in-zone glue record.

Until the delegation resolves, nothing under the zone resolves, Let's Encrypt
cannot answer the `http-01` challenge, and the UI at the `swarmUiUrl` output
stays unreachable. That is expected, not a fault.

If you overrode `swarmDomain` or `pkiDomain` with a name **outside** the
delegated zone, that name needs its own `A` records to the node addresses as
well; a name left at its default is inside the zone and needs nothing.

The glue you publish is static, so a node replaced with a new public address
needs its `A` record updated by hand. The cluster keeps its own copy of the same
delegation inside the zone and updates that itself, so a resolver that has
already learned the zone from the cluster follows along; one coming in fresh
through your parent zone does not.

## Redeploying the same cluster

Three values are the cluster's identity, and all three are deployment outputs:

| Output | What it is | What a fresh one does to a live cluster |
|---|---|---|
| `networkId` | bound into the root CA (SUP-980) | a node that reboots can no longer enrol: its own authority refuses its challenge |
| `bootstrapBefore` | the instant after which the seed may no longer create a Swarm | **re-opens the creation window**, so the next seed reboot that cannot reach a peer forks the cluster into two roots that can never reconcile |
| `globalId` | the label of the cluster's DNS zone | orphans the delegation you published |

So every later deployment of the same cluster passes all three back:

```bash
az deployment group create -g my-swarm -n swarm \
  --template-file scripts/azure/template/mainTemplate.json \
  --parameters clusterIdentity=existing baseDomain=example.com clusterName=my-swarm \
               networkId=<networkId output> \
               bootstrapBefore=<bootstrapBefore output> \
               globalId=<globalId output>
```

The `clusterIdentityParameters` output is exactly that set, ready to paste.
A deployment that says `existing` and leaves any of them out **fails the
parameter check** — before a single resource is touched — rather than minting new
values. `az deployment group what-if` reports the same refusal.

**`what-if` against a live cluster is noisier than the redeploy is.** A correct
redeploy changes nothing — verified on a real cluster: identical `userData`
digests, identical identity tags, identical VM instance ids, unchanged public
addresses. But `what-if` will still list around ten `Modify` entries for it.
Every one is either marked `NoEffect` or a `Delete` of a server-side default
this template does not set (`kind: Regular`, `ddosSettings`, `sku.tier`,
`privateEndpointVNetPolicies`, `auxiliaryMode`, `toBeDetached`). That is ARM
what-if comparing a template that omits a property against a resource where
Azure filled it in; it is not a pending change to your cluster. Read the
`NoEffect` markers before worrying about the count.

`networkId` and `globalId` are derived from the resource group and the cluster
name rather than from `newGuid()`, so even a deployment that wrongly re-selects
`new` re-derives the *same* two values. Two clusters still cannot collide: the
resource group's id is in the hash. `bootstrapBefore` is the one value that
cannot be derived from anything stable, and therefore the one a redeploy really
has to carry.

If you lose the outputs, the three values are also tags on the cluster's VNet:

```bash
az network vnet show -g my-swarm -n my-swarm-vnet --query tags -o json
```

## Limits of this release

- **The cluster does not survive losing all of its nodes at once.** A Swarm
  holds its PKI root and its memberlist key only in the memory and sealed state
  of running nodes; the state disk is reformatted with a fresh key on every boot
  (`src/initramfs/files/init.sh`). Stop every node and the cluster is gone —
  nothing can rebuild it, which is why the nodes default to separate
  availability zones and why `bootstrapBefore` matters.
- **It cannot connect to the Super Protocol Marketplace.** The OAuth client
  secret is ours and is never shipped to a customer deployment, so
  `auth-service` comes up with no OIDC provider. Documented limit, not a bug.
- **It cannot write its own DNS delegation.** By design: shipping a key that
  writes into a zone shared with every other stand was rejected (ADR D5).
- **`bootstrapBefore` is a guard against accident, not against a hostile host.**
  It is compared against wall-clock time, and on a confidential VM the clock
  comes from the host; nothing in the TEE attests it (ADR D3, "Residual risks").
- **Component versions come from the image.** Everything except
  `servicesVersion` is baked into the sp-vm release and covered by its
  measurement, so bumping one is an image rebuild and a re-signing, not a
  parameter change (ADR D4).

## Changing the template

```bash
./build.sh                       # regenerate mainTemplate.json
./build.sh --check               # fail if the committed JSON has drifted
./build.sh --what-if --resource-group <rg>
./build.sh --ttk --ttk-path <arm-ttk checkout>
```

`src/rootfs/tests/test_azure_template.py` runs on every pull request and checks
the committed `mainTemplate.json` against the contract the guest actually
enforces: it renders each node's config out of the template and asserts the
self-assembly shape — the gate, one seed, `advertise_addr` present and listed in
`peers`, no key the self-assembly branch rejects. It needs neither Azure nor
Bicep.

ARM-TTK is a PowerShell module and is not vendored:

```bash
git clone --depth 1 https://github.com/Azure/arm-ttk
./build.sh --ttk --ttk-path ./arm-ttk
```

### Publishing the image for the button

The default `imageId` is a gallery image version in Super Protocol's own
subscription, which only Super Protocol can read. For a public button the same
version has to be shared, as a community gallery:

```bash
az sig update --resource-group sp-vm-images --gallery-name sp_vm_images \
  --permissions Community --publisher-uri https://superprotocol.com \
  --publisher-email support@superprotocol.com --eula https://superprotocol.com/terms \
  --public-name-prefix superprotocol

# the public name the update prints, then:
az sig show --resource-group sp-vm-images --gallery-name sp_vm_images \
  --select Permissions --query sharingProfile.communityGalleryInfo -o json
```

and the template is then deployed with

```
imageId=/CommunityGalleries/<public gallery name>/Images/sp-vm-release/Versions/523.0.0
```

`main.bicep` routes a `/CommunityGalleries/...` or `/SharedGalleries/...` id into
the right `imageReference` property on its own, so only the parameter changes.
Replicate the version to every region the offer lists first
(`ensure_gallery_image.sh --target-regions`).
