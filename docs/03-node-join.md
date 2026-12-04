# 3. Joining a Subsequent Virtual Machine

## Input

A joining VM must receive a consistent set of parameters:

```yaml
swarm_db:
  join_addresses:
    - "10.0.0.10:3306"

pki_authority:
  caBundle: |
    -----BEGIN CERTIFICATE-----
    ...
    -----END CERTIFICATE-----
  servers:
    - "10.0.0.10:9443"
```

The values illustrate the structure only. Actual addresses and certificates
are supplied by the environment operator. When all three field groups are
populated, the VM selects `normal` mode. SwarmDB addresses are also used as
additional PKI endpoints on port `9443` when their hosts are not already
listed in `pki_authority.servers`.

A node created by a template instead of an orchestrator cannot be given a
`caBundle` — nothing has created the root yet when its configuration is
written. Such a node declares [CA discovery](#ca-discovery) and receives a peer
list instead.

## Join Sequence

![Node join sequence](assets/node-join.svg)

## 1. Root CA Verification Before Enrollment

The self-signed root certificate is extracted from `caBundle`. Providing
multiple self-signed root certificates is an error. The certificate extensions
referenced in the checks are described in
[Certificate Extensions and OIDs](06-pki.md#certificate-extensions-and-oids).
The client then checks that:

1. the network-type extension equals `trusted`;
2. the root contains CPU TEE evidence of a supported hardware type: `tdx`,
   `tdx-google`, `tdx-azure`, `sev-snp`, or `sev-snp-azure`;
3. the quote/report signature and manufacturer verification data confirm
   platform authenticity and an acceptable security state;
4. a normalized `mrEnclave` can be calculated from the evidence;
5. the calculated `mrEnclave` is among the values allowed by the trusted
   registry.

A root certificate with `network type=untrusted` or with `untrusted` evidence
is rejected and cannot be used to join a trusted Swarm.

This confirms that the configured root CA was created inside an approved
confidential VM. Only then does the client contact the PKI Authority.

After receiving a response, the PKI client compares the cryptographic SHA-256
fingerprint of the returned root certificate with the root from the configured
`caBundle`. This prevents an unnoticed substitution of the trust root.

## CA Discovery

An alternative to the pinned `caBundle` above, for a deployment that has no
orchestrator to hand the CA around: N confidential VMs created in parallel from
one template, with one static peer list. The design record is
[Cluster Self-Assembly](09-self-assembly.md), D1 and D2.

The configuration carries a gate and a peer list instead of a CA:

```yaml
pki_authority:
  networkID: "9f1c0c5e-..."   # generated per deployment, never defaulted
  caDiscovery: peers          # the gate

swarm_db:
  peers:                      # every node of this deployment, including this one
    - "10.0.0.4:7946"
    - "10.0.0.5:7946"
    - "10.0.0.6:7946"
  seed: true                  # on exactly one node of the deployment
  bootstrap_before: "2026-12-02T18:35:00Z"
```

`swarm_db.seed` and `swarm_db.bootstrap_before` are the seed rule, which decides
which node of the deployment may *create* the Swarm nobody is going to hand
around: see [Self-assembly: the seed rule instead of a rewritten
configuration](02-first-vm-bootstrap.md#self-assembly-the-seed-rule-instead-of-a-rewritten-configuration).
A node without `seed: true` discovers and enrols, which is the rest of this
section.

`pki_authority.caDiscovery` is the only field that selects this path, and it
exists in no configuration an orchestrator writes, so every existing
deployment is unaffected by construction. A configuration that carries both
surfaces — `caDiscovery` together with any of `caBundle`,
`pki_authority.servers`, `swarm_db.join_addresses` or `swarm_db.bootstrap` — is
**rejected**, not reconciled. `pki_authority.networkID` becomes mandatory here,
because with no pinned bundle it is the only thing tying a discovered root to
this Swarm.

`swarm_db.peers` is rendered into `pki_authority.servers` of the sync-client
configuration on port `9443`, with this node's own address removed when
`swarm_db.advertise_addr` says what it is. That one list is both the peers
discovery asks for a root and the authorities enrollment is then tried against.

The fetch and every check live in `pki-sync-client`, not in guest shell:

1. `GET https://<peer>:9443/api/v1/pki/certs/ca` from every listed peer, with
   **TLS verification disabled for this one request**. The bundle being fetched
   *is* the trust anchor, so it is verified by content, not by transport. A
   peer that does not answer, or answers with anything other than exactly one
   self-signed root, counts as silence.
2. **If two peers serve roots with different SHA-256 fingerprints, the node
   refuses.** It does not pick one, prefer the first, or prefer the lowest
   address. Two roots in one deployment means the Swarm has already forked, and
   because the arms have different Swarm keys as well as different roots,
   nothing can ever merge them. A node that waits loudly is recoverable; a node
   that guesses is not.
3. The single remaining root goes through the same five checks as a pinned one
   ([Root CA Verification Before Enrollment](#1-root-ca-verification-before-enrollment)),
   **plus one**: the root must carry a `networkID` extension
   ([`1.3.6.1.3.8888.5`](06-pki.md#certificate-extensions-and-oids)) equal to
   this node's own `pki_authority.networkID`. A root without the extension is
   refused on this path and only on this path — a pinned root predating the
   extension keeps validating unchanged.
4. Enrollment then proceeds exactly as with a pinned bundle, including the
   fingerprint comparison of the Authority's response against the discovered
   anchor.

The five checks already prove, with no operator input, that the root was
created inside a genuine Super Protocol confidential VM whose measurement is
signed by Super Protocol's own key. The only property discovery loses is
*which* Swarm, and the `networkID` extension plus the peer list restore it. One
residual risk is worth stating plainly: `networkID` is not a secret, so an
attacker who both knows a victim's `networkID` and can occupy one of the
victim's listed peer addresses can serve a root that victim accepts. The second
half is already hard — those addresses are inside the customer's own
deployment — and the first half is why **a template must generate `networkID`
per deployment and never default it**.

A Swarm created on this path writes `networkID` into its own root at
`generate-chain` time, which is what makes it discoverable. The value is
rendered from `pki_authority.networkID` for every provider that declares one, so
an orchestrator-created Swarm gets the extension too; a pinned bundle is
verified without the extension ever being read, so it costs those Swarms
nothing.

## 2. Creating the Node Key

The key pair is generated locally. The private key is never sent to the PKI
Authority. The challenge includes the SHA-256 hash of the public key. The
Authority compares it with the first 32 bytes of `reportData` extracted from
the verified CPU quote/report.

This proves possession of the corresponding private key: evidence cannot be
reused to request a certificate for a different key.

## 3. Adding GPU Evidence

Without a GPU, the client creates a CPU-only challenge. When GPUs are detected:

- every display GPU passes the local confidential-memory check;
- an NVIDIA token is obtained with a fresh nonce;
- the token hash is placed in the second half of CPU `reportData`;
- the token itself is sent alongside CPU evidence.

The detailed algorithm is described in the
[NVIDIA GPU chapter](05-nvidia-gpu-attestation.md).

## 4. PKI Authority Checks

The Authority performs one ordered validation sequence:

1. the challenge type is allowed by the trusted-network configuration;
2. the CPU quote/report hardware signature is valid;
3. the TDX event log is consistent or the SEV-SNP launch digest is reproduced;
4. `mrEnclave` is extracted;
5. the public-key hash is verified;
6. `mrEnclave` is among the values allowed by the trusted registry;
7. when an NVIDIA token is present, its hash, mandatory NVIDIA verification
   results, and the absence of debug mode are checked;
8. `networkID` matches the value configured for the current Swarm.

If any mandatory check fails, a certificate carrying the
[successful-attestation marker](06-pki.md#certificate-extensions-and-oids) is
not issued, so the request cannot be used to obtain `swarmKey`. Normal
trusted-node enrollment requires the entire sequence to pass.

## 5. Certificate Issuance Result

After successful validation, the PKI Authority issues a VM certificate
containing:

- the challenge type;
- the challenge ID (`mrEnclave`);
- CPU TEE evidence;
- the server-added successful-attestation marker;
- NVIDIA GPU information when GPU evidence was supplied.

The corresponding extensions are listed in
[Certificate Extensions and OIDs](06-pki.md#certificate-extensions-and-oids).

The client stores:

```text
/etc/super/certs/vm/vm_key.pem
/etc/super/certs/vm/vm_cert.pem
/etc/super/certs/vm/vm_ca.pem
```

`vm_cert.pem` contains the VM certificate and intermediate certificates;
`vm_ca.pem` contains the root CA.

> Note: in the current implementation, this certificate material is used by
> the PKI sync client to obtain `swarmKey`. After synchronization completes,
> it is not used by other node components.

## 6. Obtaining the `swarm key`

The client calls the PKI Authority secrets API over HTTPS and presents the
issued certificate. Before releasing the secret, the Authority:

1. rejects requests not received over HTTPS;
2. extracts the client certificate chain from the TLS connection;
3. validates the chain signatures and integrity against the current network
   root CA;
4. identifies the VM certificate in the chain and requires its
   successful-attestation marker described in
   [Certificate Extensions and OIDs](06-pki.md#certificate-extensions-and-oids);
5. requires a non-empty list of requested secrets;
6. obtains `swarmKey` from configured storage and confirms that it exists.

A request without a client certificate, with an invalid chain, or without the
[successful-attestation marker](06-pki.md#certificate-extensions-and-oids) is
rejected. A TLS connection alone is therefore insufficient: the secret is
available only to a node holding a certificate issued after successful
challenge validation.

The client stores the received `swarmKey` in:

```text
/etc/swarm/swarm.key
```

The SwarmDB configuration is generated afterwards. A system dependency
prevents SwarmDB from starting before PKI synchronization succeeds. A node
without a certificate and `swarm key` therefore cannot join the SwarmDB
cluster through the normal flow.

## 7. When Synchronization Fails

`pki-authority-sync.service` makes **one bounded attempt per start**: the sync
call is cut off after 240 s and the unit's `TimeoutStartSec` is 300 s, so the
start job always finishes. The retry belongs to systemd
(`Restart=on-failure`, `RestartSec=60`, `StartLimitIntervalSec=0`), which keeps
it off the boot path — the node reaches `multi-user.target` and stays
diagnosable instead of waiting for an authority that may never sign it.

Every attempt publishes its verdict to `/run/sp-health/pki-authority-sync.json`,
in the `sp.unit-health/v1` record format (SUP-376):

```json
{
  "schema": "sp.unit-health/v1",
  "unit": "pki-authority-sync.service",
  "state": "failed",
  "terminal": true,
  "final": false,
  "gate": true,
  "ttl_sec": 480,
  "attempt": 412,
  "exit_code": 1,
  "reason_class": "http-403-unvalidated",
  "reason": "the authority issued a certificate it will not accept (secrets 403)",
  "authority_servers": ["10.0.0.10:9443", "10.0.0.11:9443"],
  "attempt_log": "/run/sp-health/pki-authority-sync.log",
  "updated_at": "2026-10-19T17:04:11Z"
}
```

`state` is `attempting`, `ok` or `failed`. `reason` carries the per-attempt
detail; `reason_class` is the stable grouping key for the same failure across
attempts (`timeout`, `exit-<code>`, `signal`, `missing-client`,
`http-403-unvalidated`, `http-<code>-refused`, and on the
[CA discovery](#ca-discovery) path `ca-discovery-no-peer`,
`ca-discovery-root-rejected`, `ca-discovery-root-mismatch`,
`ca-discovery-root-conflict`), which is what a health
aggregator should match on — `reason` embeds the elapsed seconds and moves every
attempt. `/run` is tmpfs, so a reboot cannot leave a node looking synced before
it has synced again. The units on the bootstrap path are bounded the same
way — see [When Bootstrap Fails](02-first-vm-bootstrap.md#when-bootstrap-fails).

The other four fields exist because a reader **outside** the guest has to act
on them:

- **`terminal`** — true iff no retry of this unit can succeed, which is the
  difference between *not yet* and *will not*. Only the publisher can tell a
  403 from an `ECONNREFUSED`, so the classification lives here and an
  aggregator cannot infer it. The terminal set is `http-403-unvalidated`,
  `http-400-refused` / `http-401-refused` / `http-422-refused`, and
  `missing-client`. Everything else stays non-terminal: `timeout`,
  `network-code:*`, `exit-<code>`, every 5xx, and — deliberately — **every
  other 4xx**.

  The set is an explicit list rather than a 4xx range because "every authority
  will refuse this node for the same reason" is only true of some of them. A
  malformed, unauthenticated or unvalidated client certificate is a property
  this node carries to every authority in the list. A `404` from an authority
  that predates the route is a property of the *cluster*, and version skew is
  routine — publishing `terminal: true` for it would tell an operator to
  replace a healthy node. The asymmetry sets the default: a wrong
  `terminal: true` ends a wait that should have continued, while a wrong
  `terminal: false` costs retries that are already bounded and already read as
  `degraded`. SUP-370 was 25 hours of waiting on a condition that would never
  clear, and `terminal` is the fact that would have ended it — which is exactly
  why it must never be wrong in the other direction;
- **`ttl_sec`** — twice the script's own bounded attempt (480 s at the default
  240 s attempt). A publisher killed by `TimeoutStartSec` leaves
  `state: attempting` on disk forever, and a reader that trusted it would
  report "still booting" indefinitely — SUP-370 reproduced at the reporting
  layer. Past `updated_at + ttl_sec` the record is **stale**, and stale is a
  verdict, not silence. A `failed` + `terminal` record never goes stale: `/run`
  is tmpfs, so it cannot outlive its boot;
- **`final`** — true iff this record is the publisher's **last word** for this
  boot. `ttl_sec` means two different things depending on the publisher: on a
  repeating one it bounds the gap between writes, on a one-shot it bounds the
  single attempt. Once a one-shot has *finished* there is neither an attempt to
  bound nor a next write to wait for, so its record must stop being judged on
  freshness. SUP-950 is what happens otherwise: this unit's `state: ok,
  exit_code: 0` record aged past 480 s and the rollup downgraded two fully
  serving join nodes to `degraded`, with a summary denying they served while
  the `node-serving` witness in the same payload said they did.

  `final` and `terminal` are different facts and neither implies the other:
  `terminal` is a property of the **cause** (no retry can succeed), `final` of
  the **record** (no further write will follow). A success here is `final: true`
  and not terminal — the unit is a one-shot that systemd does not restart on
  success. A terminal 403 is `terminal: true` and *not* final — `Restart=on-failure`
  starts the unit again and the next attempt publishes `attempting` over it.
  And an `attempting` record is never final: `sp-health-publish` refuses the
  combination, because a reader that believed it would stop applying `ttl_sec`
  to the one state `ttl_sec` exists for;
- **`gate`** — whether the node's ability to serve depends on this unit. Without
  certificates and without a swarm key, `swarm-db`, `swarm-node` and
  `swarm-services` all stay down, so this one is `true`.

### The secrets 403 is terminal, and only this layer can say so

An `idHex` mismatch does **not** refuse the certificate: the authority sets
`validated = false`, logs the mismatch at `warn`, and issues the certificate
anyway, just without the challenge-validated extension. The refusal lands at the
**second** hop — `POST /api/v1/secrets/get` returns
`403 Certificate is missing challenge validation extension`. 403 is not in
`pki-sync-client`'s retryable status set (`{429, 502}`), so the client itself
concludes that no retry can succeed, logs that verdict, and stops.

Until SUP-376 the wrapper published only `exit_code: 1, reason_class: exit-1`,
destroying a fact the guest already had. It now reads the client's own
non-retryable verdict out of the attempt log and publishes
`reason_class: http-403-unvalidated` with `terminal: true` — and the console
block says the failure is terminal instead of reassuring the operator that
systemd will retry. Only the three-digit status code crosses out of the log; the
line itself is third-party text and stays where it was.

### The four CA discovery reasons

On the [CA discovery](#ca-discovery) path a plain `exit-1` says nothing about
which of four different things went wrong, and each one asks a different thing
of an operator:

| `reason_class` | What happened | What to do |
|---|---|---|
| `ca-discovery-no-peer` | No listed peer served a root CA | Usually nothing: on a parallel deployment the peers have not opened `:9443` yet. Past the first few minutes, check that the peer addresses are right and reachable |
| `ca-discovery-root-rejected` | A root was served and refused by the root trust checks | The root was not created inside an approved confidential VM, or this node's network type does not match it |
| `ca-discovery-root-mismatch` | The root is genuine but carries another Swarm's `networkID`, or none at all | The peer list points at a different deployment, or this node's `networkID` differs from its peers' |
| `ca-discovery-root-conflict` | Two peers served roots with different fingerprints | The Swarm has forked and cannot be merged. Decide which arm to keep and redeploy the other nodes against it |

The record carries a `ca_discovery` object beside them with each distinct root
and the addresses that served it:

```json
"ca_discovery": {
  "class": "ca-discovery-root-conflict",
  "roots": [
    {"fingerprint": "1a2b3c4d5e6f7a8b", "servers": ["10.0.0.5:9443"]},
    {"fingerprint": "9f8e7d6c5b4a3210", "servers": ["10.0.0.6:9443"]}
  ]
}
```

It is `null` on every other outcome, including every pinned-bundle one.
`fingerprint` is the first 16 hex characters of the root's SHA-256 — short
because the redactor below suppresses a 40-character hex run and a 20-pair
colon-delimited one whole, and a fingerprint that was suppressed would be
useless in the one place an operator reads it.

**None of the four is terminal.** Each can clear without this node being
touched: a peer that had not opened `:9443` yet answers on the next attempt, a
redeployment onto the same addresses stops serving its old root, and a fork is
retried in case the disagreement was transient. The asymmetry above decides it
— a wrong `terminal: true` here would tell an operator to replace a node that
was about to join.

### `reason` is composed, never captured

Every `reason` and `reason_class` is built from a publisher-authored template
plus numbers. Captured client output reaches the console tail and
`attempt_log` and nothing else. This is a **rule of the format**, not an
accident of the current call sites: the `:9180` endpoint that serialises these
records to an unauthenticated port keeps a redaction tripwire, but that tripwire
is a backstop on an input that is already safe — the trust boundary is here, at
the writer. `src/rootfs/tests/test_pki_authority_sync.sh` enforces both halves:
no `write_state` call site may interpolate a command substitution, and every
record the suite produces must carry a `reason` matching one of the templates.

The CA discovery reasons keep the rule even though the client is the only layer
that knows which of the four happened. It names the class on one line of its
output, and the publisher *selects* from that line rather than copying it: the
class has to equal one of four literals written in the publisher, each
fingerprint has to match a 16-lower-case-hex shape, and each reported address
has to be a string the publisher already parsed out of the rendered
sync-client configuration. Every byte of the `ca_discovery` object is therefore
either a publisher literal, a validated shape, or an address this node
configured itself — and the peer and root counts in the `reason` are numbers the
publisher computed, not numbers the client reported.
`src/rootfs/tests/test_pki_authority_sync_ca_discovery.sh` asserts it against
forged classes, forged fingerprints and unconfigured addresses.

`authority_servers` and `attempt_log` stay in the file deliberately — the
private PKI topology and a runtime-local path, both useful on the console and
neither fit to leave the node. The endpoint drops them by **allowlist** rather
than by trusting this writer to omit them.

`:9180/v1/nodeHealth` serves this record off the node — the `tee-pki` half of
SUP-376, which ships — so a host orchestrator reads the verdict without
reaching into the guest. It enumerates `/run/sp-health` and serialises each
`*.json` by allowlist, which is why the two runtime-local fields above may stay
in the file; `attempt_log` itself is not served, and on a `-release` image it is
reachable only from inside the guest. [§8](#8-node-health-the-positive-witness-that-this-node-serves)
is the whole surface and the rules every publisher on it keeps.

On a `-release` image there is no SSH and no readable journal, so **the console
is the only channel**, and a failure is written there with the authority it
tried and the tail of the attempt's own output:

- the full block is printed for the first 3 attempts, again whenever the failure
  changes **kind** (`reason_class`, not the rendered `reason` — keying on the
  text makes every attempt look new, because the elapsed seconds move), and then
  once every 60 attempts (hourly at `RestartSec=60`); in between a single
  `still failing (attempt N)` line keeps the outage visible. The console is a
  bounded shared buffer — Azure boot diagnostics and nova `console-log` both keep
  only a tail — and an unthrottled block would push the original boot output out
  of the very logs collected as forensics: measured at 4.06 MB against 0.20 MB
  over a 25-hour outage. The journal keeps every block, and the health file is
  per-attempt regardless;
- key-shaped **tokens** are redacted out of a line rather than the line being
  dropped, so the message around them survives. A run of 40+ characters, **or
  20+ hex pairs separated by colons or spaces**, is treated by shape:
  - **hex** keeps a short head — `<329abfac... 64-char token redacted>` — which
    is what makes a CA fingerprint or an `mrEnclave` comparable against the
    authority's. A CA mismatch is the common root cause, so that token is the
    most useful thing on the console;
  - **base64** is suppressed with no head — `<64-char token redacted>`. The head
    of a secret was never diagnostic, and a PEM body line is nothing *but* a
    token: 8 characters from each of 25 body lines is 200 uniformly-sampled
    characters of a private key;
  - **delimited hex** — `17:F2:A7:7C:…` or `de ad be ef …` — is treated as hex
    and keeps a head. It needs its own rule because a separator every two
    characters means there is no 40-character run in the line at all: a
    32-pair SHA-256 fingerprint is 95 characters and was passing through
    whole. The floor of 20 pairs sits above a MAC address (6 pairs), a
    4-hex-group IPv6 address, a `host:port` and a UUID, all of which are
    diagnostic and must survive. Found by running the `tee-pki` half of the
    shared fixture through this redactor, which is what the shared fixture is
    for;
- a whole **PEM block** is suppressed, `-----BEGIN` through `-----END`, not just
  its header. The last body line of a key is short enough not to be a token at
  all, so no per-line rule can reach it. A block whose `-----BEGIN` has already
  scrolled out of the tail window is detected by its `-----END`, and a block
  with no `-----END` inside the window suppresses everything after it — losing
  the rest of the tail is the right trade against leaking a key. A line that
  merely quotes a marker inside a message is dropped on its own and does not
  open a block. Labels may contain `-`, as RFC 7468 allows: a label the matcher
  rejected would leave the block unopened and the short final body line would
  print in full;
- the 2000-character line cap is only a bound on how much one line may take from
  the console, **not** a security control — the shape rules above are. It matters
  that it stays well clear of the real lines: `pki-sync-client` logs one
  default-pino JSON object per line and its error lines run 230–245 characters,
  so a cap near that length drops precisely the lines that diagnose the node.

While synchronization keeps failing, `swarm-db`, `swarm-node` and
`swarm-services` stay down and `:9443` never opens, exactly as before. The
difference is that boot completes and the node says why. When a later attempt
succeeds, the unit starts those three services itself: their boot-time start
jobs died with the failed dependency, and `Restart=` cannot revive a unit whose
start job never ran.

## 8. Node Health: the Positive Witness that this Node Serves

Every bring-up unit publishes its own verdict to `/run/sp-health/<unit>.json` in
the `sp.unit-health/v1` format, and `:9180/v1/nodeHealth` aggregates the
directory. There is no central writer, so a unit that is dead cannot lie by
omission, and `/run` is tmpfs, so the whole surface is per-boot by construction.

**`/run/sp-health` holds records only — one `*.json` per unit.** The endpoint
enumerates this directory on an unauthenticated port, so every non-record file
in it is one filter bug away from being served, and a publisher's scratch state
is the worst possible neighbour: `pki-authority-sync.log` is raw, unredacted
client output — the same file that carried the leaked key in SUP-372. The
endpoint does filter to regular `*.json` files, but that should be a second line
of defence rather than the only one. Scratch state belongs in the publisher's
own `/run/<unit>/` directory, which is where `sp-node-serving-probe` keeps its
budget sentinel. Moving `pki-authority-sync`'s log and attempt counter out is
the follow-up that converges the three writers of this format.

`sp-health-publish` is the single writer of that format. It validates everything
it is given — the state must be `attempting`, `ok` or `failed`; `ttl_sec` must be
a positive number of seconds; `terminal` is only meaningful on a failure; `final`
is never accepted on an attempt in progress; a
record name is a file name and never a path — because a typo in a caller would
otherwise reach an unauthenticated port as an unparseable record. And `reason`
is **composed by the publisher, never captured** from a tool's output: that rule
is what lets the endpoint serialise these records with only a redaction tripwire
as a backstop rather than a second redactor with its own blind spots.

### `node-serving` is the only source of `serving`

Every other publisher reports a **gate** — something that must not have failed.
No gate, and no combination of gates, is evidence that the node serves:
`pki-authority-sync` can report `ok` while `swarm-node` is down, and a departed
node's gates all stay `ok` forever. So `sp-node-serving.timer` runs
`sp-node-serving-probe` every 30 s, probing from loopback exactly what the host
probes from outside:

1. `https://127.0.0.1:9443/api/v1/pki/certs/ca` returns a PEM — unauthenticated,
   the same call `cluster.sh`'s `fetch_ca` makes, so it answers only once
   `pki-cert-init`, `pki-authority-sync` and the PKI service have all finished;
2. `http://127.0.0.1:4001/nodes` is 2xx and lists this node — the same payload
   and the same match as `spvm_cloud.py`'s `parse_membership`, so it answers only
   once SwarmDB, the host agent and `swarm-node` are up and gossip has converged.

Both must pass. A CA with no membership entry is a node that is Ready but not
serving; a membership entry with no CA is a node that gossips but cannot serve a
request.

It publishes **two booleans and one status word from a closed set** —
`ca_ok`, `membership_ok`, and a `reason_class` of `serving`, `ca-unavailable`,
`membership-absent` or `no-local-evidence`. Never a name, an address, a port or
the member list: `:9180` is plain HTTP on a port opened with no source
restriction, and this record would otherwise be the only place on the surface
carrying a membership list.

Three numbers, all chosen here rather than in the contract:

| value | choice | why |
|---|---|---|
| timer interval | **30 s** | matches `pki-vm-measurements-healthcheck.timer`, the other thing on this node polling a local port, and is comfortably under any host-side poll period. Two bounded loopback calls every 30 s costs nothing. |
| `ttl_sec` | **60 s** | twice the **timer interval**. For a repeating publisher the ttl bounds the gap between writes, not the length of one attempt. `OnUnitActiveSec` measures from the previous activation, so a write lands every 30 s while the probe completes — and it is capped at 5 s per call with `TimeoutStartSec=20` as a backstop. The only way to reach 60 s between writes is a probe that gets killed by that backstop, and a record that then reads as stale is the correct verdict for a probe that is not completing. |
| bring-up budget | **1800 s** | how long the node may legitimately take to reach `serving` before `attempting` becomes `failed`. The slowest honest path is the 1200 s GPU readiness barrier *before* `pki-cert-init` even starts, plus PKI sync, SwarmDB, `swarm-node` and gossip convergence — call it 20 + 10 minutes. Shorter, and every GPU node reports a failure while it is simply booting. |


The budget is measured from a sentinel in `/run/sp-node-serving/first-run`,
written on the first run since boot. It is validated by **content**, not
existence, and rewritten whenever the content is unusable — empty, non-numeric,
or dated in the future. That matters more than it looks: testing existence
instead holds the start time at *now* on every run, so the elapsed time is
always 0, `failed` is unreachable, and the record stays `attempting` while being
rewritten every 30 s and therefore never going stale either. The endpoint cannot
catch that one; the rollup simply reads `booting` forever — SUP-370's
never-clearing condition, reproduced by the code meant to report it. A truncated
sentinel is not hypothetical, since the write truncates before it writes. And a
sentinel dated in the future is ordinary rather than corrupt — chrony steps the
clock during boot — so the budget restarts instead of freezing.
The verdict is never `terminal`, and never `final` either. This unit is a
witness, not an authority on impossibility: a node can start serving at any
later point, and the record flips straight back to `ok` when both probes pass.
It is also the one record whose staleness still has to demote the node — the
`serving` verdict rests on this record being fresh, so a probe that stops
writing must cost the node its verdict. The publishers that stop writing
*because they finished* say `final` instead; this one never does — and the
endpoint refuses a `final` claim on this stem whatever a future edit publishes,
because a dead probe's last `ok` must never become a permanent `serving`. The verdicts that end a wait come
from the gates that know they cannot be retried — `pki-authority-sync`'s
`http-403-unvalidated`, or the GPU barrier's `fabricmanager-timeout`.

The probe is ordered `After=swarm-node.service` but deliberately does **not**
require or want it. A dependency would silence the probe in exactly the state it
exists to describe. For the same reason `pki-vm-measurements`, which serves
`:9180`, no longer depends on the GPU readiness barrier — see
[the barrier's own section](05-nvidia-gpu-attestation.md#why-9180-is-not-behind-the-barrier).

### What a consumer may do with the rollup

The surface is asymmetric, and every reader keeps the same asymmetry:

| verdict | what a consumer does |
|---|---|
| `blocked` | **stop waiting now.** A gate has failed on a cause no retry can fix, and only the publisher that hit it can say so. Fix the cause it names, or replace the node |
| `degraded` | keep waiting inside your own timeout, and surface it |
| `booting` | keep waiting; this is the ordinary case |
| `serving` | nothing, by itself. It is positive evidence at *this node's* layer, not at yours |
| `unknown` | nothing. It is the absence of information, not a weaker `serving` — and no answer on `:9180` at all is also `unknown`, which is the expected state for up to ~20 min on a GPU node |

So the rollup can end a wait but never complete one: **a wait succeeds only on
positive evidence at the consumer's own layer, and node health is the common
veto and the diagnosis channel.** Reading `serving` as a substitute for the
probe a consumer actually makes, or `unknown` as a fallback when that probe
cannot be made, is the original defect moved one layer up.

`scripts/azure/cluster.sh` is the first reader and the one SUP-370 was filed
against: `wait_measure`, `wait_bootstrap_pki` and `wait_joined` each read the
rollup every poll, end the wait at once on `blocked` with the published
`reason_class`, `summary` and both measurements, and keep every probe they
already made. `status` shows the rollup in a `HEALTH` column.
`src/rootfs/tests/test_cluster_node_health.sh` pins both halves against a stub
endpoint — the abort, and that nothing else ends a wait.

The endpoint answers **200 on every verdict**, so `curl --fail` tells a consumer
that the endpoint is gone, not that the node is unhealthy. Those are different
facts and no reader may collapse them.
