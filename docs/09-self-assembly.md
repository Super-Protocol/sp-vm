# 9. Cluster Self-Assembly (Design Record)

## Status

**Proposed.** SUP-979, stage 1 of SUP-978 ("Azure one-click Super Swarm"). The
CTO decides; stages 2+ implement.

This chapter is a *design record*, not a description of shipped behaviour.
Section 0 describes what exists, with a file and line reference for every claim;
everything after it was a proposal when this was written.

**D1, D2, D3, D4, D5 and D7 have since shipped** — SUP-981, SUP-982, SUP-983
and SUP-984 — and each of those sections carries an "as implemented"
subsection naming what the code does and where it deviates. D6 is still a
proposal.

The goal is that a customer can create a Super Swarm from a single ARM/Bicep
deployment: N confidential VMs created in parallel, with one static peer list,
no external orchestrator, no runtime hand-off of the CA, and no Super Protocol
credential anywhere in the customer's configuration.

---

## 0. What assembles a cluster today

### 0.1 The two boot modes and how one is chosen

`pki-vm-mode.service` runs `pki_configure_helper.py get-vm-mode`
(`src/rootfs/files/configs/pki-service/systemd/pki-vm-mode.service:26-34`),
which writes `init` or `normal` to `/etc/swarm/swarm-vm-mode`
(`src/rootfs/files/configs/pki-service/scripts/pki_configure_helper.py:645-670`).
That single word selects the boot path, through two `ExecCondition`s:

| Unit | Condition | Line |
|---|---|---|
| `pki-cert-init.service` — generates a new root CA, chain and swarm key | `vm-mode == init` | `pki-service/systemd/pki-cert-init.service:25` |
| `pki-authority-sync.service` — enrols with an existing authority | `vm-mode == normal` | `pki-service/systemd/pki-authority-sync.service:24` |

`detect_swarm_pki_state`
(`src/rootfs/files/configs/pki-service/scripts/pki_configure_helper.py:454-528`)
decides, from three fields of `/sp/swarm/config.yaml` plus one declaration:

- `swarm_db.join_addresses`, `pki_authority.caBundle`, `pki_authority.servers`
  — all three non-empty → `normal` (`:494-501`);
- any one of the three set and the others empty → hard error (`:503-508`);
- all three empty and `swarm_db.bootstrap: false` → hard error (`:510-517`);
- all three empty, `swarm_db.bootstrap` absent → warn, `init` (`:519-527`);
- all three empty, `swarm_db.bootstrap: true` → `init` (`:528`).

Peer knowledge wins over the bootstrap role on purpose: that is what lets the
node that created a swarm come back as an ordinary member (`:454-467`,
SUP-655).

### 0.2 Nothing survives a reboot inside the guest

The state disk is wiped and re-encrypted with a fresh random key on **every**
boot (`src/initramfs/files/init.sh:243-258`). `/etc/swarm/swarm.key`,
`/etc/super/certs/` and `/sp` are all gone when a VM comes back
(`docs/02-first-vm-bootstrap.md:183-189`). The guest therefore has no way to
remember "I have already bootstrapped": any such decision must be re-derived
from the configuration and from the network on every boot.

### 0.3 What the external orchestrator does that a template cannot

`scripts/azure/cluster.sh` does four things an ARM/Bicep template has no
equivalent for:

1. **Creates nodes one at a time.** `cmd_up` loops over the specification and
   waits for each node to serve the cluster CA before starting the next
   (`scripts/azure/cluster.sh:838-848`).
2. **Learns the CA at runtime and writes it into each joiner.** It fetches the
   root from the bootstrap node's `GET https://<ip>:9443/api/v1/pki/certs/ca`
   (`:160-162`), checks it has exactly one self-signed root
   (`scripts/azure/cluster_config.py:213-225`), stores it, and renders it into
   every join node's `pki_authority.caBundle` (`cluster_config.py:197-205`,
   `cluster.sh:690`).
3. **Rewrites the bootstrap node's own config afterwards.**
   `promote_bootstrap_config` (`cluster.sh:607-663`, called from `up` `:850`,
   `add` `:951` and `refresh-configs` `:1122`) re-renders the bootstrap node's
   `provider_config` as a *join* config as soon as a second node serves the CA,
   and re-uploads it with `--no-restart`. Without that rewrite the bootstrap
   node's next boot takes the `init` branch again and creates a second,
   unrelated chain and swarm key (`cluster.sh:607-613`, SUP-655).
4. **Carries Super Protocol credentials into the guest.** The
   `provider_config` template holds `github.token`, `powerdns_api_key` and —
   in `swarm/openresty.yaml` — our ACME EAB
   (`scripts/azure/CLUSTER_EN.md:106-179`).

### 0.4 What happens today when the whole cluster restarts

Worth stating plainly, because every proposal below has to be judged against
it. After `promote_bootstrap_config` has run, **every** node's config is a join
config with `swarm_db.bootstrap: false` (`cluster_config.py:203`). On a
simultaneous restart of all nodes:

- every node wipes its state disk (§0.2), so no node holds the PKI material;
- every node resolves `normal` (§0.1), so no node may create a chain;
- `pki-authority-sync` retries forever against peers that will never have an
  authority to answer with.

**A full-cluster restart loses the cluster today.** It does not fork it: the
cluster stays visibly down and is recoverable only by re-creating it. Any new
seed rule must preserve "down, not forked" — a rule that silently rebuilds an
*empty* cluster in that case is strictly worse than today, because the
operator's monitoring goes green over an empty SwarmDB.

### 0.5 Prior art: the OpenStack host-side boot guard

`swarm-cloud/tools/spvm/spvm_cloud.py` already solves half of this for the
H200 stand. `boot_guard_verdict` (`:482-510`) refuses a boot whose
`provider_config` carries a bootstrap role while any other node of the cloud
still serves the swarm CA, precisely to stop a `systemctl restart` from forking
the cloud (`:419-439`, SUP-490). It allows the boot when no peer answers
(`:497-499`). That is a connectivity-only rule, it runs on the *hypervisor*
(where an Azure customer has nothing), and its "no live peer" case has exactly
the full-restart hazard of §0.4. Both facts shape D3.

---

## Decisions at a glance

| # | Question | Decision |
|---|---|---|
| D1 | Config surface | One opt-in gate, `pki_authority.caDiscovery: peers`, read before anything else; today's branches untouched and unreachable when the gate is absent. |
| D2 | CA discovery | Joiner fetches the root from its listed peers and verifies it with the existing root checks plus a **new** `networkID` extension in the root. Disagreeing peers → refuse, never pick. |
| D3 | Seed rule | Permit-and-quiet: one declared seed may `init` only while a template-set deadline has not passed *and* no listed peer has served a CA for a quiet window. Quorum rejected. |
| D4 | Private credentials | **Bake** all six private runtime artifacts into the image, each pinned to an exact version by digest. Nothing is published and no repository or package changes visibility. `powerdns_*`, the ACME EAB and the Marketplace OAuth fragment become *absent*; `tags.*` and `github.token` stay as optional overrides for operator configs. |
| D5 | Domain and TLS | First release: customer-supplied domain, customer's own DNS, Let's Encrypt without EAB. The registration service is a later option. |
| D6 | Compatibility | `cluster.sh`, OpenStack, GCP and bare metal unchanged by construction (the gate is absent in all of their configs); proven by a table test plus a `cluster.sh up` on the release. |
| D7 | *(addendum)* Config delivery | Once the config holds no secret, deliver it inline in Azure `userData` and drop the per-VM storage account. |

---

## D1. Config surface

### Decision

Add **one** gate field and three fields that are read only when the gate is on:

```yaml
pki_authority:
  networkID: "<generated per deployment>"   # existing, required
  caDiscovery: peers                        # NEW — the gate

swarm_db:
  node_name: "<node>"                       # existing
  peers:                                    # NEW — static, includes self
    - "10.0.0.4:7946"
    - "10.0.0.5:7946"
    - "10.0.0.6:7946"
  seed: true                                # NEW — exactly one node sets true
  bootstrap_before: "2026-12-02T16:35:00Z"  # NEW — see D3
```

Self-assembly is active **iff** `pki_authority.caDiscovery == "peers"`.

`detect_swarm_pki_state` gets one early return, inserted after the two existing
mapping validations (`:468-475`) and before the first `has_non_empty_value`
call (`:477`):

```python
    ca_discovery = read_ca_discovery(pki_authority)   # None when the key is absent
    if ca_discovery is not None:
        return detect_self_assembly_state(swarm_db, pki_authority)
    # ... today's body from :477 onwards, unchanged
```

Rules inside the new branch:

- `swarm_db.peers` must be a non-empty string list (same shape as
  `join_addresses`, so `read_string_list` `:539-555` is reused);
- `pki_authority.caBundle`, `pki_authority.servers`, `swarm_db.join_addresses`
  and `swarm_db.bootstrap` must all be **absent or empty** — a config that
  carries both surfaces is rejected, not reconciled;
- the branch returns the same two values, `init` or `normal`, so no unit file,
  `ExecCondition` or downstream consumer changes.

`build_sync_client_pki_authority` (`:603-642`) additionally learns to render a
`caDiscovery` key and `servers` derived from `swarm_db.peers` minus this node's
own address, with `caBundle` omitted.

`generate-swarm-db-config.sh` needs the same list for
`memberlist.join_addresses`, and asks the helper
(`swarm-db-join-addresses`) rather than reading the config itself, so the gate
is still read in exactly one place. On this path there is no
`swarm_db.join_addresses` to render from — no orchestrator writes one — so the
gossip bootstrap list is `swarm_db.peers` minus this node on the memberlist
port: the same derivation as the PKI servers (`self_assembly_peer_addresses`),
a different port. Rendering only the legacy field gave every node of a
deployment an empty bootstrap list, so each one formed a single-node swarm while
its PKI chain assembled normally (SUP-988) — the shape §"Why a fork is
unrecoverable here" says nothing heals.

**And the seed is the exception to that list (SUP-984).** `peers` minus self is
right for a node enrolling into a swarm and deadlocks the one creating it.
swarm-db treats a failed *initial* join as fatal — a non-empty
`memberlist.join_addresses` whose join fails returns an error and the process
exits (`swarm-db cluster/cluster.go:336-342`). On a deployment that does not
exist yet, nothing is listening on any peer and nothing can be: a worker cannot
start swarm-db until it has the seed's CA, and the seed is what serves it. So
the seed's swarm-db exited and systemd restarted it every 5 s;
`swarm-services.service` (`Requires=swarm-db.service`) went with it, the PKI
authority never stayed up, and `:9443` and `:7946` never opened. The one node
able to break the tie was the one blocked on the others, and from outside all
three looked merely slow until the 1800 s budget ran out. The legacy bootstrap
path never hit it because it renders `join_addresses: []`, which swarm-db logs
as "Starting as first node in cluster".

So the bootstrap list is a function of the vm-mode as well as the gate:
`init` renders `[]`, `normal` renders `peers` minus self.
`generate-swarm-db-config.sh` passes the word `pki-vm-mode.service` already
wrote; the renderer reads it rather than recomputing it, because
`detect_swarm_pki_state` probes peers and persists the quiet-window timestamp
and a second call could disagree with the verdict the boot is already acting
on. An unreadable word renders nothing and stops swarm-db: neither default is
safe — `[]` on a worker is SUP-988, `peers` on a seed is this deadlock.

This costs nothing on the seed's own reboot. By then its peers serve a CA, so
condition 3 of the seed rule fails, it resolves `normal`, and it rejoins the
swarm it created — which is the behaviour D3 describes.

### Why this shape

- **The gate is one key, and it is the only thing that can divert the
  function.** A reviewer can prove "a config without `caDiscovery` takes today's
  path" by reading three lines, which is the property D6 has to defend.
- **`swarm_db.bootstrap` is not widened to `auto`.** It is a strict
  three-valued boolean today (`read_optional_bool` `:446-451`, asserted by
  `test_bootstrap_must_be_a_boolean`), and it answers a different question:
  "may this node create a swarm *when it knows of no peers*". In self-assembly
  the node always knows its peers and may still create a swarm, so overloading
  the field would hide the distinction. Rejected.
- **`peers` is separate from `join_addresses`.** `join_addresses` is "nodes
  that are already in the swarm" and is written by the orchestrator;
  `swarm_db.peers` is "every node of this deployment, including me" and is
  written once by the template and never changed. Reusing the name would make
  the two surfaces indistinguishable in a rendered config and break the
  all-empty/all-set invariant that `:503-508` exists to enforce.
- **A seed index instead of `seed: true`** was considered (template passes
  `seed_index: 0` and every node compares it to its own position in `peers`).
  Rejected: it requires every node to know its own index, which on Azure means
  matching its own IP against the list — an extra failure mode (multi-NIC,
  NAT) for no benefit, since Bicep can give VM 0 a different `userData` in the
  same `copy` loop anyway.

---

## D2. CA discovery

### Decision

A node with `caDiscovery: peers` and no `caBundle` obtains its trust anchor
like this:

1. For every address in `swarm_db.peers` except its own, `GET
   https://<host>:9443/api/v1/pki/certs/ca` (the endpoint `cluster.sh:160-162`
   already uses), TLS verification disabled for this one request — the bundle
   being fetched *is* the anchor, and it is verified by content, not by
   transport.
2. Collect every root offered within the attempt window. **If two peers serve
   roots with different SHA-256 fingerprints, refuse.** Do not pick one, do not
   prefer the first or the lowest address.
3. Run the existing root checks on the single root that remains
   (`tee-pki/packages/pki-sync-client/src/root-certificate-verifier.ts:185-373`):
   exactly one self-signed root (`:81-92`), the `networkType` extension equals
   this node's local network type (`:129-147`, `:246-254`), the root carries
   TEE evidence (`:279-290`), the evidence verifies and is not a debug VM
   (`:302-313`), and the `mrEnclave` computed from it is signed by Super
   Protocol's key and present in the trusted registry (`:347-362`).
4. **New:** the root must carry a `networkID` extension equal to
   `pki_authority.networkID` of this node's own config. A root without the
   extension is refused *in discovery mode only*.
5. Enrol as today. `verifyRootCertificatesMatch`
   (`root-certificate-verifier.ts:94-127`, called from
   `sync-client.ts:319-323`) keeps comparing the authority's response against
   the now-discovered anchor, unchanged.

The implementation belongs in `pki-sync-client`, not in sp-vm shell: the fetch,
the four content checks, the `networkID` comparison and the response
fingerprint check then all live in one package with one test suite, and
`caBundle` simply becomes optional in `SwarmEnvSchema`
(`tee-pki/packages/pki-sync-client/src/config.ts:15-31`). sp-vm renders the
config and nothing else.

### Accepted deviations from this decision, as implemented

Recorded here because the record is what later work reads, and because both
were deliberate rather than incidental.

1. **The `networkID` comparison runs FIRST, not as step 4.** Step 3's five
   checks are listed above as a sequence ending in the `mrEnclave` registry
   lookup, and step 4 then asks about the extension. SUP-980 put the comparison
   ahead of every other extension check
   (`pki-sync-client/src/root-certificate-verifier.ts`,
   `verifyRootCertificateTrust`). Two reasons. A root belonging to another
   swarm is then always refused with the typed error — `ca-discovery-root-mismatch`
   rather than whichever of the five it happened to fail first — which is the
   whole point of naming the refusal. And the five checks short-circuit on an
   `untrusted` network type, returning before any evidence work; a `networkID`
   check placed after them would simply not run on an untrusted network.
2. **`networkTypeFile` is MANDATORY whenever `requireNetworkID` is set.** On
   the pinned path it is optional, and `resolveLocalNetworkType` defaults to
   `untrusted` when it is absent — which skips TEE evidence verification
   entirely. That default is safe behind an operator's pin and not safe behind
   a peer-supplied root, so a discovering node must state its network type
   instead of inheriting the default. `SyncClient` refuses the combination at
   construction, before any peer is contacted.

A third, smaller one, in sp-vm rather than tee-pki: **`networkID` is rendered
into the `generate-chain` root entry for every provider that declares one**,
not only for a self-assembly seed. A seed MUST have it — a root without the
extension is refused by every joiner that discovered it, so the deployment
would never assemble and every joiner would report
`ca-discovery-root-mismatch`. Making it conditional on `caDiscovery` would have
been the narrower change, but a pinned root is verified without the extension
ever being read (SUP-980), so rendering it unconditionally costs an
orchestrator-created swarm nothing and leaves it discoverable later. A config
that declares no `networkID` still renders no extension, so no existing
provider path can start failing on a field it never set.

### Confirmation: the root does not carry `networkID` today

Asked for in SUP-979 Q2, and confirmed on both sides:

- **Generation.** `generateRootCertificate`
  (`tee-pki/packages/pki-attestation-engine/src/certificateGenerator.ts:124-171`)
  writes exactly three extensions into the root: challenge type (`:136-139`),
  `networkType` (`:142-147`) and the serialized TEE evidence (`:149-157`).
  `processRootCertificate`
  (`tee-pki/packages/pki-cert-generator/src/chainGenerator.ts:274-325`) passes nothing
  else. There is no `networkID` OID in
  `tee-pki/packages/pki-common/src/constants.ts:1-19`.
- **Verification.** `verifyRootCertificateTrust` reads only
  `OID_CUSTOM_EXTENSION_NETWORK_TYPE` (`root-certificate-verifier.ts:129-147`)
  and never looks at a network *ID*.
- **Where `networkID` *is* checked.** Authority-side, against the enrolling
  node's challenge:
  `tee-pki/packages/pki-authority-service/src/api/pki/pkiApiService.ts:84-99` (skipped
  for `Token` challenges, `:22`). The documented behaviour in
  `docs/02-first-vm-bootstrap.md:169-173` and `docs/03-node-join.md:92` is this
  check, not a root-certificate check.

So `networkID` is a **new** extension (proposed OID `1.3.6.1.3.8888.5`, next
free sibling of the `networkType` OID `1.3.6.1.3.8888.4`), written at
`generate-chain` time from the same `pki_authority.networkID` the authority
already loads, and documented in the table at `docs/06-pki.md:42-58`.

### What exactly replaces the operator pin

The pin is not the trust anchor people assume it is. Step 3 above already
proves, without any operator input, that *the root was created inside a genuine
Super Protocol confidential VM whose measurement is signed by Super Protocol's
own RSA-3072 key* — that key is compiled into the image
(`sp-nodejs-addons/attestation-common/src/mrenclave-signature.ts:14-15`) and the
registry it indexes is the public `signatures/` folder of this repository
(`:5-6`, `:92-110`). Discovery loses exactly **one** property the pin provided:
*which* swarm. Two things restore it:

1. **`networkID` in the root (step 4)** turns "some genuine sp-vm" into "a
   genuine sp-vm whose operator configured *my* `networkID`".
2. **The peer list (step 1)** bounds where the root may come from to the
   addresses the deployment itself wrote.

Residual risk, stated honestly: `networkID` is documented as *not a secret*
(`docs/02-first-vm-bootstrap.md:169-170`), so an attacker who both knows a
victim's `networkID` and can occupy one of the victim's listed peer addresses
can serve a root the victim accepts. The second half of that is already hard
(the addresses are inside the customer's own deployment), but the first half
must not be trivial. Hence:

> **The template must generate `networkID` per deployment** (Bicep
> `newGuid()`), never default it and never invite the customer to type one. A
> shared default such as `swarm` would make every one-click deployment in the
> world mutually confusable. **Generate it once**, expose it as a deployment
> output, and take it back as an explicit parameter on any later deployment of
> the same cluster — `newGuid()` returns a new value on every run, so a
> redeploy that re-mints it strands every node that reboots afterwards (D3,
> "Known limits"). This is a requirement on SUP-984, not a nice-to-have.

Note that an existing protection already limits the damage: an authority
refuses to sign a challenge whose `networkID` differs from its own
(`pkiApiService.ts:94-98`), so a joiner that discovers a foreign root fails
enrolment anyway. Step 4 converts that late, opaque refusal into an early,
named one — which is most of its practical value.

### Peers serving different roots

Refuse. `ca-discovery-root-conflict`, published to
`/run/sp-health/pki-authority-sync.json` with the fingerprints and the
addresses that served them, and retried by the existing
`Restart=on-failure`/`RestartSec=60` loop
(`pki-service/systemd/pki-authority-sync.service:21-22`) in case the
disagreement is transient.

Two roots in one deployment means the swarm has already forked. Picking one
arm cements the fork — and because the two arms have different swarm keys as
well as different roots, nothing can ever merge them (D3). A node that waits
loudly is recoverable; a node that guesses is not.

### Rejected alternatives

- **Keep the operator pin, have the template read the CA back out of VM 0 and
  into the others.** This is `cluster.sh`. An ARM deployment cannot do it:
  there is no step that runs after VM 0 is serving and before VM 1 boots.
- **Trust the first peer that answers.** Silently picks an arm of a fork, and
  turns a transient reachability difference into a permanent topology.
- **Pin a root *fingerprint* instead of the root.** The template would still
  have to learn the fingerprint at runtime; same impossibility, less material.
- **Do the fetch and the checks in sp-vm shell, calling `openssl`.** Would
  duplicate the evidence and registry logic that already exists in
  `pki-sync-client`, in bash, on the boot path.

---

## D3. Seed rule and split-brain guard

### Decision — permit-and-quiet

A node may take the `init` branch only when **all three** hold:

1. `swarm_db.seed: true` in its own configuration (exactly one node per
   deployment);
2. the current time is before `swarm_db.bootstrap_before`, an RFC 3339 instant
   the template sets to *deployment time + 2 h*;
3. no address in `swarm_db.peers` has served a root on `:9443` during a
   continuous quiet window of `N = 10` minutes, each probe being the same
   request as D2 step 1.

Otherwise the node resolves `normal` and enrols — waiting, with a published
reason, for as long as that takes.

The three conditions are evaluated in that order, cheapest first, and each
failure is published to `/run/sp-health/` with its own `reason_class`:
`seed-not-declared`, `bootstrap-window-closed`, `peer-serves-ca`.

### What each condition is for

- **(1) `seed: true`** removes the race entirely at creation time: a worker can
  never create a swarm, however the network behaves, so two nodes can never
  both `init` in the same deployment.
- **(3) the quiet window** makes the seed's *own* reboot safe. On reboot the
  peers are up and serving, condition 3 fails immediately, and the seed enrols
  into the swarm it created — which is exactly what
  `promote_bootstrap_config` achieves today by rewriting the config, without
  rewriting anything. That is the whole of SUP-982.
- **(2) the deadline** is what keeps §0.4 true. It is the only condition that
  can distinguish "a cluster that has never existed" from "a cluster whose
  nodes all happen to be down right now", because that distinction is not
  observable from the network at all.

### As implemented (SUP-982)

The rule is `seed_rule_verdict`
(`src/rootfs/files/configs/pki-service/scripts/pki_configure_helper.py`), a
function of `seed`, `now` vs. `bootstrap_before` and the probe results, reached
from the self-assembly branch SUP-981 added to `detect_swarm_pki_state`. Every
row of the table below is a unit test over those three inputs, so the whole of
D3 is checkable without an Azure deployment — the property `boot_guard_verdict`
has on the OpenStack side (§0.5).

Five things the decision needed that the decision itself does not say:

**The quiet window accumulates across attempts; nothing sleeps through it.**
`pki-vm-mode.service` makes one bounded attempt of 180 s under
`TimeoutStartSec=240` (SUP-375), so a 600 s wait does not fit in one attempt and
raising the timeout to make it fit would hand *every* node — self-assembling or
not — a 14-minute boot gate. Instead the start of the current silence streak is
kept in `/run/sp-seed-rule/quiet-since` and each attempt probes once: a peer that
answers clears the streak, silence extends it, and `init` is resolved on the
first attempt that finds ≥ 600 s of it. While the streak is short the helper
writes **no** mode file and exits `75` (`EX_TEMPFAIL`), so
`pki-cert-init.service` and `pki-authority-sync.service` both stay
`ExecCondition`-skipped and the unit's existing
`Restart=on-failure`/`RestartSec=30` loop owns the wait. That is the SUP-375
contract applied unchanged, with no new timer and no new unit. It also samples
better than a single sleep would: ~20 probe rounds spread over the window are
~20 independent chances to see a peer that came back.

**A retry is not a failure, and `sp-boot-attempt.sh` has to be told which code
means which.** The runner treats every non-zero exit alike (`:367`,
`:390-391`), so without a way to tell them apart the ten minutes an ordinary
fresh deployment spends waiting would publish `state: failed`,
`reason_class: exit-75` in `pki-vm-mode.json` — this unit's **gate** record,
contradicting the `attempting` in `pki-seed-rule.json` — and print the full
~25-line failure block, `--impact` lines included, on the one diagnostic
channel a `-release` guest has. Every healthy deployment would read as an
incident, on exactly the path SUP-984's QA inspects through the Azure boot
diagnostics.

So the runner gains an opt-in `--retry-exit-code <n>` (repeatable), and
`pki-vm-mode.service` passes `--retry-exit-code 75`. On a declared code the
runner writes `attempting` / `retry-pending`, prints one short
`[pki-vm-mode] waiting (attempt N): ...` line, keeps the console throttle key
up to date so a *real* failure arriving after a run of retries still prints its
block, and exits with the code rather than `0` — `RemainAfterExit=yes` would
otherwise treat the unit as started and stop the very loop that is doing the
waiting. `0`, `124`, `137` and `143` are refused as retry codes: those are
success and the unbounded-attempt verdicts, and a unit able to downgrade them to
a quiet retry would silence the state the runner exists to surface. A unit that
declares no retry code behaves exactly as it did before the flag existed, which
is the compatibility claim for the other three gate units.

Because the runner publishes no `ttl_sec`, an `attempting` record never goes
stale (tee-pki `node-health.ts`, `isStale`), so the rollup reads `booting` for
as long as the window lasts — the correct verdict for a node that is still
deciding.

The streak lives in `/run`, which is tmpfs, so it cannot survive a reboot —
required rather than incidental, because "has any peer served a CA *since this
node booted*" is a per-boot question. It is validated by content, not existence:
an empty or non-numeric sentinel means "no streak", the lesson
`sp-node-serving-probe`'s `first-run` sentinel paid for. A sentinel that cannot
be *written* is the safe direction — the window never completes, so the seed
never creates a swarm — but it is also a state nothing else explains, so the
published `reason` says so rather than leaving the node in `attempting` for the
rest of its life with no cause named.

**`swarm_db.bootstrap_before` is mandatory on a declared seed**, and parsed on
every self-assembly node so a typo in a field the template renders identically
everywhere fails on the first node to boot rather than on the one node whose
decision needs it. A seed without a deadline is condition 2 removed, which is
exactly the §0.4 hazard. A window more than 24 h wide is warned about and not
refused: the field is the operator's to choose, and refusing would strand a
cluster that is otherwise fine.

**A probe that could not run is not silence.** Silence is the one observation
that lets a seed create a swarm, so a missing or unusable `curl` would otherwise
read as "no peer answered" on every peer at once — the exact input that forks a
live cluster. A raised probe fails the whole decision, clears the streak so the
window is not credited with time nothing was watching, and leaves the retry to
systemd. An attempt systemd *kills* mid-probe is the one case that cannot clear
anything, so the window is a best-effort observation of the network and
condition 1 remains the only unconditional guarantee against a double `init`. The probed addresses come from the same derivation as the servers CA
discovery is given (`self_assembly_peer_servers`), so the two cannot drift: a
seed that probed an address discovery never asks, or skipped one it does, would
decide on evidence about a different set of nodes than the one it is about to
join.

**Every outcome publishes its class** to `/run/sp-health/pki-seed-rule.json` —
`seed-not-declared`, `bootstrap-window-closed`, `peer-serves-ca`,
`seed-quiet-window` (the only `attempting` one) and `seed-may-create-swarm` —
plus one boolean per condition the rule *actually evaluated*, so the record never
claims a check the rule short-circuited past. `gate` is **false**: the gate for
`pki-vm-mode.service` is already published by `sp-boot-attempt` as
`pki-vm-mode.json`, and a second gate record for one unit would make the rollup
count it twice. No peer address reaches the record — `authority_servers` in
`pki-authority-sync.json` already names them and `:9180` is plain HTTP on a port
opened with no source restriction — so the addresses go to the console only.

One addition to the residual risks below: the quiet window is measured on the
same wall clock as condition 2, so a clock that steps *forward* mid-window
shortens it. A clock that steps backwards restarts the streak rather than being
credited with it. Both sit inside the clock risk already accepted here; a
monotonic source would not help, because the rollback attack the risk is about
needs a partition anyway.

### Failure modes

| Scenario | Outcome |
|---|---|
| Normal creation | Seed waits out the quiet window (~10 min), creates the swarm, workers discover its root and enrol. Workers may spend that window in `normal` retrying; the existing `RestartSec=60` loop covers it. |
| Seed reboot, peers healthy | Condition 3 fails at once → seed enrols. Original root and swarm key survive. |
| Seed reboot, peers unreachable, still inside the window | Seed re-creates a swarm. **Fork**, if the peers were alive and merely partitioned from the seed. Mitigated only by keeping the window short — this is the residual risk of the design, and the reason the window is hours, not days. |
| Seed reboot after the window | Condition 2 fails → seed enrols, waits forever if nobody answers. Down, never forked. |
| Partition during creation (seed on one side, workers on the other) | Seed creates the swarm; workers cannot see it and keep retrying; they enrol when the partition heals. No fork — workers cannot `init`. |
| Full-cluster restart, after the window | Every node resolves `normal`, nobody has the PKI material, cluster stays down. **Identical to today (§0.4).** |
| Full-cluster restart, inside the window | Seed re-creates an empty swarm; workers join it; SwarmDB is empty. The window is sized so that this can only happen within hours of the deployment, when there is nothing to lose. |
| Seed VM never comes up | Cluster never forms. Same single point of failure as today's bootstrap node. |
| **The customer re-runs the same deployment over a live cluster** | Two distinct breakages, both from Bicep template functions that return a *new* value on every run. `newGuid()` gives the deployment a different `networkID`, so a node that reboots onto the rewritten config can no longer enrol — its challenge is refused by its own authority (`tee-pki/packages/pki-authority-service/src/api/pki/pkiApiService.ts:94-98`) and, with D2 step 4, its discovered root is refused too. `utcNow()` gives a fresh `bootstrap_before`, which **re-opens the creation window on a cluster that already exists** — so the next seed reboot that cannot reach a peer forks it. See the SUP-984 requirement below. |

### Why a fork is unrecoverable here, and why that sets the bar

SwarmDB is a CRDT store gossiping over `memberlist`
(`swarm-db/crdt/lww_register.go`,
`sp-vm/src/rootfs/files/configs/usr/local/bin/generate-swarm-db-config.sh:59-79`)
— there is no Raft, no quorum and no leader election at the storage layer. Two
separately-`init`ed swarms differ in **both** the PKI root and the memberlist
encryption key (`/etc/swarm/swarm.key`, generated per `init` at
`pki_configure_helper.py:759-783`), so their nodes cannot even exchange gossip,
let alone reconcile. There is no "heal the partition later". Every rule below
is judged on whether it can produce two roots, not on how fast it converges.

### Rejected alternatives

- **(a) alone — "seed inits if no peer answers for N minutes".** This is the
  OpenStack guard (§0.5) with a timer. It handles creation and the seed's own
  reboot correctly, and it is the *wrong* answer for §0.4: after a
  full-cluster restart no peer answers, so the seed rebuilds an empty cluster
  and the deployment looks healthy while every cloud, secret and user is gone.
  Condition 2 is the single addition that closes this.
- **(b) alone — "init only while an external one-shot marker is set".** The
  right instinct, but every *clearable* marker on Azure costs more than it is
  worth. A flag in `userData` cannot be cleared by the template that set it
  (ARM has no post-deployment step), and clearing it later needs an
  `az vm update` by someone with write access. An Azure VM tag read from IMDS
  is clearable, but only by a principal with RBAC on the VM — which would mean
  giving each confidential VM a managed identity with write permission on
  itself, i.e. adding a control-plane credential to a machine whose whole
  selling point is that it holds none. Replacing "one-shot" with
  "time-bounded" gets the same protection with no Azure write path, no
  identity and no permission: condition 2 is a field in a config whose
  integrity is already covered (its SHA-256 is in `userData`,
  `src/rootfs/files/configs/usr/local/bin/provider-config.sh:86-92`). The guest
  needs only roughly-correct wall-clock time — which the host supplies and
  which nothing in the TEE attests, so condition 2 guards against accident and
  not against a hostile host. That limit is stated in full under "Residual
  risks accepted with this decision" below; it is not a reason to prefer a
  clearable marker, because every clearable marker on Azure is equally under
  the control of whoever controls the subscription.
- **(c) quorum — "seed inits only if a majority of listed peers answer and
  report *no swarm*".** Rejected on two grounds. First, it does not solve the
  problem it looks like it solves: after a full-cluster restart every node
  truthfully reports "no swarm" (§0.2), the majority is satisfied, and the seed
  forks an empty cluster exactly as in (a). The restart hazard is not a
  connectivity question, so no connectivity-based rule can answer it. Second,
  it costs a new cross-node protocol: `:9443` today either serves a CA or does
  not answer, so "I am up and I have no swarm" would need a new endpoint
  (`:9180` node-health answers early enough to carry it,
  `scripts/azure/cluster.sh:45-50`) plus a liveness/readiness distinction, and
  a new quorum code path on the boot gate. For a 3-node deployment that buys
  nothing over condition (1), which already makes a double-`init` impossible.
- **"Let any node init if none answers."** Rejected outright: N nodes booting
  in parallel is N chances to fork, which is the exact thing sequential
  creation exists to prevent.

### Residual risks accepted with this decision

**The guard depends on the clock, and the host owns the clock.** Condition 2
compares wall-clock time against `bootstrap_before`, and on a confidential VM
the time comes from the host (NTP or the hypervisor); nothing in the TEE
attests it. A malicious host can therefore roll a seed node's clock back to
inside the creation window *and* cut that node off from its peers, which is
exactly the combination that makes the seed create a second, empty swarm. The
cluster forks: its integrity and availability are hit.

This is accepted. **Confidentiality is not affected** — the fork is a new,
empty swarm with its own root and swarm key, it holds none of the original
cluster's data, and the original nodes' memory and state disks stay sealed
against the host throughout. And the host can already deny the cluster's
availability outright by simply not booting the VMs, so an attacker with that
much control gains a different-shaped outcome rather than a new capability.
What it does mean is that condition 2 is a guard against *accident* — a
reboot, a service-healing event, a redeploy — and not a defence against a
hostile host. The ADR makes no stronger claim for it, and neither should the
Marketplace copy.

No alternative removes this. A monotonic or attested time source would have to
come from outside the VM, which means a network dependency on Super Protocol
on every boot — the thing this whole stage exists to remove (D5) — and the
host can block that too.

**The partition-inside-the-window case** (row 3 of the table above) has no
mitigation beyond keeping the window to hours. It is the price of having a
rule that can create a cluster at all without an external orchestrator.

### Known limits to write down for SUP-984 and the Marketplace copy

A self-assembled cluster, like every cluster today, does not survive the loss
of all its nodes at once. This must be stated in the template documentation,
and the template should default to nodes in separate availability zones so that
a single zone outage cannot take them all.

**A redeployment is not idempotent unless the template makes it so.**
`newGuid()` and `utcNow()` are evaluated afresh on every deployment, so a
customer who re-runs the template over a live cluster silently rewrites its
identity and re-opens its creation window (see the table above). SUP-984 must
therefore: generate `networkID` and `bootstrap_before` only when they are not
supplied, expose both as ARM **outputs** of the first deployment, and declare
both as explicit template **parameters** that any later deployment of the same
cluster is required to pass back in. A redeploy with the original values is
then a no-op on both fields; a redeploy without them must fail the parameter
check rather than quietly mint new ones.

### As implemented (SUP-984)

`scripts/azure/template/main.bicep` carries the three identity values
(`networkId`, `bootstrapBefore`, `globalId` — D5's correction added the third)
as parameters that default to empty, publishes all three as outputs and as tags
on the cluster's VNet, and takes a fourth, `clusterIdentity`, with **no default
value** and only two allowed values, `new` or `existing`. Anything other than
"all three supplied" or "none supplied with `clusterIdentity: new`" fails
template evaluation, which is before a single resource is touched and is what
`az deployment group what-if` reports too. ARM has no assertion, so the guard
is `int()` of the failure message: it fails the same evaluation and, unlike
`json()`, quotes its argument back, so the reason reaches the customer. It sits
on the value every node's `networkID` is read from, so it cannot be optimised
out.

Two deviations from this section, both deliberate:

- **`networkID` and `global_id` are not `newGuid()`.** They are derived from
  the resource group's id and the cluster name, so a deployment that re-mints
  them re-derives the *same* values and the cluster survives the mistake even
  when the guard is bypassed by re-selecting `new`. Two clusters still cannot
  collide: the resource group's id is in the hash. Only `bootstrap_before` has
  no stable source, and it is therefore the one value a redeploy really has to
  carry back — which is worth knowing when reading the failure message, because
  it is the only one of the three whose loss is unrecoverable.
- **"Separate availability zones" is not always available.** Measured
  2026-12-05: `eastus` offers `Standard_DC*as_v5` in zones 1 and 2 and no
  `Standard_DC*es_v6` at all; `westus3` offers `Standard_DC*es_v6` in zone 3
  only and no `Standard_DC*as_v5`. The template's default — `eastus`,
  `Standard_DC8as_v5`, zones `1,2` — spreads three nodes as 1, 2, 1, which is
  as separate as Azure currently allows there. TDX in `westus3` runs in a
  single zone, and the template documents that this means a zone outage takes
  the cluster. The zone list is a parameter, so a region with three zones for
  the chosen size needs no template change.

---

## D4. Private credentials in `provider_config`

### What is actually in there

SUP-979 lists three credentials. There are four classes, and the inventory
below is the one SUP-983 should work from.

| Credential | Needed for | Lines |
|---|---|---|
| `github.token` | GitHub API release downloads and `podman login ghcr.io` | `usr/local/bin/swarm-init.sh:21`, `:36-72`, `:222-229` |
| `powerdns_api_url` / `powerdns_api_key` | writing the delegation into the parent DNS zone | `src/swarm-scripts/00-initialize-secrets.sh:27-28`, `:199-200` |
| `openresty.yaml` `EAB_KID` / `EAB_HMAC_KEY` | the ZeroSSL ACME account | `scripts/azure/CLUSTER_EN.md:172-179` |
| `auth-service-oidc.yaml`, `api-introspection-client-id` / `-secret` | Marketplace OAuth | `00-initialize-secrets.sh:36-50`, `:206-209`; written by `swarm-cloud/tools/spvm/spvm_cloud.py:196-213` |

### Correction: there is no airgap bundle to build on

SUP-979 says "hauler airgap already exists:
`src/hauler/files/configs/rke2-airgap.yaml`". It does not.
`src/hauler/files/configs/rke2-airgap.yaml` is the **only** file under
`src/hauler/`, nothing in `src/Dockerfile`, `src/Dockerfile.low-level`,
`src/Dockerfile.rootfs-verity` or any workflow references it, and the only
other mentions of hauler in the tree are commented-out lines in
`src/rootfs/files/configs/etc/super/var/lib/rancher/rke2/server/manifests/k8s.yaml:97`
and `:103`. It is also a list of upstream **Rancher/RKE2** images, not of
Super Protocol components, so even if it were wired up it would not carry any
of the six artifacts below. SUP-983 must treat "bake the components into the
image" as new work.

### What the guest actually downloads at start

| Artifact | Source | Public? | Baked? |
|---|---|---|---|
| `swarm-db` binary | release asset of `Super-Protocol/swarm-db` | no (`internal`) | **no** — `swarm-db.service:7` is `ConditionPathExists` on the binary and silently skips the unit when it is missing; the "built-in swarm-db binary" in `swarm-init.sh:89` and `sp/swarm/config.yaml:5` does not exist in the image |
| `swarm-host-agent` binary + `host-agent.yaml` | release asset of `Super-Protocol/swarm-cloud` | no (`internal`) | no — `src/Dockerfile:369-370` ships a placeholder unit only, and `swarm-init.sh:218-219` makes `tags.host_agent` a hard requirement |
| `provision-plugin-sdk` | release asset of `Super-Protocol/swarm-cloud` | no (`internal`) | **no** — nothing in the build installs it (not in `python/requirements.lock`, no `pip install` in any Dockerfile) and it is not on PyPI, so the "built-in provision-plugin-sdk" in `swarm-init.sh:104` does not exist either. **Mandatory**: every provision plugin imports it (`swarm-cloud/services/openresty/main.py:17`, `services/dns-manager/main.py:22`) |
| `swarm-node`, `swarm-gatekeeper`, `pki-authority` container images | `ghcr.io/super-protocol/swarm-cloud/*` | **no** — anonymous pull returns 403 | no |
| swarm-services bundles | `super-protocol.github.io/swarm-cloud-services` | **yes** (public repo, GitHub Pages) | no, and none needed |
| `pki-cert-generator`, `pki-sync-client`, `pki-vm-measurements` | public npm registry | **yes** | **yes** — `src/Dockerfile:444-449`, `npm/pki-components/package.json` |
| kernel, OVMF, swarm-db schema | public releases of `sp-vm` / `swarm-cloud` | yes | yes — `src/Dockerfile:46-102` |

So `github.token` is not merely convenient today; **no config can form a
cluster without it**. Six artifacts are private, and all six are mandatory:
the `swarm-db` and `swarm-host-agent` binaries, the `provision-plugin-sdk`, and
the `swarm-node`, `swarm-gatekeeper` and `pki-authority` container images. Two
of them — `swarm-db` and the SDK — advertise a built-in fallback in the config
comments and in `swarm-init.sh` that is not in the image.

### Decision

**Bake every private artifact into the one-click image, pinned to an exact
version by digest. Publish nothing.** Decided by the CTO on 2026-12-02; the
earlier draft of this section offered publishing as an alternative and is
superseded.

1. **No credential is needed because nothing is fetched.** The build pulls all
   six private artifacts at image-build time — the two binaries and the SDK
   from their GitHub release assets, the three container images via
   `podman save` — and installs them into the rootfs, each pinned by SHA-256
   digest in the same style as the existing low-level assets and swarm-db
   schema (`src/Dockerfile:46-102`). The build has the credential; the running
   node never does.

   **No repository and no container package changes visibility.** `swarm-cloud`
   and `swarm-db` stay `internal`, the three `ghcr.io/super-protocol/swarm-cloud`
   packages stay private, and nothing becomes irreversibly public.

   **`tags.*` and `github.token` stay exactly as they are** — optional
   overrides for operator configs. An operator who sets `tags.swarm_db` still
   gets a runtime download and still needs a token for it; the one-click
   customer sets neither and gets the baked, pinned versions. This is also what
   keeps D6 true for `cluster.sh`, OpenStack, GCP and bare metal, whose configs
   all set `tags.*` today.

   Two consequences to write into SUP-983 rather than discover during it. The
   image grows by the size of three container images plus two binaries and the
   SDK, so the measurement changes and a new signature is needed — routine, but it makes
   every component bump an image rebuild and a re-signing. And the two
   "built-in" fallbacks that the config comments and `swarm-init.sh:89`,
   `:104` already promise finally become true, so those comments stop being
   wrong.

2. **PowerDNS credentials become absent.** `dns-manager` already completes
   cleanly without them — `apply` logs "nothing to sync" and returns
   `completed` (`swarm-cloud/services/dns-manager/main.py:511-513`). The
   customer publishes the delegation themselves (D5).

3. **The ACME EAB becomes absent.** `openresty` only requires `EAB_KID` and
   `EAB_HMAC_KEY` when `/sp/swarm/openresty.yaml` *exists*, and the file's
   absence means the default provider, Let's Encrypt, with no EAB at all
   (`swarm-cloud/services/openresty/main.py:32`, `:306-310`, `:337-338`). The
   one-click template ships no `openresty.yaml`. Nothing to build.

4. **The Marketplace OAuth fragment becomes absent.** Already optional —
   `00-initialize-secrets.sh:37` and `:41-50` read the files only if they
   exist. A customer cluster is simply not Marketplace-connectable out of the
   box. Document that; do not ship our OAuth client secret to customers under
   any circumstances.

The customer's `swarm/config.yaml` then reduces to: `tags.services`,
`pki_authority.networkID` + `caDiscovery`, `swarm_db.{node_name,peers,seed,
bootstrap_before}`, `base_domain`, `swarm_domain`, `pki_domain`. Not one Super
Protocol secret, and nothing the customer has to obtain from us. (`tags.*` was
written here as if the whole block stayed required; only `tags.services` is,
and it names a public GitHub Pages path, not a credentialled download.)

### Correction, from building it (SUP-983): the inventory above is wrong twice

Implementing the decision turned up two errors in the table of what is
private. The list is **eight** artifacts, not six, and `pki-authority` is not
one of them.

**`pki-authority` is public, and the package named above does not exist.** The
plugin pulls `ghcr.io/super-protocol/tee-pki-authority-service`
(`swarm-cloud/services/pki-authority/helpers.py:57-58`), whose anonymous
manifest read answers `200`. `ghcr.io/super-protocol/swarm-cloud/pki-authority`
answers `404` — there is no such package. So nothing needs baking for the PKI
authority; what it needed was the *built-in default version* that
`tags.pki_authority` has always advertised and never had
(`get_image_tag_from_env` raises when `PKI_AUTHORITY_TAG` is empty,
`helpers.py:347-352`).

**Three more private images are mandatory and were missed.** Every node runs
every script in `/etc/swarm-service-launchers` on every boot
(`swarm-services.sh:37-45`), and three of those scripts provision components
whose images are in private `ghcr.io/super-protocol/swarm-cloud` packages
(anonymous read `403` for all three):

| Image | Set up by | Pull failure | Compressed amd64 |
|---|---|---|---|
| `swarm-cloud-backend` | `64.setup-swarm-cloud-api.sh` | fatal (`swarm-cloud-api/main.py:227-228`) | 830.2 MiB |
| `swarm-cloud-ui` | `66.setup-swarm-cloud-ui.sh` | fatal (`swarm-cloud-ui/main.py:139-141`) | 116.1 MiB |
| `auth-service` | `71.setup-auth-service.sh` | fatal (`auth-service/main.py:120`) | 827.8 MiB |

Without them a credential-free cluster forms and then has no API, no UI and no
login — which is not the product the one-click template sells. They are baked.

**So the baked set is five images plus two binaries plus the SDK**, all of one
swarm-cloud revision (`077ba74c`):

| Artifact | Pin | Own compressed size |
|---|---|---|
| `swarm-db` binary | release `v1.1.4` | 63.0 MiB |
| `swarm-host-agent` + `host-agent.yaml` | release `release-pin-7bb0838c` | 8.5 MiB |
| `provision-plugin-sdk` | release `sdk-pin-7bb0838c`, installed into the rootfs at build | 0.1 MiB |
| `swarm-node` image | amd64 manifest digest | 830.5 MiB |
| `swarm-cloud-backend` image | **the same digest as `swarm-node`** | — (one image, two package names) |
| `auth-service` image | amd64 manifest digest | 830.5 MiB |
| `swarm-cloud-ui` image | amd64 manifest digest | 116.3 MiB |
| `swarm-gatekeeper` image | amd64 manifest digest | 11.5 MiB |

The right-hand column is each image's own weight and does **not** add up to
what the rootfs pays. SUP-987 rebuilt the three backend images from one layer
set, so they are 17 identical layers behind three manifests and two of them are
the same manifest; the five images go into **one shared `oci:` layout**, whose
blob store is content-addressed, so a layer two images share is stored once.
The five weigh 2619.5 MiB separately and **958.4 MiB as one layout (38 unique
blobs)**, measured from the registry manifests of `077ba74c`.

**Confirmed on a real build.** sp-vm run `47363090240` copied all five into the
layout and re-verified every pin offline, then reported
`shared layout verified: 959M for 5 image(s)` — the registry-manifest
arithmetic above and the bytes on disk agree. The copy timings show the sharing
too: `swarm-node` took 10.6s, and `swarm-cloud-backend`, which resolves to the
same manifest digest, took 0.6s.

A repeated digest in the pin table is therefore expected rather than a mistake:
the record is per *package name*, because the name is what a node composes its
image reference from, and the second ref costs one index entry. `podman` reads
a layout ref directly — verified on podman 4.9.3, the version this image ships
— and both refs resolve to one image id, so the alias is free at runtime too.

### The one version the config still has to carry: `tags.services`

The provision plugins are the one artifact that is **not** built into the image
and does not need to be: the bundles come from
`super-protocol.github.io/swarm-cloud-services`, a public GitHub Pages site, so
fetching them needs egress but never a credential. Leave `tags.services` empty
and the node installs no plugins and provisions nothing, so the one-click
config must set it — and must pin it, for the same reason the images are pinned:
`develop` is republished in place, so a config that names it would make the
version a node runs depend on the day it booted.

**The pinned version is `v0.0.0-storage-tariffs-xn-r5`**. Always-on rook-ceph
requires a published services bundle whose `index.json` lists `rook-ceph`.
`v0.0.86` (`swarm-cloud` tag `services-v0.0.86`) was the first immutable
release whose plugins can run an image the node did not pull, but that bundle
has `rke2` and no `rook-ceph`, so a guest pinned to it fails
`51.setup-rook-ceph.sh` rather than continuing without Ceph. Do not substitute
`develop`: it is republished in place and currently has no `rook-ceph` either.

So the whole credential-free provider config is:

```yaml
# /sp/swarm/config.yaml on a one-click node. No github.token, no tags.* other
# than services, no powerdns_*, and no openresty.yaml beside it.
tags:
  services: "v0.0.0-storage-tariffs-xn-r5"

pki_authority:
  networkID: "<the cluster's network id>"
  caDiscovery: peers            # SUP-981

swarm_db:
  node_name: ""                 # defaults to the hostname
  peers: ["10.0.0.4", "10.0.0.5", "10.0.0.6"]
  seed: true                    # on exactly one node — SUP-982
  bootstrap_before: "<RFC3339>"

base_domain: "example.com"
swarm_domain: "swarm.example.com"
pki_domain: "ca.swarm.example.com"
```

Every other component version comes from `/usr/local/lib/swarm-baked/versions.env`
in the image, which the measurement covers. Bumping one is therefore an image
rebuild and a re-signing, not a config edit — that is the cost of the decision,
and it is the same cost the kernel and OVMF already carry.

### What the build needs

The node holds no credential; the build does. It needs **one** token, passed as
**two** BuildKit secrets so the halves can diverge later:

| Secret | Reaches | Needs |
|---|---|---|
| `github_token` | the three release assets | read on **both** `Super-Protocol/swarm-db` and `Super-Protocol/swarm-cloud` |
| `ghcr_token` | the five private `ghcr.io/super-protocol/swarm-cloud` packages | `read:packages` |

Both are filled from one service-account **classic** PAT in the
`SWARM_CLOUD_ARTIFACTS_RO` repository secret. Classic, because a fine-grained
PAT cannot read ghcr at all; a service account rather than a person, because a
personal token is revocable out from under the build and is far wider than
read-only.

The build's own `GITHUB_TOKEN` would be cheaper for the registry half — it is
short-lived, with nothing to mint or rotate — and that was the plan until it
turned out not to be available. A ghcr package can grant **Actions access** to
a repository, but only once it stops inheriting access from the repository that
pushed it; these five were pushed by `swarm-cloud`'s workflows, so GitHub shows
"Inherited access" and offers no per-repository grant, and turning inheritance
off *overwrites* the access `swarm-cloud`'s own builds and every user and team
get today. On live images that is not a trade worth making, so `ghcr_token`
takes the PAT and `SWARM_CLOUD_GHCR_RO` remains the seam for the day a package
does grant it (CTO, 2026-12-03).

Neither secret reaches a layer or a build arg: both files are written outside
the `src` build context and mounted with `--mount=type=secret`.

A credential that is scoped per repository and per permission fails one grant
at a time, so both fetch scripts attempt every record before giving up and name
the repository or package and the HTTP status for each failure. The first
release build of this branch spent two runs to say `exit code: 22` about one of
three assets; the third run reported the whole picture in 66 seconds. GitHub
answers a repository a token cannot see with **404**, not 403, so "no read
grant" and "wrong tag" are the same status and the message says to check both.

### Baking is necessary but not sufficient

Four of the plugins that consume these images call `podman pull` and treat its
failure as fatal (`pki-authority`, `swarm-cloud-api`, `swarm-cloud-ui`,
`auth-service`); only the two gatekeeper plugins already tolerate it
(`swarm-gatekeeper-s3/main.py:371-372`). On a node with no credential that
pull fails whether or not the image is already in the local store, so the
plugin errors with the image sitting right there. The fix is one `try` per
plugin in **swarm-cloud**, plus a services republish — it is not an sp-vm
change, and the one-click flow does not work without it.

### Three sizes worth knowing before this ships

- **The image grows by 1.18 GiB, measured.** `build-517-release` produced a raw
  `.img` of **5,683,281,920 bytes (5.29 GiB)** against the 4,414,504,960 bytes
  (4.11 GiB) it was before — recorded as `uncompressed_size` in that release's
  `vm.json`. The build reported `959M` for the shared layout and `72M` for the
  two binaries, so 1031 MiB is artifacts and the remaining **179 MiB** is ext4
  metadata, the larger dm-verity hash tree and MiB alignment.

  The earlier prediction here of "~0.94 GiB, raw `.img` ~5.1 GiB" was low: it
  counted the layout alone and forgot both the binaries and the filesystem
  overhead they sit in. The layout figure itself was right to the megabyte.
  Before SUP-987 the layout alone would have been ~2.42 GiB, and an archive per
  image would still be, because five archives cannot share a blob.
- **Runtime storage does not change.** The initramfs reformats the state disk
  with a fresh LUKS key on every boot (`src/initramfs/files/init.sh:245-258`),
  so `/var/lib/containers` starts empty and these images were being pulled from
  the registry on every boot anyway. The archives replace that download; they
  do not add to what the store holds.
- **Boot gains an import step** instead of a pull: `swarm-images-load.service`,
  one bounded attempt of up to 840s, which is why it is its own unit rather
  than more work inside `swarm-init`'s budget (SUP-375).

  **Measured by QA on `build-517-release`, on real Azure confidential VMs:**
  **149s** on TDX (`Standard_DC8es_v6`) and **184s** on SEV-SNP
  (`Standard_DC8as_v5`), both with a 300 GB Premium SSD state disk — 18% and
  22% of the cap. On an operator config it is **0s**, because `swarm-init`
  queues nothing when every `tags.*` is pinned.

  The caveat belongs to SUP-984, not here: those numbers are a **P20** disk,
  which is what `azure-test` and `azure-prod` run. A one-click template that
  provisions 100 GB gets **P10** — a quarter of the IOPS and two thirds of the
  throughput — so the import there will be materially slower than 149s. The
  state disk size is therefore a template parameter to pin deliberately, not
  one to let the 840s cap discover.

That saving is **not** automatic, and it was the point of SUP-987
(`swarm-cloud#322`, merged as `077ba74c`): three of the five images used to be
nearly identical in size while sharing almost no layers, which was a build-cache
artefact rather than a fact about the code. Sharing the base and dependency
layers took the union from 2478.9 MiB to 958.4 MiB. Two things had to change
here for it to reach the rootfs at all — one shared layout instead of an archive
per image, and a pin table that tolerates one digest under two names.

### What a one-click cluster cannot do

- **Connect to the Marketplace.** The OAuth fragment is ours and is never
  shipped, so `auth-service` comes up with no OIDC provider and the cluster is
  not Marketplace-connectable. This is a documented limitation of release one,
  not a bug.
- **Write its own DNS delegation.** The customer publishes the `NS` + glue
  records themselves (D5).
- **Run a version we did not build into its release**, unless the operator
  fills in `tags.*` and `github.token` — which is exactly the old behaviour,
  untouched.

---

## D5. Customer domain and TLS

### Decision for the first release: customer-supplied domain

The customer supplies `base_domain`, `swarm_domain` and `pki_domain` and
creates **two** record sets in their own DNS:

- `NS` + glue for `<global_id>.<base_domain>`, delegating to the cluster's own
  `knot` nodes — which is exactly what the PowerDNS key is used for today
  (`swarm-cloud/services/dns-manager/main.py:294-404`);
- `A` records for `swarm_domain` and `pki_domain`, if they sit outside the
  delegated zone.

`global_id` is generated by the cluster itself — the leader writes a random
base36 id into `SwarmIdPointer` on first run
(`swarm-cloud/apps/swarm-node/src/app/workers/swarm-id/swarm-id-worker.service.ts:48-80`)
— so the template must surface it to the customer after deployment (an ARM
output read from a node, or the UI's first screen) rather than ask for it up
front. SUP-984 must design where the customer reads the values from.

TLS: Let's Encrypt, no EAB (D4.3), `http-01` against the records above.

### Correction (SUP-984): the template generates `global_id`, and there is only one record set

This section said that waiting for the cluster to generate `global_id` was "the
one manual step the one-click flow cannot remove". That was wrong twice.

**The cluster does not have to generate it.** `global_id` set in the provider
config is honoured all the way through — `00-initialize-secrets.sh:110-123`
writes it into `SwarmIdPointer` before the leader's worker would, and the
worker then finds the row already there and leaves it alone
(`swarm-id-worker.service.ts:56-64`). QA on the SUP-983 build confirmed it end
to end: the `knot` zone, `gw.dyn.<global_id>` and the gatekeeper URLs in
`/api/config` all follow the configured value (CTO, 2026-12-05). So the
template generates it, writes it into every node's config and returns it as a
deployment output, together with the exact records to publish. Because the
template generates it from its own resource group's id, two clusters can never
share one — which the cluster-side random id could not promise.

**And there is one record set, not two.** `swarm_domain` and `pki_domain`
default to `app.<global_id>.<base_domain>` and `ca.<global_id>.<base_domain>`,
which is what `dns-manager` computes when they are unset
(`services/dns-manager/main.py:489-497`). Both are *inside* the delegated zone,
so they need no record of their own: the `NS` + glue set is the whole manual
step. The second record set is only needed by a customer who overrides either
name with something outside the zone.

The delegation the template outputs names the zone's name servers `ns1..nsN`
rather than the cluster's own, which are MD5-derived labels of node ids that do
not exist until the Swarm forms (`services/knot/main.py:235-269`). The names
are in-bailiwick, so a resolver can only reach them through the glue the parent
zone hands out with the referral and never asks the child to confirm them;
`knot` also serves its own `NS` set for the same zone, which resolvers prefer
once they have it. Both sets point at the same addresses. The cost of the
template's names is that the glue is static: a node replaced with a new public
address needs the customer's `A` record updated by hand, which the template
documents. `knot`'s own set follows the cluster on its own.

Only one delegation is needed, not two. `dns-manager` delegates
`dyn.<global_id>.<base_domain>` separately from the parent PowerDNS zone, but
`knot`'s own zone file cuts `dyn` out with an in-zone `NS` + glue pair
(`services/knot/main.py:400-414`), so a resolver that has followed the parent's
single delegation finds the `dyn` child from the cluster itself.

### Rejected for the first release: a Super Protocol registration service

The alternative — the cluster calls a Super Protocol endpoint, proves itself
with its attested certificate, and receives `<id>.swarm.superprotocol.dev` with
the delegation written into our PowerDNS — is a better customer experience and
removes the manual step. It is rejected for release one because it is a new
public, authenticated, abuse-exposed production service that must be available
for every customer deployment forever, it puts Super Protocol in the critical
path of a customer's cluster coming up (contradicting the "no Super Protocol
dependency" goal of this whole stage), and it is a name we then operate on the
customer's behalf. Build it when there is demand, as an *option* beside the
customer domain, never as the only path.

Also rejected: **shipping our PowerDNS key to the customer** (it writes to a
zone shared with every other stand — a customer typo reaches production DNS),
and **no DNS at all / IP-only access** (ACME cannot issue for an IP, so the UI
would have no trusted TLS, which is not a shippable product).

---

## D6. Compatibility matrix

The compatibility claim rests on one structural fact: **self-assembly is
reachable only through `pki_authority.caDiscovery`, a key that does not exist
in any config in use.** `detect_swarm_pki_state` returns from the new branch
before it reads a single legacy field (D1), and the legacy body is not edited.

| Consumer | Config shape | Behaviour | Why unchanged |
|---|---|---|---|
| `cluster.sh up` / `add` / `refresh-configs` | bootstrap: all three fields empty + `bootstrap: true`; join: all three set + `bootstrap: false` (`cluster_config.py:190-205`) | byte-for-byte as today | no `caDiscovery` key; `cluster_config.py` is not touched, so the rendered config is byte-identical, and `promote_bootstrap_config` keeps running |
| OpenStack / `magnum_spvm` | rendered by `spvm_cloud.py:216-241`, same two shapes | byte-for-byte as today | same; the host-side boot guard (`spvm_cloud.py:482-510`) keeps its meaning because the role it reads is still derived from `caBundle`/`join_addresses` |
| GCP | `scripts/gcp/run_custom_conf_vm.sh`, operator-written config in the same two shapes | byte-for-byte as today | same |
| Bare metal / on-premise | `provider_config` disk mounted by the initramfs (`provider-config.sh:6-8`) | byte-for-byte as today | same; the delivery path is not touched |
| Azure one-click (new) | `caDiscovery: peers` + `peers` + `seed` + `bootstrap_before` | new branch | — |

### What makes a `-release` build testable from outside

Worth writing down because the first SUP-983 QA brief got it wrong: a
`-release` guest has **no ssh and no readable journal**
(`usr/local/bin/sp-boot-attempt.sh` says so in its own header), so any brief
that asks for `/var/log/...` or `/etc/swarm/...` from outside the guest is
asking for something unobtainable without falling back to a debug build — and a
debug build has a different launch measurement, so it cannot stand in.

What makes it testable is SUP-376: `sp-boot-attempt.sh` publishes each unit's
verdict *and its elapsed seconds* into a health record that
`:9180/api/v1/nodeHealth` serves on any build. Every duration quoted above came
from there rather than from a log file. One residual limit to be honest about:
that surface proves the *behaviour* — that the import ran and how long it took —
not the contents of a log line, so "the tag resolved to `pin-077ba74c`" is
established by `baked_artifacts.sh` and by the import happening at all, not by
reading `swarm-init.log`.

### Regression tests that prove it

Existing, must stay green unchanged:

- `src/rootfs/tests/test_pki_configure_helper.py:36-116` — the full
  `detect_swarm_pki_state` table (`init` / `normal` / both error branches /
  non-boolean `bootstrap` / missing sections). This is the primary evidence;
  not one assertion in it may be edited.
- `src/rootfs/tests/test_cluster_config_render.py` — what `cluster_config.py`
  renders for the bootstrap and join roles.
- `src/rootfs/tests/test_pki_authority_sync.sh` — the health-record contract of
  the unit that gains the discovery step.
- `src/rootfs/tests/test_boot_gate_units.sh` — the cross-unit `Requires=`
  graph, run against the built rootfs (`src/Dockerfile:473-477`).
- `src/swarm-scripts/test/test_initialize_secrets_rke2_token.sh` — the
  `vm_mode`-gated secret initialisation.

All of the above run on every PR via `.github/workflows/rootfs-tests.yml`,
which discovers suites by glob.

New, to be added by the stage-2 sub-issues:

1. **Gate-absence table test** (SUP-981): every row of the existing table, each
   re-run with the new fields present-but-gate-absent, asserting the same
   result — i.e. that a stray `swarm_db.peers` in a legacy config cannot divert
   the decision.
2. **Mixed-surface rejection** (SUP-981): `caDiscovery` together with any of
   `caBundle` / `servers` / `join_addresses` / `bootstrap` → error.
3. **Discovery outcomes** (SUP-981): no peer answers; one peer, root accepted;
   one peer, root rejected at each of the five checks; two peers with different
   roots → `ca-discovery-root-conflict`; self-address skipped.
4. **`networkID` in the root** (SUP-980): root with matching / mismatching /
   absent extension, for both a pinned and a discovered bundle; an
   extension-less root must still be accepted when the bundle is pinned.
5. **Seed rule** (SUP-982): each row of the D3 failure-mode table as a pure
   unit test over (`seed`, now vs. `bootstrap_before`, peer probe results).
   Keeping the rule a pure function of those three inputs is what makes it
   testable without an Azure deployment, exactly as `boot_guard_verdict` is on
   the OpenStack side.
6. **End-to-end regression** (SUP-984 QA): a `cluster.sh up` of a 3-node
   cluster on the new release, plus `add`, `refresh-configs` and a reboot of
   the former bootstrap node — the one test that proves the orchestrator path
   is intact on the image that also carries self-assembly.

---

## D7. Addendum — `provider_config` delivery on Azure

Not one of the six questions, but it falls out of D4 and SUP-984 has to decide
it, so it is recorded here.

Today an Azure node's `provider_config` is a `tar.gz` in a per-VM storage
account, reached through a read-only SAS URL carried in `userData` together
with its SHA-256 (`scripts/azure/run_custom_conf_vm.sh:415-436`,
`provider-config.sh:75-125`). The guest re-downloads it on **every** boot
(§0.2), so the blob's lifetime is a deadline on the VM's ability to reboot at
all — which is why the lifecycle rule defaults to off
(`run_custom_conf_vm.sh:102`, `:363-375`) and the SAS to 365 days (`:103`) and
why `refresh-configs` exists (`cluster.sh:37-43`, SUP-343).

Once the config holds no secret, it can go **inline in `userData`**: Azure caps
`userData` at 64 KB and the config is ~1 KB. That removes the storage account,
the SAS, the expiry, `--refresh-provider-config` and the entire SUP-343 failure
class from the one-click path, and it makes the config as durable as the VM.
`provider-config.sh` grows one descriptor shape beside
`{"provider_config":{"url","sha256"}}`; the existing shape is untouched.

`userData` is control-plane data, readable by anyone with `Reader` on the VM in
the customer's own subscription. That is acceptable for a config with no
secret in it, and is a further reason D4 must land before the template does.

### As implemented (SUP-984)

The new shape is `{"provider_config":{"inline":{"<path>":"<base64>"}}}` — a map
of path relative to `/sp` to the file's contents, base64 so that a YAML
document survives the trip through JSON unchanged. There is no digest, because
there is nothing to fetch: the bytes travel inside the descriptor. Both shapes
stage into the same directory and are installed by the same code, so neither
can populate `/sp` in a way the other does not, and a path that would escape
`/sp` is refused rather than sanitised — whoever can write `userData` must not
be able to write the rootfs. The one-click template sends exactly one file,
`swarm/config.yaml`, about 1 KB against Azure's 64 KB cap.

**The descriptor shape is an image property, not a template property.** This is
the one consequence of D7 that the record did not state, and SUP-984's first
paid QA run paid for it. `provider-config.sh` ships inside the image, so a
template that renders the inline shape is only correct against an image built
from a commit that already contains it — `517.0.0` was built three hours before
that commit, and all three guests left `/sp` empty while the ARM deployment
reported success. Two things follow, both now in place:

- the template's `imageId` is pinned to `build-523-release`, whose guest half
  can both read the descriptor and form a cluster (`build-518-release` did the
  first and not the second — see D1's seed exception; `build-519-release` was
  the same tree but its release tag pointed at `main`, so it was superseded and
  deleted rather than shipped with a permanent provenance footnote;
  `build-520-release` held this pin until SUP-1056 cut `build-523-release` from
  `main`, the first release to carry both this guest half and SUP-1054's PMTU
  fix), and
  `scripts/azure/template/README.md` states the ordering rule for every future
  change under `src/rootfs/` the template depends on, including that a rebuild
  always changes the measurements because the build tag is stamped into the
  measured rootfs;
- **the failure is no longer silent.** `provider-config.sh` publishes to
  `/run/sp-health/` through `sp-health-publish`, so every way `/sp` can fail to
  be populated now reaches `:9180/api/v1/nodeHealth`: a descriptor shape the
  image cannot read, an absent descriptor, a vanished or corrupt archive, an
  undecodable inline file and a rejected path are `terminal` gate failures, so
  the node rolls up to `blocked` and `cluster.sh` stops waiting on it (SUP-376)
  instead of spending its whole budget; a failed download is non-terminal, so
  it reads as `degraded` and the retry is allowed to win. This mattered because
  a `-release` guest has no SSH and, on an Azure confidential VM, an empty
  serial console — boot diagnostics returns only the UEFI screen clear — so the
  console that the rest of the boot path treats as its last diagnostic channel
  does not exist on this one.

---

## Breakdown into stage-2 sub-issues

No sub-issue needs re-scoping. Three need a comment recording what this record
decided or corrected:

- **SUP-980** (tee-pki `networkID` in the root) — scope confirmed. Add: the
  proposed OID is `1.3.6.1.3.8888.5`; the client-side check fires in discovery
  mode only, so an extension-less root keeps validating behind a pinned
  bundle; `docs/06-pki.md:42-58` gains the row.
- **SUP-981** (sp-vm CA discovery) — scope confirmed, with one placement
  decision: the fetch *and* all verification live in `pki-sync-client`, not in
  sp-vm shell, and `caBundle` becomes optional in `SwarmEnvSchema`. sp-vm's
  share is the config surface (D1), the rendered sync-client config and the
  health reasons. The issue's `ca-discovery-*` `reason_class` list gains
  `ca-discovery-root-conflict`.
- **SUP-982** (seed rule) — needs the D3 mechanism written in: the rule is
  three conditions, and the deadline (`swarm_db.bootstrap_before`) is the
  non-obvious one, because it is the only thing that keeps a full-cluster
  restart from silently rebuilding an empty cluster.
- **SUP-983** (no private credentials) — **correct the premise**: there is no
  hauler airgap bundle to build on (D4), the inventory is four credential
  classes and not three, and three of them need no engineering at all — they
  just stop being supplied. The real work is one thing: **bake all six private
  artifacts into the image, pinned by digest, publishing nothing** — the
  `swarm-db`, `swarm-host-agent` and `provision-plugin-sdk` release assets and
  the `swarm-node`, `swarm-gatekeeper` and `pki-authority` container images
  (CTO decision, 2026-12-02). No repository or package visibility changes, and
  `tags.*` / `github.token` stay as optional operator overrides. Note that the
  image measurement changes, so the release needs a new signature.
- **SUP-984** (Bicep template, shipped) — gained four requirements from this
  record:
  generate `networkID` with `newGuid()` per deployment (D2), set
  `bootstrap_before` to deployment time + 2 h and `seed: true` on index 0 only
  (D3), **make a redeploy idempotent** — generate `networkID` and
  `bootstrap_before` only when they are not supplied, expose both as outputs,
  and require them as explicit parameters on any later deployment of the same
  cluster (D3, "Known limits"; a redeploy that re-mints either value strands
  rebooting nodes or re-opens the creation window on a live cluster) — and
  surface `global_id` to the customer after deployment so they can create the
  delegation (D5). Consider inline `userData` (D7) and default the nodes to
  separate availability zones (D3).
- **SUP-985** (Marketplace) — unchanged. Note for the listing copy: a Super
  Swarm does not survive the simultaneous loss of all its nodes, and on Azure
  the image identity comes from the vTPM, so a quote-only third-party verifier
  refuses Azure nodes
  (`swarm-cloud/apps/swarm-cloud-docs/docs/verifying-evidence/coverage.md:26-28`).
