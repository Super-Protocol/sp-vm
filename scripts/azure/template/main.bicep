/*
  One-click Super Swarm on Azure — scripts/azure/template/main.bicep

  Creates a self-assembling Super Swarm out of N (>= 3) confidential VMs in one
  VNet: no external orchestrator, no Super Protocol credential, nothing to run
  after the deployment except the customer's own DNS delegation.

  The design this implements is docs/09-self-assembly.md (the ADR); the sections
  referenced below are its. Read these three before changing anything:

  - D1  the config surface: `pki_authority.caDiscovery: peers` is the gate, and
        `swarm_db.peers` is the whole deployment including this node.
  - D3  the seed rule: `seed: true` on exactly one node, `bootstrap_before` a
        deadline, and "Known limits" — why a redeploy has to be idempotent.
  - D7  the config goes inline in `userData`: it holds no secret any more, so it
        needs no storage account and no SAS (and therefore cannot expire).

  Compile with ./build.sh, which writes mainTemplate.json beside this file. That
  JSON is what the Deploy to Azure button and the Marketplace offer consume, so
  it is committed and must stay in sync — src/rootfs/tests/test_azure_template.py
  fails the build when it drifts.
*/

// ---------------------------------------------------------------------------
// Cluster
// ---------------------------------------------------------------------------

@description('Azure region for every resource of the cluster. The pinned sp-vm image version has to be replicated to it — see the README for the regions the current pin covers.')
param location string = resourceGroup().location

@minLength(3)
@maxLength(30)
@description('Name of the cluster: the prefix of every resource and of each node name inside the Swarm. Lower-case letters, digits and hyphens.')
param clusterName string = 'super-swarm'

@minValue(3)
@maxValue(9)
@description('Number of confidential VMs. Three is the minimum a Swarm forms with; the cluster does not survive losing all of them at once, whatever the count.')
param nodeCount int = 3

@description('Confidential VM size. Standard_DC*es_v6 is Intel TDX, Standard_DC*as_v5 is AMD SEV-SNP. One deployment uses one size for every node, and the size decides which regions and zones can host it.')
@allowed([
  'Standard_DC4as_v5'
  'Standard_DC8as_v5'
  'Standard_DC16as_v5'
  'Standard_DC32as_v5'
  'Standard_DC4es_v6'
  'Standard_DC8es_v6'
  'Standard_DC16es_v6'
  'Standard_DC32es_v6'
])
param vmSize string = 'Standard_DC8as_v5'

@description('Availability zones the nodes are spread across, round-robin. The default spreads them so that one zone outage cannot take the whole cluster (ADR D3, "Known limits"). Pass [] only where the chosen size exists in no zone at all; a confidential size is offered in a subset of each region\'s zones, so check the README table first.')
param availabilityZones array = [
  '1'
  '2'
]

@minValue(300)
@maxValue(4096)
@description('State disk size in GB. 300 GB of Premium SSD is a P20, which is the tier swarm-images-load was measured on: 149 s (TDX) and 184 s (SEV-SNP) against its 840 s cap. A 100 GB disk is a P10 — a quarter of the IOPS — and nobody has measured the import there, so the floor is 300 and not lower.')
param stateDiskSizeGb int = 300

@minValue(1)
@maxValue(4096)
@description('Unused raw data disk in GB, attached after the state disk for Rook OSD. Default 64. Must be strictly smaller than stateDiskSizeGb: the guest picks the largest extra disk as the LUKS state disk. Always-on rook-ceph cannot start without this disk.')
param dataDiskSizeGb int = 64

// The pin is a hard dependency, not a default to bump casually: the script that
// reads the descriptor rendered in nodes.bicep is baked INTO this image
// (src/rootfs/.../provider-config.sh), so an image built before that script
// learned the inline shape boots, finds nothing it can read, and leaves /sp
// empty - see "The image comes first" in README.md, which this cost a paid QA
// run to learn.
@description('sp-vm image to boot. A full Compute Gallery image version id, a /CommunityGalleries/... id or a /SharedGalleries/... id. Must be a release build that supports the inline provider_config descriptor, and whose mrEnclave values are in the trusted registry.')
param imageId string = '/subscriptions/5efdd00a-be78-4dda-9d37-ab57482ed4dd/resourceGroups/sp-vm-images/providers/Microsoft.Compute/galleries/sp_vm_images/images/sp-vm-release/versions/523.0.0'

@description('Pinned Super Swarm services bundle. The one version a credential-free config still has to carry: the bundles come from a public GitHub Pages site, so they need egress but no token (ADR D4). Pin it — "develop" is republished in place. Always-on rook-ceph needs a bundle whose index.json lists rook-ceph.')
param servicesVersion string = 'v0.0.0-storage-tariffs-xn-r5'

// ---------------------------------------------------------------------------
// Customer domain (ADR D5)
// ---------------------------------------------------------------------------

@description('A domain you control, e.g. example.com. The cluster becomes authoritative for <globalId>.<baseDomain> once you publish the NS + glue delegation this deployment outputs; TLS is Let\'s Encrypt against those names.')
param baseDomain string

@description('Hostname of the Swarm UI and API. Empty means app.<globalId>.<baseDomain>, which is inside the delegated zone and therefore needs no DNS record of its own. A name outside that zone needs its own A records to the node addresses.')
param swarmDomain string = ''

@description('Hostname of the cluster PKI. Empty means ca.<globalId>.<baseDomain>, inside the delegated zone. Same caveat as swarmDomain.')
param pkiDomain string = ''

// ---------------------------------------------------------------------------
// Cluster identity (ADR D3, "Known limits") — read this before redeploying
// ---------------------------------------------------------------------------
//
// Three values make a cluster what it is. Minted afresh on a cluster that
// already exists, two of them break it:
//
//   networkId        is bound into the root CA (SUP-980), so a node that
//                    reboots onto a rewritten one can no longer enrol;
//   bootstrapBefore  closes the seed's creation window, so a fresh one
//                    RE-OPENS it on a live cluster and the next seed reboot
//                    that cannot reach a peer forks the swarm;
//   globalId         names the cluster's DNS zone, so a new one orphans the
//                    delegation the customer published.
//
// Hence: this deployment mints them only when told it is creating a cluster,
// publishes all three as outputs, and refuses to run in `existing` mode
// without them. Re-running with the outputs is a no-op; re-running without
// them fails the parameter check instead of quietly minting new values.

@description('`new` for the first deployment of this cluster: the identity below is minted and returned as outputs. `existing` for every later deployment of the SAME cluster: networkId, bootstrapBefore and globalId must all be passed back from those outputs, and nothing is minted.')
@allowed([
  'new'
  'existing'
])
param clusterIdentity string

@description('Cluster network id, from the first deployment\'s networkId output. Leave empty only when clusterIdentity is `new`.')
param networkId string = ''

@description('Seed creation deadline (RFC 3339), from the first deployment\'s bootstrapBefore output. Leave empty only when clusterIdentity is `new`.')
param bootstrapBefore string = ''

@description('Cluster global id — the label of its DNS zone — from the first deployment\'s globalId output. Leave empty only when clusterIdentity is `new`.')
param globalId string = ''

@description('INTERNAL. utcNow() is legal only in a parameter default, so the minted deadline has to be a parameter. Never pass it: pass bootstrapBefore instead.')
param mintedBootstrapBefore string = dateTimeAdd(utcNow('yyyy-MM-dd\'T\'HH:mm:ss\'Z\''), 'PT2H')

// ---------------------------------------------------------------------------
// Identity resolution and the redeploy guard
// ---------------------------------------------------------------------------

var identitySuppliedCount = (empty(networkId) ? 0 : 1) + (empty(bootstrapBefore) ? 0 : 1) + (empty(globalId) ? 0 : 1)
var identitySupplied = identitySuppliedCount == 3
var identityAbsent = identitySuppliedCount == 0

// Minted only in `new` mode. networkId and globalId are derived from the
// resource group rather than from newGuid(): a deployment that re-mints them
// then mints the SAME values, so the cluster survives the one mistake this
// guard exists to catch even when the guard is bypassed by re-selecting `new`.
// Two clusters still cannot collide — the resource group id is in the hash.
// bootstrapBefore cannot be derived from anything stable, so it is the one
// value a redeploy really has to carry back.
var mintedNetworkId = guid(resourceGroup().id, clusterName)
var mintedGlobalId = toLower(substring(replace(guid(resourceGroup().id, clusterName, 'global-id'), '-', ''), 0, 16))

var effectiveNetworkId = identitySupplied ? networkId : mintedNetworkId
var effectiveGlobalId = identitySupplied ? globalId : mintedGlobalId
var effectiveBootstrapBefore = identitySupplied ? bootstrapBefore : mintedBootstrapBefore

var identityOk = identitySupplied || (identityAbsent && clusterIdentity == 'new')

// ARM has no assert, so an unmet precondition has to fail evaluating a value
// the deployment needs. int() of a non-number does that, and — unlike json() —
// it quotes its argument back, so the whole message reaches the customer. The
// message interpolates clusterName so that Bicep cannot fold the call away at
// compile time. The guard sits on networkId, which every node's config carries,
// so it cannot be optimised out of the deployment either.
var identityFailure = 'Super Swarm parameter check failed for cluster "${clusterName}": clusterIdentity is "${clusterIdentity}" but networkId / bootstrapBefore / globalId were not all supplied. Pass all three back from the first deployment outputs (clusterIdentity=existing), or pass none of them with clusterIdentity=new to create a NEW cluster. Minting them over a live cluster strands its nodes and re-opens its creation window - see scripts/azure/template/README.md.'
var checkedNetworkId = identityOk ? effectiveNetworkId : string(int(identityFailure))

// ARM has no assert. dataDiskSizeGb >= stateDiskSizeGb would make the guest
// LUKS-format the OSD disk. Fail by evaluating int() of a non-number, the same
// technique as the identity guard. Interpolating clusterName keeps Bicep from
// folding the call away at compile time.
var osdDiskOk = dataDiskSizeGb > 0 && dataDiskSizeGb < stateDiskSizeGb
var osdDiskFailure = 'Super Swarm parameter check failed for cluster "${clusterName}": dataDiskSizeGb (${dataDiskSizeGb}) must be greater than 0 and smaller than stateDiskSizeGb (${stateDiskSizeGb}). The guest picks the largest extra disk as the LUKS state disk, and always-on rook-ceph needs a separate unused OSD disk.'
var checkedDataDiskSizeGb = osdDiskOk ? dataDiskSizeGb : int(osdDiskFailure)

// ---------------------------------------------------------------------------
// Derived names and addresses
// ---------------------------------------------------------------------------

var clusterZone = '${effectiveGlobalId}.${baseDomain}'
var effectiveSwarmDomain = empty(swarmDomain) ? 'app.${clusterZone}' : swarmDomain
var effectivePkiDomain = empty(pkiDomain) ? 'ca.${clusterZone}' : pkiDomain

var vnetAddressPrefix = '10.0.0.0/16'
var subnetAddressPrefix = '10.0.0.0/24'
// Azure reserves .0-.3 of every subnet, so the nodes start at .4.
var firstHostOctet = 4

var zoneList = empty(availabilityZones) ? [ '1' ] : availabilityZones
var useZones = !empty(availabilityZones)

var nodeNames = [for i in range(0, nodeCount): '${clusterName}-node-${i + 1}']
var nodeZones = [for i in range(0, nodeCount): zoneList[i % length(zoneList)]]

// ---------------------------------------------------------------------------
// Network
// ---------------------------------------------------------------------------

// Exactly the ports the guest firewall accepts from anywhere
// (src/rootfs/files/configs/usr/local/bin/hardening-vm.sh) and nothing else.
// Keep the two lists in sync. SSH is deliberately absent: a release image
// closes it, and this template only ever boots release images.
//
// 7946 (gossip) and 9443 (PKI enrolment) are node-to-node, but a node reaches
// its peers at the addresses in its own config, and those are the public ones
// (see nodes.bicep) — so the source is the Internet here too, exactly as it is
// for the clusters cluster.sh runs today.
resource nsg 'Microsoft.Network/networkSecurityGroups@2026-03-01' = {
  name: '${clusterName}-nsg'
  location: location
  properties: {
    securityRules: [
      {
        name: 'swarm-http'
        properties: {
          description: 'Gateway HTTP and the ACME http-01 challenge'
          protocol: 'Tcp'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '80'
          access: 'Allow'
          priority: 1000
          direction: 'Inbound'
        }
      }
      {
        name: 'swarm-https'
        properties: {
          description: 'Swarm UI, API and gateway'
          protocol: 'Tcp'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '443'
          access: 'Allow'
          priority: 1010
          direction: 'Inbound'
        }
      }
      {
        name: 'swarm-dns'
        properties: {
          description: 'Knot serves the cluster zone authoritatively; TCP carries zone transfers and answers above 512 bytes'
          protocol: '*'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '53'
          access: 'Allow'
          priority: 1020
          direction: 'Inbound'
        }
      }
      {
        name: 'swarm-gossip'
        properties: {
          description: 'SwarmDB memberlist gossip, TCP and UDP'
          protocol: '*'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '7946'
          access: 'Allow'
          priority: 1030
          direction: 'Inbound'
        }
      }
      {
        name: 'swarm-wireguard'
        properties: {
          description: 'WireGuard overlay between the nodes'
          protocol: 'Udp'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '51820'
          access: 'Allow'
          priority: 1040
          direction: 'Inbound'
        }
      }
      {
        name: 'swarm-measurement-api'
        properties: {
          description: 'Measurement API — how anyone verifies this node\'s attestation evidence'
          protocol: 'Tcp'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '9180'
          access: 'Allow'
          priority: 1050
          direction: 'Inbound'
        }
      }
      {
        name: 'swarm-pki'
        properties: {
          description: 'Cluster PKI: CA discovery and node enrolment'
          protocol: 'Tcp'
          sourceAddressPrefix: 'Internet'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '9443'
          access: 'Allow'
          priority: 1060
          direction: 'Inbound'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2026-03-01' = {
  name: '${clusterName}-vnet'
  location: location
  tags: {
    // The cluster identity, so a customer who loses the deployment outputs can
    // still read back what a later deployment has to pass in. checkedNetworkId
    // and not effectiveNetworkId: this is where the guard above fires.
    'sp-swarm-network-id': checkedNetworkId
    'sp-swarm-global-id': effectiveGlobalId
    'sp-swarm-bootstrap-before': effectiveBootstrapBefore
  }
  properties: {
    addressSpace: {
      addressPrefixes: [
        vnetAddressPrefix
      ]
    }
    subnets: [
      {
        name: 'nodes'
        properties: {
          addressPrefix: subnetAddressPrefix
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
    ]
  }
}

// One static public address per node. Static and not dynamic because the
// address is written into every node's config as its own `advertise_addr` and
// into the DNS glue the customer publishes: a reboot that changed it would
// strand the node and the delegation alike.
resource nodePublicIp 'Microsoft.Network/publicIPAddresses@2026-03-01' = [for i in range(0, nodeCount): {
  name: '${nodeNames[i]}-pip'
  location: location
  sku: {
    name: 'Standard'
  }
  zones: useZones ? [ nodeZones[i] ] : []
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
    idleTimeoutInMinutes: 4
  }
}]

resource nodeNic 'Microsoft.Network/networkInterfaces@2026-03-01' = [for i in range(0, nodeCount): {
  name: '${nodeNames[i]}-nic'
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Static'
          privateIPAddress: '10.0.0.${firstHostOctet + i}'
          subnet: {
            id: '${vnet.id}/subnets/nodes'
          }
          publicIPAddress: {
            id: nodePublicIp[i].id
          }
        }
      }
    ]
  }
}]

// ---------------------------------------------------------------------------
// The nodes
// ---------------------------------------------------------------------------

// A module, not a loop in this file, for one reason: every node's config lists
// EVERY node's address, and Bicep cannot index a resource collection from
// inside a lambda or a nested comprehension (BCP247/BCP248). Handing the
// addresses to a module as a plain array is the documented way round it, and it
// compiles into mainTemplate.json as an inline nested deployment — the package
// stays a single file.
module nodes 'nodes.bicep' = {
  name: '${clusterName}-nodes'
  params: {
    location: location
    nodeNames: nodeNames
    nodeNicIds: [for i in range(0, nodeCount): nodeNic[i].id]
    // The addresses the Swarm itself uses. Public, not the static private ones:
    // `swarm_db.advertise_addr` is what SwarmDB gossips as this node's address,
    // and swarm-cloud turns that same value into the NS glue of the cluster
    // zone and the gateway A records (swarm-cloud services/knot/main.py,
    // services/dns-manager/main.py). A private address there would publish a
    // delegation nobody on the Internet can follow.
    nodeAddresses: [for i in range(0, nodeCount): nodePublicIp[i].properties.ipAddress]
    nodeZones: nodeZones
    useZones: useZones
    vmSize: vmSize
    imageId: imageId
    stateDiskSizeGb: stateDiskSizeGb
    dataDiskSizeGb: checkedDataDiskSizeGb
    servicesVersion: servicesVersion
    networkId: checkedNetworkId
    globalId: effectiveGlobalId
    bootstrapBefore: effectiveBootstrapBefore
    baseDomain: baseDomain
    swarmDomain: effectiveSwarmDomain
    pkiDomain: effectivePkiDomain
  }
}

// ---------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------

@description('Pass these three back, with clusterIdentity=existing, on every later deployment of this cluster. Keep them: without them a redeploy is refused, and minting new ones breaks a live cluster.')
output clusterIdentityParameters object = {
  clusterIdentity: 'existing'
  networkId: effectiveNetworkId
  bootstrapBefore: effectiveBootstrapBefore
  globalId: effectiveGlobalId
}

output networkId string = effectiveNetworkId
output bootstrapBefore string = effectiveBootstrapBefore
output globalId string = effectiveGlobalId

@description('The DNS zone this cluster is authoritative for, once you delegate it.')
output clusterZone string = clusterZone

@description('Create these records in your own DNS, in the <baseDomain> zone. This is the only manual step: until the delegation resolves, the cluster cannot get a TLS certificate and the UI stays unreachable.')
output dnsDelegation string = nodes.outputs.dnsDelegation

output dnsDelegationRecords array = nodes.outputs.dnsDelegationRecords

// uri() rather than plain interpolation: ARM-TTK's "URIs Should Be Properly
// Constructed" requires it to wrap anything whose name ends in url or uri.
output swarmUiUrl string = uri('https://${effectiveSwarmDomain}', '/')
output swarmDomain string = effectiveSwarmDomain
output pkiDomain string = effectivePkiDomain

output nodePublicIpAddresses array = [for i in range(0, nodeCount): nodePublicIp[i].properties.ipAddress]
output nodeNames array = nodeNames

@description('What this deployment cannot do for you.')
output notes array = [
  'Publish the records in dnsDelegation before expecting the UI to answer: TLS is issued by Let\'s Encrypt against names under ${clusterZone}.'
  'The seed node is ${nodeNames[0]}. It may create the Swarm only until ${effectiveBootstrapBefore}; after that every node enrols into an existing one.'
  'The cluster does not survive losing all of its nodes at once - a Swarm keeps its PKI root and its data only while at least one node stays up. Nothing can rebuild it afterwards.'
  'This cluster is not connectable to the Super Protocol Marketplace: no OAuth client secret is shipped to a customer deployment. That is a documented limit of this release, not a fault.'
  'Keep the clusterIdentityParameters output. Every later deployment of this cluster needs it.'
]
