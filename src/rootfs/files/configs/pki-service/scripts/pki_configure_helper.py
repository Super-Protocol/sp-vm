#!/usr/bin/env python3

import argparse
import concurrent.futures
import copy
import ipaddress
import json
import os
import re
import secrets
import statistics
import subprocess
import sys
import tempfile
from datetime import date, datetime, timezone
from pathlib import Path
from typing import NamedTuple

import yaml

SWARM_KEY_FILE = "/etc/swarm/swarm.key"
# The three values detect_swarm_pki_state() can return, and the file
# pki-vm-mode.service writes one of them to. Named rather than spelled twice:
# the renderer below now READS this word back, so the writer and the reader have
# to agree, and a typo in either is a node that gossips against the wrong set.
VM_MODE_INIT = "init"
VM_MODE_NORMAL = "normal"
# SUP-1186: the sealed-backup restore path. A third mode and not a flag on
# `init`, because the three differ in where the node certificate comes from - a
# freshly generated root, another node's PKI Authority, or a root that exists
# only in restored rows - and that is a three-way branch, not a boolean.
VM_MODE_RESTORE = "restore"
SWARM_VM_MODE_FILE = "/etc/swarm/swarm-vm-mode"

# Phase A (swarm-restore.service) writes here and phase C
# (swarm-restore-rows.service) consumes it. tmpfs: the decrypted rows that are
# not PKI material pass through this file and must not reach a disk (R8).
RESTORE_RUNTIME_DIR = "/run/swarm-restore"
# The fail-closed gate. pki-cert-init.sh generates nothing in `restore` mode
# while this file is absent, so a node that cannot reach its custodians stays
# visibly blocked instead of creating a second, unrelated chain.
RESTORE_OK_SENTINEL = f"{RESTORE_RUNTIME_DIR}/ok"
RESTORE_SECRETS_FILE = f"{RESTORE_RUNTIME_DIR}/secrets.json"
RESTORE_RESULT_FILE = f"{RESTORE_RUNTIME_DIR}/result.json"

SWARM_CPU_TYPE_FILE = "/etc/swarm/swarm-cpu-type"
SWARM_NETWORK_TYPE_FILE = "/etc/swarm/swarm-network-type"
SWARM_MAA_ENDPOINT_FILE = "/etc/swarm/swarm-maa-endpoint"
SERVICE_NAME = "pki-configure-helper"
SYNC_CLIENT_PORT = 9443

# The gossip port every node of a swarm listens on. Hard-coded in the swarm-db
# config generate-swarm-db-config.sh renders (memberlist.bind_port /
# advertise_port), and the port `swarm_db.peers` is written with. It lives here
# because the same list of peers is rendered for two ports now, and a node that
# bootstraps gossip against the PKI port joins nothing. The orchestrator side
# keeps its own copy (`scripts/azure/cluster_config.py` GOSSIP_PORT): it runs on
# an operator's machine, not in a guest, and cannot import this module.
MEMBERLIST_PORT = 7946

MAA_CONNECT_TIMEOUT_SECONDS = 2
MAA_TOTAL_TIMEOUT_SECONDS = 3
MAA_MAX_WORKERS = 16
MAA_FINALIST_COUNT = 5
MAA_PROBE_ROUNDS = 3

# Shared Microsoft Azure Attestation endpoints documented by Azure Samples.
# Source: Get-SharedMaaEndpoint in Azure-Samples/confidential-computing.
MAA_ENDPOINTS = (
    "https://sharedeus.eus.attest.azure.net",
    "https://sharedeus2.eus2.attest.azure.net",
    "https://sharedwus.wus.attest.azure.net",
    "https://sharedwus2.wus2.attest.azure.net",
    "https://sharedwus3.wus3.attest.azure.net",
    "https://sharedcus.cus.attest.azure.net",
    "https://sharedncus.ncus.attest.azure.net",
    "https://sharedscus.scus.attest.azure.net",
    "https://sharedwcus.wcus.attest.azure.net",
    "https://sharedcac.cac.attest.azure.net",
    "https://sharedcae.cae.attest.azure.net",
    "https://sharedneu.neu.attest.azure.net",
    "https://sharedweu.weu.attest.azure.net",
    "https://shareduks.uks.attest.azure.net",
    "https://sharedukw.ukw.attest.azure.net",
    "https://sharedfrc.frc.attest.azure.net",
    "https://sharedfrs.frs.attest.azure.net",
    "https://shareddewc.dewc.attest.azure.net",
    "https://sharedden.den.attest.azure.net",
    "https://sharedswn.swn.attest.azure.net",
    "https://sharedsww.sww.attest.azure.net",
    "https://sharedsec.sec.attest.azure.net",
    "https://sharedses.ses.attest.azure.net",
    "https://sharednoe.noe.attest.azure.net",
    "https://sharednow.now.attest.azure.net",
    "https://sharedplc.plc.attest.azure.net",
    "https://shareditn.itn.attest.azure.net",
    "https://sharedesc.esc.attest.azure.net",
    "https://sharedeasia.easia.attest.azure.net",
    "https://sharedsasia.sasia.attest.azure.net",
    "https://sharedjpe.jpe.attest.azure.net",
    "https://sharedjpw.jpw.attest.azure.net",
    "https://sharedkrc.krc.attest.azure.net",
    "https://sharedkrs.krs.attest.azure.net",
    "https://sharedeau.eau.attest.azure.net",
    "https://sharedsau.sau.attest.azure.net",
    "https://sharedcau.cau.attest.azure.net",
    "https://sharedcin.cin.attest.azure.net",
    "https://sharedsin.sin.attest.azure.net",
    "https://sharedwin.win.attest.azure.net",
    "https://shareduaen.uaen.attest.azure.net",
    "https://shareduaec.uaec.attest.azure.net",
    "https://sharedilc.ilc.attest.azure.net",
    "https://sharedsan.san.attest.azure.net",
    "https://sharedsaw.saw.attest.azure.net",
    "https://sharedsbr.sbr.attest.azure.net",
    "https://sharedsebr.sebr.attest.azure.net",
)


class LiteralBlockDumper(yaml.SafeDumper):
    """Render multi-line strings using YAML literal block style."""


def _represent_multiline_str(dumper: yaml.SafeDumper, data: str):
    style = "|" if "\n" in data else None
    return dumper.represent_scalar("tag:yaml.org,2002:str", data, style=style)


LiteralBlockDumper.add_representer(str, _represent_multiline_str)


def log(level: str, message: str):
    timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{timestamp}] [{SERVICE_NAME}] [{level}] {message}", file=sys.stderr)


def probe_maa_endpoint(endpoint: str) -> float | None:
    """Return HTTPS /certs response time in milliseconds, or None on failure."""
    result = subprocess.run(
        [
            "/usr/bin/curl",
            "--silent",
            "--show-error",
            "--output", "/dev/null",
            "--connect-timeout", str(MAA_CONNECT_TIMEOUT_SECONDS),
            "--max-time", str(MAA_TOTAL_TIMEOUT_SECONDS),
            "--write-out", "%{http_code} %{time_total}",
            f"{endpoint}/certs",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or f"curl exit code {result.returncode}"
        log("WARN", f"MAA probe failed for {endpoint}: {detail}")
        return None

    try:
        status_text, elapsed_text = result.stdout.strip().split()
        status = int(status_text)
        elapsed_ms = float(elapsed_text) * 1000
    except (TypeError, ValueError):
        log("WARN", f"MAA probe returned invalid metrics for {endpoint}: {result.stdout!r}")
        return None

    if status != 200:
        log("WARN", f"MAA probe returned HTTP {status} for {endpoint}")
        return None

    log("INFO", f"MAA probe {endpoint}: {elapsed_ms:.1f} ms")
    return elapsed_ms


def probe_maa_endpoints(endpoints: list[str] | tuple[str, ...]) -> dict[str, float]:
    """Probe endpoints concurrently, with a bounded number of workers."""
    if not endpoints:
        return {}

    results: dict[str, float] = {}
    worker_count = min(MAA_MAX_WORKERS, len(endpoints))
    with concurrent.futures.ThreadPoolExecutor(max_workers=worker_count) as executor:
        futures = {
            executor.submit(probe_maa_endpoint, endpoint): endpoint
            for endpoint in endpoints
        }
        for future in concurrent.futures.as_completed(futures):
            endpoint = futures[future]
            try:
                latency = future.result()
            except Exception as error:
                log("WARN", f"MAA probe raised for {endpoint}: {error}")
                continue
            if latency is not None:
                results[endpoint] = latency
    return results


def select_nearest_maa_endpoint(
    endpoints: tuple[str, ...] = MAA_ENDPOINTS,
) -> str | None:
    """Select the endpoint with the lowest median latency across probe rounds."""
    first_round = probe_maa_endpoints(endpoints)
    if not first_round:
        return None

    finalists = [
        endpoint
        for endpoint, _ in sorted(first_round.items(), key=lambda item: item[1])[:MAA_FINALIST_COUNT]
    ]
    samples = {endpoint: [first_round[endpoint]] for endpoint in finalists}

    for _ in range(MAA_PROBE_ROUNDS - 1):
        for endpoint, latency in probe_maa_endpoints(finalists).items():
            samples[endpoint].append(latency)

    eligible = {
        endpoint: statistics.median(latencies)
        for endpoint, latencies in samples.items()
        if len(latencies) >= 2
    }
    if not eligible:
        log("WARN", "No MAA endpoint completed at least two probe rounds")
        return None

    selected, median_ms = min(eligible.items(), key=lambda item: item[1])
    log("INFO", f"Selected MAA endpoint {selected} with median latency {median_ms:.1f} ms")
    return selected


def write_maa_endpoint(endpoint: str, output_path: Path) -> None:
    """Atomically write the selected endpoint."""
    output_path.parent.mkdir(parents=True, exist_ok=True)
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=output_path.parent,
            prefix=f".{output_path.name}.",
            delete=False,
        ) as temporary_file:
            temporary_file.write(f"{endpoint}\n")
            temporary_file.flush()
            os.fsync(temporary_file.fileno())
            temporary_path = Path(temporary_file.name)

        temporary_path.chmod(0o644)
        os.replace(temporary_path, output_path)
        temporary_path = None
        log("INFO", f"Saved MAA endpoint to {output_path}")
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


def refresh_maa_endpoint(
    output_path: Path = Path(SWARM_MAA_ENDPOINT_FILE),
) -> str | None:
    """Discard a stale selection, measure endpoints, and persist the winner."""
    output_path.unlink(missing_ok=True)
    selected = select_nearest_maa_endpoint()
    if selected is None:
        log("WARN", "All MAA endpoints are unavailable; keeping the template default")
        return None

    write_maa_endpoint(selected, output_path)
    return selected


def dump_yaml(data: dict) -> str:
    return yaml.dump(
        data,
        Dumper=LiteralBlockDumper,
        sort_keys=False,
        allow_unicode=True,
    )


def read_first_line(path: Path) -> str | None:
    if not path.exists():
        return None

    lines = path.read_text(encoding="utf-8").splitlines()
    if not lines:
        return None

    return lines[0].strip() or None


def detect_network_type() -> str:
    cpu_type_path = Path(SWARM_CPU_TYPE_FILE)
    network_type_path = Path(SWARM_NETWORK_TYPE_FILE)

    def read_cpu_type() -> str | None:
        return read_first_line(cpu_type_path)

    network_type = read_first_line(network_type_path)
    if network_type is None:
        raise ValueError(f"Network type file is missing or empty: {network_type_path}")
    if network_type not in ("trusted", "untrusted"):
        raise ValueError(f"Invalid network type '{network_type}' in {network_type_path}")

    cpu_type = read_cpu_type()
    if cpu_type is None:
        subprocess.run(
            ["/usr/bin/pki-cert-generator", "get-attestation-type", "--output", SWARM_CPU_TYPE_FILE],
            check=True
        )
        cpu_type = read_cpu_type()
    if cpu_type is None:
        raise ValueError(f"CPU type file is missing or empty: {cpu_type_path}")

    if network_type == "trusted" and cpu_type == "untrusted":
        raise ValueError("Network type 'trusted' is incompatible with CPU type 'untrusted'")

    return network_type


# Cert-gen consumes the whole section. The sync client schema accepts only the
# first three keys, so configure-sync-client drops timeout and tmp.
_NVTRUST_KEYS = ("verifier", "rimUrl", "ocspUrl", "timeout", "tmp")
_NVTRUST_SYNC_KEYS = ("verifier", "rimUrl", "ocspUrl")


def read_nvtrust(config_data: dict) -> dict | None:
    raw = config_data.get("nvtrust")
    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise ValueError("Invalid config: 'nvtrust' must be a mapping")

    unknown = sorted(set(raw) - set(_NVTRUST_KEYS))
    if unknown:
        raise ValueError(
            "Invalid config: unknown nvtrust keys: " + ", ".join(unknown)
        )

    verifier = raw.get("verifier", "nras")
    if isinstance(verifier, str):
        verifier = verifier.strip()
    if verifier not in ("nras", "proxy"):
        raise ValueError("Invalid config: nvtrust.verifier must be 'nras' or 'proxy'")

    rendered = {"verifier": verifier}
    urls = {}
    for key in ("rimUrl", "ocspUrl"):
        value = raw.get(key)
        if value is None:
            continue
        if not isinstance(value, str) or not value.strip():
            raise ValueError(f"Invalid config: nvtrust.{key} must be a non-empty string")
        urls[key] = value.strip()
    if urls and set(urls) != {"rimUrl", "ocspUrl"}:
        raise ValueError(
            "Invalid config: nvtrust.rimUrl and nvtrust.ocspUrl must both be set"
        )
    rendered.update(urls)

    if "timeout" in raw:
        timeout = raw["timeout"]
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or timeout <= 0:
            raise ValueError("Invalid config: nvtrust.timeout must be a positive number")
        rendered["timeout"] = timeout

    if "tmp" in raw:
        tmp = raw["tmp"]
        if not isinstance(tmp, str) or not tmp.strip():
            raise ValueError("Invalid config: nvtrust.tmp must be a non-empty string")
        rendered["tmp"] = tmp.strip()

    return rendered


def nvtrust_for_sync_client(nvtrust: dict) -> dict:
    return {key: nvtrust[key] for key in _NVTRUST_SYNC_KEYS if key in nvtrust}


def load_swarm_config(config_path: Path) -> dict:
    if not config_path.exists():
        raise ValueError(f"Swarm config does not exist: {config_path}")
    config_data = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
    if not isinstance(config_data, dict):
        raise ValueError("Invalid config: root must be a mapping")
    return config_data


def patch_template(
    template: dict,
    network_type: str,
    nvtrust: dict | None = None,
    network_id: str | None = None,
) -> dict:
    """Render the host's facts into the generate-chain template.

    `network_id` writes the SUP-980 `networkID` extension into every root. A
    self-assembly seed MUST carry it: a joiner that discovered its anchor
    refuses a root that does not claim its own swarm, so a seed whose root has
    no extension strands the whole deployment. It is rendered on every provider
    for which the config declares a networkID, which costs a pinned-bundle
    swarm nothing - a pinned root is verified without the extension being
    looked at - and leaves any such swarm discoverable later.

    A template value is never trusted: the key is removed when the config
    declares no networkID, so the rendered root's networkID is exactly what
    /sp/swarm/config.yaml says or nothing at all.
    """
    certificates = template.get("certificates")
    if not isinstance(certificates, list):
        raise ValueError("Invalid template: 'certificates' must be a list")

    # The verifier trims the extension value it reads back, so a value rendered
    # with padding would produce a root no discovering node can match - its
    # extension would differ from the networkID every joiner compares it
    # against. read_network_id trims; this asserts that nothing between it and
    # here reintroduced padding.
    if network_id is not None and network_id != network_id.strip():
        raise ValueError(
            f"Invalid config: 'pki_authority.networkID' is rendered as "
            f"'{network_id}' but the root extension would be read back as "
            f"'{network_id.strip()}'"
        )

    for cert in certificates:
        if not isinstance(cert, dict) or cert.get("certRole") != "root":
            continue
        cert["networkType"] = network_type
        if network_id is None:
            cert.pop("networkID", None)
        else:
            cert["networkID"] = network_id

    if nvtrust is None:
        template.pop("nvtrust", None)
    else:
        template["nvtrust"] = nvtrust

    return template


def restore_template(template: dict) -> dict:
    """Turn the generation template into the import template `restore` mode needs.

    Derived from the shipped template instead of being a second file on purpose.
    The ids, the certificate types and the signer graph have to be exactly the
    ones this swarm's chain was generated with - they are also the SwarmSecrets
    row names `00-initialize-secrets.sh` stores and the restore unit writes back
    - so a second file that can drift from the first is a second file that
    eventually will, and the symptom would be a node certificate issued from the
    wrong subroot.

    Every CA in the template becomes a `certRole: existing` entry that points at
    the directory the generated chain would have been written to, which is
    exactly where the restore unit put the restored PEMs. The end-entity entries
    are passed through untouched, so pass 3 of tee-pki's ChainGenerator issues
    this node's certificate from the restored device-enrollment subroot.
    """
    certificates = template.get("certificates")
    if not isinstance(certificates, list):
        raise ValueError("Invalid template: 'certificates' must be a list")

    rendered = []
    imported = []
    for index, cert in enumerate(certificates):
        if not isinstance(cert, dict):
            raise ValueError(f"Invalid template: 'certificates[{index}]' must be a mapping")

        cert_role = cert.get("certRole")
        cert_id = cert.get("id")
        if not isinstance(cert_id, str) or not cert_id.strip():
            raise ValueError(
                f"Invalid template: 'certificates[{index}].id' must be a non-empty string"
            )

        if cert_role == "endentity":
            rendered.append(copy.deepcopy(cert))
            continue

        if cert_role not in ("root", "subroot"):
            raise ValueError(
                f"Invalid template: '{cert_id}.certRole' is '{cert_role}'; a restore "
                "template is rendered from roots, subroots and end-entities only"
            )

        output_path = cert.get("outputPath")
        if not isinstance(output_path, str) or not output_path.strip():
            raise ValueError(
                f"Invalid template: '{cert_id}.outputPath' must be a non-empty string; "
                "it is where the restored PEMs are read from"
            )

        cert_type = cert.get("certType")
        if not isinstance(cert_type, str) or not cert_type.strip():
            raise ValueError(
                f"Invalid template: '{cert_id}.certType' must be a non-empty string"
            )

        entry = {
            "id": cert_id,
            "certRole": "existing",
            "certType": cert_type,
            # The directory the chain was generated into is the directory the
            # restore unit writes the restored chain back to.
            "importPath": output_path,
        }
        # An imported entry may only be signed by another imported entry, and
        # every CA in this template is imported, so the signer graph carries over
        # unchanged. A root has no signer and keeps none.
        if cert_role == "subroot":
            signer = cert.get("signer")
            if not isinstance(signer, str) or not signer.strip():
                raise ValueError(
                    f"Invalid template: '{cert_id}.signer' must be a non-empty string"
                )
            entry["signer"] = signer
        rendered.append(entry)
        imported.append(cert_id)

    if not imported:
        raise ValueError(
            "Invalid template: a restore template needs at least one CA to import; "
            "this one declares no root and no subroot"
        )
    if not any(cert.get("certRole") == "endentity" for cert in rendered):
        raise ValueError(
            "Invalid template: a restore template needs the end-entity entry for "
            "this node's certificate; this one declares none"
        )

    restored = {key: value for key, value in template.items() if key != "certificates"}
    restored["certificates"] = rendered
    return restored


def require_restored_swarm_key(swarm_key_path: Path | None = None) -> None:
    """In `restore` mode the swarm key is an input, never something to generate.

    generate_swarm_key() skips an existing file, so the restored key survives it
    - but the file being ABSENT in restore mode is not a case to paper over by
    minting one. That key is what swarm-db encrypts gossip with: a fresh one
    here and the restored node's ring runs on a key no other node has, which is
    the exact fork the three-phase ordering exists to prevent.
    """
    # Resolved at call time, not bound into the signature: the path is a module
    # constant a test has to be able to point elsewhere, and a default argument
    # would freeze /etc/swarm/swarm.key at import.
    swarm_key_path = swarm_key_path or Path(SWARM_KEY_FILE)

    if not swarm_key_path.exists():
        raise ValueError(
            f"Refusing to render a restore config: {swarm_key_path} does not exist. "
            "swarm-restore.service writes the restored swarm key before this runs; "
            "generating one here would put this node's gossip on a key no other "
            "node of the swarm holds"
        )
    if not swarm_key_path.read_text(encoding="utf-8").strip():
        raise ValueError(
            f"Refusing to render a restore config: {swarm_key_path} is empty"
        )
    log("INFO", f"Using the restored swarm key at {swarm_key_path}")


def validate_cert_lifetimes(template: dict) -> None:
    """Reject a chain in which a certificate outlives the certificate that signs it.

    Everything in this template is generated in one pass on the bootstrap node, so a
    certificate's configured lifetime is also its signer's *remaining* lifetime at the
    moment of signing. A subordinate certificate that lives longer than its signer is
    therefore guaranteed to be orphaned before it expires: a verifier walking the chain
    rejects it on the expired issuer without ever looking at the leaf.
    """
    certificates = template.get("certificates")
    if not isinstance(certificates, list):
        raise ValueError("Invalid template: 'certificates' must be a list")

    lifetimes: dict[str, int] = {}
    signers: dict[str, str] = {}

    for index, cert in enumerate(certificates):
        if not isinstance(cert, dict):
            raise ValueError(f"Invalid template: 'certificates[{index}]' must be a mapping")

        cert_id = cert.get("id")
        if not isinstance(cert_id, str) or not cert_id.strip():
            raise ValueError(
                f"Invalid template: 'certificates[{index}].id' must be a non-empty string"
            )
        if cert_id in lifetimes:
            raise ValueError(f"Invalid template: duplicate certificate id '{cert_id}'")

        cert_params = cert.get("certParams")
        if not isinstance(cert_params, dict):
            raise ValueError(f"Invalid template: '{cert_id}.certParams' must be a mapping")

        lifetime = cert_params.get("lifetimeDays")
        if isinstance(lifetime, bool) or not isinstance(lifetime, int) or lifetime < 1:
            raise ValueError(
                f"Invalid template: '{cert_id}.certParams.lifetimeDays' must be a positive integer"
            )
        lifetimes[cert_id] = lifetime

        signer = cert.get("signer")
        if signer is None:
            continue
        if not isinstance(signer, str) or not signer.strip():
            raise ValueError(
                f"Invalid template: '{cert_id}.signer' must be a non-empty string when present"
            )
        signers[cert_id] = signer

    for cert_id, signer in signers.items():
        if signer not in lifetimes:
            raise ValueError(
                f"Invalid template: '{cert_id}' is signed by unknown certificate '{signer}'"
            )
        if lifetimes[cert_id] > lifetimes[signer]:
            raise ValueError(
                f"Invalid template: '{cert_id}' lives {lifetimes[cert_id]} days but its signer "
                f"'{signer}' lives {lifetimes[signer]} days; a certificate must not outlive "
                f"its issuer"
            )


def has_non_empty_value(value, field_name: str, value_type: type) -> bool:
    if value is None:
        return False

    if value_type not in (list, str):
        raise ValueError(f"Unsupported value type '{value_type.__name__}' for field '{field_name}'")

    if not isinstance(value, value_type):
        type_name = "list" if value_type is list else "string"
        raise ValueError(f"Invalid config: '{field_name}' must be a {type_name} or null")

    if value_type is str:
        return value.strip() != ""

    return len(value) > 0


def read_optional_bool(value, field_name: str) -> bool | None:
    if value is None:
        return None
    if isinstance(value, bool):
        return value
    raise ValueError(f"Invalid config: '{field_name}' must be a boolean or null")


CA_DISCOVERY_PEERS = "peers"

# Fields that only a self-assembly config carries, and fields only a legacy one
# carries. A config that mixes the two surfaces is rejected rather than
# reconciled: the legacy fields answer "which swarm has the operator already
# built", the new ones "which nodes was this deployment created with", and
# guessing which of two contradictory answers to honour is how a cluster forks.
_LEGACY_PEER_FIELDS = (
    ("swarm_db", "join_addresses", list),
    ("pki_authority", "caBundle", str),
    ("pki_authority", "servers", list),
)


def read_ca_discovery(pki_authority: dict) -> str | None:
    """Return the CA discovery source, or None when the gate is absent.

    The gate NAMES its source rather than being a boolean, so a future source
    can be added without overloading a flag - and so a typo is an error instead
    of a truthy value.
    """
    value = pki_authority.get("caDiscovery")
    if value is None:
        return None
    if not isinstance(value, str) or value.strip() != CA_DISCOVERY_PEERS:
        raise ValueError(
            "Invalid config: 'pki_authority.caDiscovery' must be "
            f"'{CA_DISCOVERY_PEERS}' or null"
        )
    return CA_DISCOVERY_PEERS


# SUP-1186: the `restore` section of /sp/swarm/config.yaml.
#
# Every field is validated here, before anything is fetched or decrypted, and an
# unknown key is an error rather than a value that silently does nothing: this
# section is the only place an operator says which swarm to bring back and which
# custodians may be asked to unwrap it, and a typo in it is a node that either
# restores the wrong swarm or restores nothing at all.
_RESTORE_KEYS = (
    "enabled",
    "swarm_id",
    "min_version",
    "root_fingerprint",
    "store",
    "custodians",
    "threshold",
    "allow_new_swarm",
)
# The payload store is untrusted either way - every guarantee comes from the
# payload's own AEAD tag, signature and operator pin - so this list is about
# which fetchers the image ships, not about which stores are trusted.
_RESTORE_STORE_BACKENDS = ("s3", "azure-blob", "file", "custodian", "git")
_FINGERPRINT_HEX_DIGITS = 64


def normalize_root_fingerprint(value: str) -> str:
    """The operator's optional root pin, in the one spelling the verifier uses.

    tee-pki compares `X509Certificate.fingerprint256`, which is colon-separated
    uppercase hex, and an operator copying a fingerprint out of `openssl x509`
    or a browser gets a different spelling of the same bytes. Normalising here
    rather than demanding one form turns a whole class of "the pin never
    matched" into a non-event; a value that is not 32 bytes of hex at all is
    still an error.
    """
    compact = value.replace(":", "").replace(" ", "").strip()
    if len(compact) != _FINGERPRINT_HEX_DIGITS or any(
        char not in "0123456789abcdefABCDEF" for char in compact
    ):
        raise ValueError(
            "Invalid config: 'restore.root_fingerprint' must be a SHA-256 "
            f"certificate fingerprint ({_FINGERPRINT_HEX_DIGITS} hex digits, "
            f"colons optional), got '{value}'"
        )
    upper = compact.upper()
    return ":".join(upper[index : index + 2] for index in range(0, len(upper), 2))


def read_restore(config_data: dict) -> dict | None:
    """Return the validated `restore` section, or None when there is none.

    The fields that name what to restore - `swarm_id`, `store`, `custodians` -
    are required only once `enabled` is true. A section that is present and off
    is still type-checked, so a mistake in it is found before the boot that
    depends on it rather than during one.
    """
    section = config_data.get("restore")
    if section is None:
        return None
    if not isinstance(section, dict):
        raise ValueError("Invalid config: 'restore' must be a mapping")

    unknown = sorted(set(section) - set(_RESTORE_KEYS))
    if unknown:
        raise ValueError(
            "Invalid config: unknown key(s) in 'restore': "
            + ", ".join(f"'{name}'" for name in unknown)
            + f"; allowed: {', '.join(_RESTORE_KEYS)}"
        )

    enabled = read_optional_bool(section.get("enabled"), "restore.enabled")
    enabled = bool(enabled)
    allow_new_swarm = bool(
        read_optional_bool(section.get("allow_new_swarm"), "restore.allow_new_swarm")
    )

    swarm_id = section.get("swarm_id")
    if has_non_empty_value(swarm_id, "restore.swarm_id", str):
        swarm_id = swarm_id.strip()
    elif enabled:
        raise ValueError(
            "Invalid config: 'restore.swarm_id' must name the swarm being "
            "restored when 'restore.enabled' is true"
        )
    else:
        swarm_id = ""

    min_version = section.get("min_version")
    if min_version is None:
        min_version = 0
    if isinstance(min_version, bool) or not isinstance(min_version, int) or min_version < 0:
        raise ValueError(
            "Invalid config: 'restore.min_version' must be a non-negative integer"
        )

    root_fingerprint = section.get("root_fingerprint")
    if has_non_empty_value(root_fingerprint, "restore.root_fingerprint", str):
        root_fingerprint = normalize_root_fingerprint(root_fingerprint)
    else:
        root_fingerprint = ""

    store = section.get("store")
    if store is None:
        if enabled:
            raise ValueError(
                "Invalid config: 'restore.store' must name where the sealed "
                "payloads are kept when 'restore.enabled' is true"
            )
        store = {}
    else:
        store = ensure_mapping(store, "restore.store")
        backend = store.get("backend")
        if not isinstance(backend, str) or backend.strip() not in _RESTORE_STORE_BACKENDS:
            raise ValueError(
                "Invalid config: 'restore.store.backend' must be one of "
                + ", ".join(f"'{name}'" for name in _RESTORE_STORE_BACKENDS)
            )
        store = {**store, "backend": backend.strip()}

    custodians = read_restore_custodians(section.get("custodians"), required=enabled)
    threshold = read_restore_threshold(section.get("threshold"), len(custodians))

    # The swarm names itself twice in this file and both have to be the same
    # swarm. `global_id` is what 00-initialize-secrets.sh writes into
    # SwarmIdPointer, and the unseal step pins the payload against
    # `restore.swarm_id` - so a mismatch restores one swarm's secrets under
    # another swarm's id, and the first thing that notices is whatever reads the
    # pointer, long after the restore reported success.
    global_id = config_data.get("global_id")
    if (
        enabled
        and has_non_empty_value(global_id, "global_id", str)
        and global_id.strip() != swarm_id
    ):
        raise ValueError(
            "Inconsistent /sp/swarm/config.yaml: 'restore.swarm_id' is "
            f"'{swarm_id}' but 'global_id' is '{global_id.strip()}'. The restored "
            "secrets would be written under an id that is not the swarm they "
            "belong to"
        )

    return {
        "enabled": enabled,
        "swarm_id": swarm_id,
        "min_version": min_version,
        "root_fingerprint": root_fingerprint,
        "store": store,
        "custodians": custodians,
        "threshold": threshold,
        "allow_new_swarm": allow_new_swarm,
    }


def read_restore_custodians(value, *, required: bool) -> list:
    if value is None:
        if required:
            raise ValueError(
                "Invalid config: 'restore.custodians' must list at least one "
                "custodian when 'restore.enabled' is true"
            )
        return []
    if not isinstance(value, list):
        raise ValueError("Invalid config: 'restore.custodians' must be a list")
    if required and not value:
        raise ValueError(
            "Invalid config: 'restore.custodians' must list at least one "
            "custodian when 'restore.enabled' is true"
        )

    custodians = []
    backends = []
    for index, entry in enumerate(value):
        entry = ensure_mapping(entry, f"restore.custodians[{index}]")
        backend = entry.get("backend")
        if not isinstance(backend, str) or not backend.strip():
            raise ValueError(
                f"Invalid config: 'restore.custodians[{index}].backend' must be "
                "a non-empty string"
            )
        backend = backend.strip()
        # Two entries for the same backend would both be asked for the same
        # share and the k-of-n count would overstate how many independent
        # parties actually have to agree.
        if backend in backends:
            raise ValueError(
                f"Invalid config: 'restore.custodians' lists '{backend}' twice"
            )
        backends.append(backend)
        custodians.append({**entry, "backend": backend})
    return custodians


def read_restore_threshold(value, custodian_count: int) -> dict:
    """`k` shares out of `n`, with the obvious default and the checks that matter.

    `n` may exceed the number of configured custodians - an offline Shamir share
    held by a person is one of the n and is not reachable from a config - but it
    can never be smaller, because then some wrapped share in the payload would
    belong to no party at all.
    """
    if value is None:
        if custodian_count == 0:
            return {"k": 0, "n": 0}
        return {"k": custodian_count, "n": custodian_count}

    threshold = ensure_mapping(value, "restore.threshold")
    unknown = sorted(set(threshold) - {"k", "n"})
    if unknown:
        raise ValueError(
            "Invalid config: unknown key(s) in 'restore.threshold': "
            + ", ".join(f"'{name}'" for name in unknown)
        )
    numbers = {}
    for field in ("k", "n"):
        number = threshold.get(field)
        if isinstance(number, bool) or not isinstance(number, int) or number < 1:
            raise ValueError(
                f"Invalid config: 'restore.threshold.{field}' must be a positive integer"
            )
        numbers[field] = number

    if numbers["k"] > numbers["n"]:
        raise ValueError(
            "Invalid config: 'restore.threshold.k' cannot exceed "
            f"'restore.threshold.n' ({numbers['k']} > {numbers['n']})"
        )
    if custodian_count > numbers["n"]:
        raise ValueError(
            f"Invalid config: 'restore.custodians' lists {custodian_count} "
            f"custodian(s) but 'restore.threshold.n' is {numbers['n']}"
        )
    return numbers


def read_network_id(pki_authority: dict, *, required: bool) -> str | None:
    """The swarm's network ID, trimmed.

    Trimmed because the root certificate verifier trims the extension value it
    reads back (tee-pki root-certificate-verifier.ts), so an untrimmed value
    here would render a root no discovering node could match.
    """
    value = pki_authority.get("networkID")
    if value is None or (isinstance(value, str) and not value.strip()):
        if required:
            raise ValueError(
                "Invalid config: 'pki_authority.networkID' must be a non-empty string"
            )
        return None
    if not isinstance(value, str):
        raise ValueError(
            "Invalid config: 'pki_authority.networkID' must be a string or null"
        )
    return value.strip()


# --- SUP-982: the seed rule --------------------------------------------------

# Nobody promotes a self-assembly node's config the way cluster.sh promotes a
# bootstrap node's (scripts/azure/cluster.sh, promote_bootstrap_config), so the
# node has to re-derive on EVERY boot whether it may create a swarm. The rule is
# "permit-and-quiet" (docs/09-self-assembly.md, D3): three conditions, cheapest
# first, and every refusal resolves `normal` instead of erroring - a node that
# may not create a swarm can always enrol into one.
SEED_QUIET_WINDOW_SECONDS = 600

# Scratch state, NOT a health record: /run/sp-health holds one *.json per unit
# and :9180 enumerates it on an unauthenticated port. Under /run all the same,
# so the streak is per-boot by construction - which is required and not
# incidental, because "has any peer served a CA since this node booted" is a
# per-boot question.
SEED_RUNTIME_DIR = "/run/sp-seed-rule"
SEED_QUIET_SINCE_FILE = f"{SEED_RUNTIME_DIR}/quiet-since"

SEED_PEER_PROBE_CONNECT_TIMEOUT_SECONDS = 2
SEED_PEER_PROBE_TOTAL_TIMEOUT_SECONDS = 5
SEED_PEER_PROBE_MAX_WORKERS = 16
PEM_CERTIFICATE_MARKER = "-----BEGIN CERTIFICATE-----"

# One class per outcome, published to /run/sp-health so the decision is readable
# from outside the journal a -release guest cannot show.
SEED_REASON_NOT_DECLARED = "seed-not-declared"
SEED_REASON_WINDOW_CLOSED = "bootstrap-window-closed"
SEED_REASON_PEER_SERVES_CA = "peer-serves-ca"
SEED_REASON_QUIET_WINDOW = "seed-quiet-window"
SEED_REASON_MAY_CREATE = "seed-may-create-swarm"

SEED_RULE_RECORD = "pki-seed-rule"
SEED_RULE_UNIT = "pki-vm-mode.service"
# One attempt is bounded at 180s by pki-vm-mode.service and the next write
# lands RestartSec=30 later, so this bounds one attempt with room to spare: an
# `attempting` record left by a publisher systemd killed still goes stale.
SEED_RULE_HEALTH_TTL_SECONDS = 300

# EX_TEMPFAIL. `get-vm-mode` exits with this while the quiet window is still
# being observed. It is a RETRY, not a verdict on this node: see
# SeedRuleUndecided.
SEED_RULE_UNDECIDED_EXIT_CODE = 75

# A deployment-time + 2h window is what the template renders (ADR D3). Anything
# an order of magnitude longer is a mis-rendered template that leaves the
# creation window open for the cluster's whole life, which is the one input that
# turns the accepted residual risk into a standing one. Warned about rather than
# refused: the field is an operator's to choose, and refusing would strand a
# cluster that is otherwise fine.
SEED_WINDOW_SANITY_WARNING_SECONDS = 24 * 60 * 60


def format_rfc3339(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_bootstrap_before(swarm_db: dict, *, required: bool) -> datetime | None:
    """`swarm_db.bootstrap_before` as an aware UTC instant, or None when absent.

    Parsed on every self-assembly node and not only on the seed, so a typo in
    the one field a template renders identically everywhere fails on the first
    node to boot rather than on the single node whose decision needs it.

    Both YAML shapes are accepted because PyYAML already turns an UNQUOTED
    RFC 3339 scalar into a `datetime` - converted to UTC and with the tzinfo
    dropped - while a quoted one arrives as a string. A naive value is therefore
    read as UTC, which is exactly what PyYAML means by it.
    """
    value = swarm_db.get("bootstrap_before")
    if value is None or (isinstance(value, str) and not value.strip()):
        if required:
            raise ValueError(
                "Invalid config: 'swarm_db.seed' is true, so "
                "'swarm_db.bootstrap_before' must be an RFC 3339 instant such as "
                "'2026-12-02T16:35:00Z'. Without a deadline, a seed that comes "
                "back after the whole cluster was lost silently creates an empty "
                "replacement (docs/09-self-assembly.md, D3)"
            )
        return None

    if isinstance(value, datetime):
        parsed = value
    elif isinstance(value, date):
        raise ValueError(
            "Invalid config: 'swarm_db.bootstrap_before' must name an instant, not "
            f"just a date: got '{value.isoformat()}'"
        )
    elif isinstance(value, str):
        try:
            parsed = datetime.fromisoformat(value.strip())
        except ValueError as error:
            raise ValueError(
                "Invalid config: 'swarm_db.bootstrap_before' must be an RFC 3339 "
                f"instant such as '2026-12-02T16:35:00Z': {error}"
            ) from error
    else:
        raise ValueError(
            "Invalid config: 'swarm_db.bootstrap_before' must be an RFC 3339 string"
        )

    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def seed_probe_curl() -> str:
    """The curl binary. Overridable so the probe itself can be tested."""
    return os.environ.get("SP_CURL", "/usr/bin/curl")


def seed_quiet_since_path() -> Path:
    return Path(os.environ.get("SP_SEED_QUIET_SINCE_FILE", SEED_QUIET_SINCE_FILE))


def probe_peer_serves_ca(server: str) -> bool:
    """True iff `server` answered the CA endpoint with a PEM certificate.

    The same unauthenticated request CA discovery makes (docs/03-node-join.md,
    "CA discovery"), and the same one cluster.sh's `fetch_ca` and
    sp-node-serving-probe make, with TLS verification off: the trust anchor that
    would let this node verify the server is the very thing it is asking for.
    Nothing from the response is used beyond "a PEM arrived" - verifying the
    root belongs to the sync client, which runs later and against this same
    list.
    """
    result = subprocess.run(
        [
            seed_probe_curl(),
            "--silent",
            "--show-error",
            "--fail",
            "--insecure",
            "--connect-timeout", str(SEED_PEER_PROBE_CONNECT_TIMEOUT_SECONDS),
            "--max-time", str(SEED_PEER_PROBE_TOTAL_TIMEOUT_SECONDS),
            f"https://{server}/api/v1/pki/certs/ca",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        log("INFO", f"Peer {server} serves no CA (curl exit {result.returncode})")
        return False
    if PEM_CERTIFICATE_MARKER not in result.stdout:
        log("WARN", f"Peer {server} answered the CA endpoint without a PEM certificate")
        return False
    log("INFO", f"Peer {server} serves a CA")
    return True


def probe_peers_serving_ca(servers: list[str]) -> list[str]:
    """Which of `servers` serve a CA right now, in the order they were given.

    A probe that could not RUN is not evidence of silence, and silence is the
    one observation that lets a seed create a swarm. A missing curl would
    otherwise read as "no peer answered" on every peer at once - the exact input
    that forks a live cluster - so a raised probe fails the whole decision and
    leaves the retry to systemd.
    """
    if not servers:
        return []

    serving: set[str] = set()
    worker_count = min(SEED_PEER_PROBE_MAX_WORKERS, len(servers))
    with concurrent.futures.ThreadPoolExecutor(max_workers=worker_count) as executor:
        futures = {
            executor.submit(probe_peer_serves_ca, server): server
            for server in servers
        }
        for future in concurrent.futures.as_completed(futures):
            server = futures[future]
            try:
                answered = future.result()
            except Exception as error:
                raise RuntimeError(
                    f"The CA probe for peer {server} could not run: {error}. "
                    "Refusing to read a probe that never happened as silence"
                ) from error
            if answered:
                serving.add(server)

    return [server for server in servers if server in serving]


class SeedRuleVerdict(NamedTuple):
    """What the seed rule decided on one boot attempt.

    `mode` is None when the rule has NOT decided: the quiet window is still
    being observed and this attempt has to be retried. `conditions` carries only
    the conditions that were actually evaluated, so the published record never
    claims a check the rule short-circuited past.
    """

    mode: str | None
    reason_class: str
    reason: str
    quiet_since: datetime | None
    serving: tuple[str, ...]
    conditions: dict


class SeedRuleUndecided(Exception):
    """The quiet window is still being observed; retry the attempt.

    Not a failure of this node. `get-vm-mode` deliberately leaves
    /etc/swarm/swarm-vm-mode UNWRITTEN and exits non-zero, so that neither
    pki-cert-init nor pki-authority-sync can act on a half-made decision and so
    pki-vm-mode.service's existing Restart=on-failure/RestartSec=30 loop owns
    the retry. That is the SUP-375 contract applied unchanged: one bounded
    attempt per start, no new timer, and no unit timeout raised to fit a 10
    minute wait inside a 180 second attempt.
    """

    def __init__(self, verdict: SeedRuleVerdict):
        super().__init__(verdict.reason)
        self.verdict = verdict


def seed_rule_verdict(
    *,
    seed: bool | None,
    bootstrap_before: datetime | None,
    now: datetime,
    probe_serving,
    quiet_since: datetime | None,
    quiet_window_seconds: int = SEED_QUIET_WINDOW_SECONDS,
) -> SeedRuleVerdict:
    """The permit-and-quiet rule, as a function of its inputs only.

    Three conditions (docs/09-self-assembly.md, D3), each one a refusal that
    resolves `normal`:

    1. `swarm_db.seed: true` - a worker can never create a swarm, however the
       network behaves, so two nodes of one deployment can never both `init`;
    2. now is before `swarm_db.bootstrap_before` - the only condition that can
       tell "a cluster that never existed" from "a cluster whose nodes all
       happen to be down", because that difference is not observable from the
       network at all;
    3. no peer has served a CA for a continuous `quiet_window_seconds` - this is
       what makes the seed's OWN reboot safe, and it is what
       promote_bootstrap_config achieves today by rewriting the config.

    `probe_serving` is a callable and not a list on purpose: the conditions are
    ordered cheapest first, and a node that fails (1) or (2) must not put a
    request on the network to find out something it has already been refused.
    The verdict is still a function of its inputs - the same seed, clock and
    probe results give the same verdict - and that is what makes every row of
    the D3 failure-mode table testable without an Azure deployment, exactly as
    `boot_guard_verdict` is on the OpenStack side.
    """
    conditions = {"seed_declared": seed is True}

    if seed is not True:
        return SeedRuleVerdict(
            "normal",
            SEED_REASON_NOT_DECLARED,
            "'swarm_db.seed' is not true, so this node never creates a swarm: "
            "enrolling and discovering the CA from its peers",
            None,
            (),
            conditions,
        )

    if bootstrap_before is None:
        # read_bootstrap_before refuses this config before the rule is reached;
        # a caller that skipped it must not get a seed with no deadline.
        raise ValueError(
            "Invalid config: 'swarm_db.seed' is true, so "
            "'swarm_db.bootstrap_before' must be an RFC 3339 instant"
        )

    conditions["creation_window_open"] = now < bootstrap_before
    if not conditions["creation_window_open"]:
        return SeedRuleVerdict(
            "normal",
            SEED_REASON_WINDOW_CLOSED,
            f"the creation window closed at {format_rfc3339(bootstrap_before)} and "
            f"it is now {format_rfc3339(now)}: this seed enrols rather than create "
            "a second swarm, and waits for as long as that takes",
            None,
            (),
            conditions,
        )

    serving = tuple(probe_serving())
    conditions["no_peer_serves_ca"] = not serving
    if serving:
        return SeedRuleVerdict(
            "normal",
            SEED_REASON_PEER_SERVES_CA,
            f"{len(serving)} peer(s) already serve a CA: this seed enrols into the "
            "swarm it created rather than create a second one",
            None,
            serving,
            conditions,
        )

    if quiet_since is None or quiet_since > now:
        # quiet_since > now is a clock that went backwards mid-window. The
        # streak restarts rather than being credited: a seed must never be
        # handed a window it did not observe.
        return SeedRuleVerdict(
            None,
            SEED_REASON_QUIET_WINDOW,
            f"no peer serves a CA; observing the {quiet_window_seconds}s quiet "
            "window before this seed may create a swarm",
            now,
            (),
            conditions,
        )

    elapsed = int((now - quiet_since).total_seconds())
    if elapsed >= quiet_window_seconds:
        return SeedRuleVerdict(
            "init",
            SEED_REASON_MAY_CREATE,
            f"no peer served a CA for {elapsed}s of a {quiet_window_seconds}s quiet "
            f"window, and the creation window is open until "
            f"{format_rfc3339(bootstrap_before)}: creating the swarm",
            quiet_since,
            (),
            conditions,
        )

    return SeedRuleVerdict(
        None,
        SEED_REASON_QUIET_WINDOW,
        f"no peer serves a CA; {elapsed}s of {quiet_window_seconds}s of quiet "
        "observed before this seed may create a swarm",
        quiet_since,
        (),
        conditions,
    )


def read_quiet_since(path: Path) -> datetime | None:
    """The start of the current silence streak, as epoch seconds in a file.

    Validated by CONTENT, not existence: an empty or non-numeric sentinel means
    "no streak" and is rewritten, the same lesson sp-node-serving-probe's
    first-run sentinel paid for. A truncated file is not hypothetical, because
    the write truncates before it writes.
    """
    try:
        text = path.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if not text:
        return None
    try:
        return datetime.fromtimestamp(int(text), tz=timezone.utc)
    except (ValueError, OverflowError, OSError):
        log("WARN", f"Ignoring an unusable quiet-window sentinel in {path}: {text!r}")
        return None


def persist_quiet_since(path: Path, moment: datetime | None) -> bool:
    """Record the start of the current silence streak, or clear it.

    Returns False when the sentinel could not be made to say `moment`.

    Cleared by every verdict that did NOT come from the window - a worker, a
    closed window, a peer that answered - so a stale sentinel can never feed a
    later decision. An `init` verdict KEEPS it, so that re-running `get-vm-mode`
    in the same boot gives `init` again rather than restarting a window whose
    answer is already written to /etc/swarm/swarm-vm-mode.

    A streak that cannot be written never completes, so the seed keeps probing
    and never creates a swarm. That is the safe direction, so the failure is
    logged rather than raised - but the caller is told, because a seed stuck in
    `attempting` for a reason that is nowhere on :9180 is not diagnosable from
    outside the guest.
    """
    if moment is None:
        try:
            path.unlink(missing_ok=True)
        except OSError as error:
            log("WARN", f"Could not clear the quiet-window sentinel {path}: {error}")
            return False
        return True

    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_name(f"{path.name}.tmp")
        temporary.write_text(f"{int(moment.timestamp())}\n", encoding="utf-8")
        temporary.replace(path)
    except OSError as error:
        log("WARN", f"Could not record the quiet-window start in {path}: {error}")
        return False
    return True


def publish_seed_rule_health(verdict: SeedRuleVerdict) -> None:
    """Publish the seed rule's verdict to /run/sp-health.

    Every field is COMPOSED here, never captured: the class is one of five
    literals in this module, the reason is those literals plus counts and
    instants this module computed, and the booleans are the conditions the rule
    actually evaluated. No byte of a peer's response reaches the record, and
    neither does a peer address - `authority_servers` in
    pki-authority-sync.json already names them, and :9180 is plain HTTP on a
    port opened with no source restriction.

    `gate` is FALSE. The gate for pki-vm-mode.service is already published by
    sp-boot-attempt as pki-vm-mode.json; this is a second, non-gate record for
    the same unit saying WHICH of the three conditions decided. A second gate
    record would make the rollup count one gate twice.
    """
    publisher = os.environ.get("SP_HEALTH_PUBLISH", "/usr/local/bin/sp-health-publish")
    if not os.access(publisher, os.X_OK):
        log("INFO", f"No health publisher at {publisher}: seed-rule record not written")
        return

    undecided = verdict.mode is None
    arguments = [
        publisher,
        "--unit", SEED_RULE_UNIT,
        "--record", SEED_RULE_RECORD,
        "--state", "attempting" if undecided else "ok",
        "--reason-class", verdict.reason_class,
        "--reason", verdict.reason,
        "--ttl-sec", str(SEED_RULE_HEALTH_TTL_SECONDS),
        "--gate", "false",
        "--terminal", "false",
        # A decided verdict is this publisher's last word: pki-vm-mode.service
        # succeeds and never runs again this boot, so without `final` the record
        # would age into `stale` while being perfectly true (SUP-950).
        "--final", "false" if undecided else "true",
    ]
    for name, value in verdict.conditions.items():
        arguments += ["--bool", f"{name}={'true' if value else 'false'}"]

    result = subprocess.run(arguments, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        log(
            "WARN",
            f"Could not publish the seed-rule health record: {publisher} exited "
            f"{result.returncode}",
        )


def detect_self_assembly_state(
    swarm_db: dict,
    pki_authority: dict,
    *,
    now: datetime | None = None,
    probe_peers=None,
    quiet_since_path: Path | None = None,
) -> str:
    """The vm-mode decision for a self-assembling deployment (SUP-981/SUP-982).

    A node here knows its whole deployment up front - every peer, including
    itself - and no orchestrator will ever hand it a CA, so it discovers the
    trust anchor from its peers instead of being given one. The legacy fields
    cannot appear: see _LEGACY_PEER_FIELDS.

    Nobody rewrites this config after the swarm exists either, so whether this
    boot may create one is decided here, every time, by the seed rule
    (SUP-982). `init` on this branch comes from nothing else.

    `now`, `probe_peers` and `quiet_since_path` are the rule's three impure
    inputs, injected so the whole D3 failure-mode table is reachable from a
    unit test.
    """
    peers = read_self_assembly_peers(swarm_db)

    # Required here and nowhere else: with no pinned bundle, the networkID
    # extension in the discovered root is all that ties that root to this
    # swarm (docs/09-self-assembly.md, D2).
    read_network_id(pki_authority, required=True)

    conflicting = []
    for section_name, field, value_type in _LEGACY_PEER_FIELDS:
        section = swarm_db if section_name == "swarm_db" else pki_authority
        field_name = f"{section_name}.{field}"
        if has_non_empty_value(section.get(field), field_name, value_type):
            conflicting.append(field_name)
    if read_optional_bool(swarm_db.get("bootstrap"), "swarm_db.bootstrap") is not None:
        conflicting.append("swarm_db.bootstrap")

    if conflicting:
        raise ValueError(
            "Inconsistent /sp/swarm/config.yaml: 'pki_authority.caDiscovery' "
            "cannot be combined with " + ", ".join(f"'{name}'" for name in conflicting)
        )

    moment = now if now is not None else datetime.now(timezone.utc)
    seed = read_optional_bool(swarm_db.get("seed"), "swarm_db.seed")
    bootstrap_before = read_bootstrap_before(swarm_db, required=seed is True)
    if bootstrap_before is not None:
        window = bootstrap_before - moment
        if window.total_seconds() > SEED_WINDOW_SANITY_WARNING_SECONDS:
            log(
                "WARN",
                f"'swarm_db.bootstrap_before' is {format_rfc3339(bootstrap_before)}, "
                f"{int(window.total_seconds() // 3600)}h away. The creation window is "
                "meant to be hours wide; a window this long leaves this deployment "
                "exposed to the clock-rollback fork for its whole life "
                "(docs/09-self-assembly.md, D3)",
            )

    log(
        "INFO",
        f"'pki_authority.caDiscovery: {CA_DISCOVERY_PEERS}' is set with {len(peers)} "
        f"peer(s); seed={seed if seed is not None else '<not declared>'}",
    )

    # The same list CA discovery will be given, by construction: a seed that
    # probed an address discovery never asks - or skipped one it does - would be
    # deciding on evidence about a different set of nodes than the one it is
    # about to join.
    servers = self_assembly_peer_servers(swarm_db)
    probe = probe_peers if probe_peers is not None else probe_peers_serving_ca
    sentinel = quiet_since_path if quiet_since_path is not None else seed_quiet_since_path()

    try:
        verdict = seed_rule_verdict(
            seed=seed,
            bootstrap_before=bootstrap_before,
            now=moment,
            probe_serving=lambda: probe(servers),
            quiet_since=read_quiet_since(sentinel),
        )
    except Exception:
        # An attempt that could not observe the network observed nothing, so the
        # streak restarts rather than being credited with the time it was blind
        # for. Without this, a probe broken for ten minutes and then fixed would
        # hand the seed a window in which exactly one round saw silence.
        persist_quiet_since(sentinel, None)
        raise

    if not persist_quiet_since(sentinel, verdict.quiet_since) and verdict.mode is None:
        # Otherwise this node sits in `attempting`/`seed-quiet-window` for the
        # rest of the deployment's life with nothing on :9180 to say why the
        # window never completes. The path stays out of the record and in the
        # log line above it: the record is served on an unauthenticated port.
        verdict = verdict._replace(
            reason=verdict.reason
            + ". WARNING: the quiet-window sentinel under /run cannot be written, "
            "so the window can never complete and this seed will never create a swarm"
        )

    publish_seed_rule_health(verdict)

    # The addresses go on the console and in the journal, where only this guest
    # can read them, and never into the health record: see
    # publish_seed_rule_health.
    detail = f" ({', '.join(verdict.serving)})" if verdict.serving else ""
    log("INFO", f"Seed rule [{verdict.reason_class}]: {verdict.reason}{detail}")

    if verdict.mode is None:
        raise SeedRuleUndecided(verdict)
    return verdict.mode


def detect_swarm_pki_state(
    config_data: dict,
    *,
    now: datetime | None = None,
    probe_peers=None,
    quiet_since_path: Path | None = None,
) -> str:
    """Decide whether this boot creates a swarm or enrols into an existing one.

    `init` creates a new root CA, a new certificate chain and a new swarm key.
    Nothing it writes survives a reboot — the state disk is reformatted on every
    boot (src/initramfs/files/init.sh:243-252) — so a node that comes up in
    `init` mode a second time generates a *second* chain and a *second* swarm
    key and can no longer reach the swarm it created (SUP-655).

    The decision therefore gives knowledge of an existing swarm precedence over
    the bootstrap role: once the operator has written that swarm's peers and CA
    into this node's provider config, the node enrols like any other node, no
    matter that it was the one that bootstrapped it.

    `restore` (SUP-1186) sits under that same precedence rule and nowhere else:
    a config that names an existing swarm is `normal` whatever its `restore`
    section says, which is also what ends the restored node's restore role once
    its config is promoted to a join config.
    """
    swarm_db = config_data.get("swarm_db") or {}
    if not isinstance(swarm_db, dict):
        raise ValueError("Invalid config: 'swarm_db' must be a mapping")

    pki_authority = config_data.get("pki_authority")
    pki_authority = pki_authority or {}
    if not isinstance(pki_authority, dict):
        raise ValueError("Invalid config: 'pki_authority' must be a mapping")

    # SUP-981: the one key that can divert this function. It is absent from
    # every config cluster.sh, OpenStack, GCP and bare metal render, so all of
    # them fall through to the body below unchanged - and that body is not
    # edited. A reviewer can prove the compatibility claim by reading these
    # three lines (docs/09-self-assembly.md, D1 and D6).
    restore = read_restore(config_data)

    ca_discovery = read_ca_discovery(pki_authority)
    if ca_discovery is not None:
        if restore is not None and restore["enabled"]:
            # Self-assembly decides whether a boot may create a swarm with the
            # seed rule, every boot, from what the peers are serving. A restore
            # is the operator asserting the opposite - that no peer can serve
            # anything - and the two cannot both arbitrate the same boot.
            raise ValueError(
                "Inconsistent /sp/swarm/config.yaml: 'restore.enabled' cannot "
                "be combined with 'pki_authority.caDiscovery'"
            )
        return detect_self_assembly_state(
            swarm_db,
            pki_authority,
            now=now,
            probe_peers=probe_peers,
            quiet_since_path=quiet_since_path,
        )

    has_join_addresses = has_non_empty_value(
        swarm_db.get("join_addresses"),
        "swarm_db.join_addresses",
        list,
    )
    has_ca_bundle = has_non_empty_value(
        pki_authority.get("caBundle"),
        "pki_authority.caBundle",
        str,
    )
    has_servers = has_non_empty_value(
        pki_authority.get("servers"),
        "pki_authority.servers",
        list,
    )
    may_bootstrap = read_optional_bool(swarm_db.get("bootstrap"), "swarm_db.bootstrap")

    if has_join_addresses and has_ca_bundle and has_servers:
        if may_bootstrap:
            log(
                "INFO",
                "'swarm_db.bootstrap' is set and this config names an existing swarm: "
                "enrolling in 'normal' mode, the chain and the swarm key are not regenerated",
            )
        if restore is not None and restore["enabled"]:
            log(
                "INFO",
                "'restore.enabled' is set and this config names an existing swarm: "
                "enrolling in 'normal' mode, nothing is unsealed. This is what a "
                "restored node's promoted config looks like on its next boot",
            )
        return VM_MODE_NORMAL

    if has_join_addresses or has_ca_bundle or has_servers:
        raise ValueError(
            "Inconsistent /sp/swarm/config.yaml: 'swarm_db.join_addresses', "
            "'pki_authority.caBundle' and 'pki_authority.servers' must be either all empty "
            "or all non-empty"
        )

    if restore is not None and restore["enabled"]:
        # Checked here rather than in read_restore: `swarm_db.bootstrap: false`
        # is only contradictory once this config turns out to name no swarm, and
        # read_restore does not get to see the rest of the config.
        if may_bootstrap is False:
            raise ValueError(
                "Inconsistent /sp/swarm/config.yaml: 'restore.enabled' is true "
                "but 'swarm_db.bootstrap' is false. A restoring node is the "
                "swarm's first node and has to be allowed to bootstrap it; set "
                "'swarm_db.bootstrap: true', or clear 'restore.enabled' and give "
                "this node the peers and CA of a swarm that is already running."
            )
        log(
            "INFO",
            f"'restore.enabled' is set for swarm '{restore['swarm_id']}' and this "
            f"config names no swarm to join: restoring from "
            f"{len(restore['custodians'])} custodian(s), "
            f"{restore['threshold']['k']}-of-{restore['threshold']['n']}. Nothing "
            "is generated; a failure to unseal leaves this node blocked rather "
            "than creating a new swarm"
            + (
                " (restore.allow_new_swarm is set: a failure to unseal creates a "
                "NEW swarm instead)"
                if restore["allow_new_swarm"]
                else ""
            ),
        )
        return VM_MODE_RESTORE

    if may_bootstrap is False:
        raise ValueError(
            "Refusing to create a swarm: 'swarm_db.bootstrap' is false and "
            "'/sp/swarm/config.yaml' names no swarm to join. Either set "
            "'swarm_db.join_addresses', 'pki_authority.caBundle' and "
            "'pki_authority.servers' to the swarm this node belongs to, or set "
            "'swarm_db.bootstrap: true' to create a new one."
        )

    if may_bootstrap is None:
        log(
            "WARN",
            "'/sp/swarm/config.yaml' names no swarm to join and does not declare "
            "'swarm_db.bootstrap'; assuming this node creates a new swarm. Declare "
            "'swarm_db.bootstrap: true' explicitly — on a node that has already "
            "bootstrapped a swarm this mode generates a second, unrelated chain",
        )

    return VM_MODE_INIT


def ensure_mapping(value, field_name: str, *, allow_empty: bool = True) -> dict:
    if not isinstance(value, dict):
        raise ValueError(f"Invalid config: '{field_name}' must be a mapping")
    if not allow_empty and not value:
        raise ValueError(f"Invalid config: '{field_name}' must not be empty")
    return value


def read_string_list(value, field_name: str) -> list[str]:
    if value is None:
        return []
    if not isinstance(value, list):
        raise ValueError(f"Invalid config: '{field_name}' must be a list or null")

    result = []
    for index, item in enumerate(value):
        if not isinstance(item, str):
            raise ValueError(f"Invalid config: '{field_name}[{index}]' must be a string")

        stripped_item = item.strip()
        if not stripped_item:
            raise ValueError(f"Invalid config: '{field_name}[{index}]' must not be empty")
        result.append(stripped_item)

    return result


def extract_host_from_address(address: str, field_name: str) -> str:
    stripped_address = address.strip()
    if not stripped_address:
        raise ValueError(f"Invalid config: '{field_name}' must not contain empty values")

    if stripped_address.startswith("["):
        closing_bracket_index = stripped_address.find("]")
        if closing_bracket_index == -1:
            raise ValueError(
                f"Invalid value '{address}' in '{field_name}': missing closing bracket for IPv6 host"
            )

        host = stripped_address[1:closing_bracket_index].strip()
        if not host:
            raise ValueError(f"Invalid value '{address}' in '{field_name}': empty IPv6 host")

        suffix = stripped_address[closing_bracket_index + 1:]
        if suffix and not (suffix.startswith(":") and suffix[1:].isdigit()):
            raise ValueError(f"Invalid value '{address}' in '{field_name}': unexpected suffix '{suffix}'")

        return host

    try:
        ipaddress.IPv6Address(stripped_address)
        return stripped_address
    except ValueError:
        pass

    if ":" in stripped_address:
        host_candidate, port_candidate = stripped_address.rsplit(":", 1)
        if host_candidate and port_candidate.isdigit():
            return host_candidate

    return stripped_address


def format_host_port(host: str, port: int) -> str:
    """`host:port`, bracketing a bare IPv6 host so the result re-parses."""
    try:
        ipaddress.IPv6Address(host)
        return f"[{host}]:{port}"
    except ValueError:
        return f"{host}:{port}"


def normalize_address_for_sync_server(address: str, field_name: str) -> str:
    host = extract_host_from_address(address, field_name)
    return format_host_port(host, SYNC_CLIENT_PORT)


def normalize_join_address_for_sync_server(join_address: str) -> str:
    return normalize_address_for_sync_server(join_address, "swarm_db.join_addresses")


def build_discovery_sync_client_pki_authority(swarm_db: dict, pki_authority: dict) -> dict:
    """Render the sync-client config for a self-assembling node (SUP-981).

    `swarm_db.peers` is the whole deployment on the gossip port; the sync client
    needs the same hosts on the PKI port, and it needs them as `servers`,
    because on this path that one list is both the peers discovery asks for a
    root and the authorities enrolment is tried against.

    This node's own address is dropped when the config says what it is. Nothing
    depends on it being dropped: a node that asks itself gets a refused
    connection, which discovery already counts as silence. It is removed
    because a self-entry makes every health record and every log line name an
    address that was never going to answer.
    """
    rendered_pki_authority = {
        key: value
        for key, value in pki_authority.items()
        # No pinned bundle on this path, by construction: detect_swarm_pki_state
        # has already refused a config that carries both surfaces, so this only
        # guards against rendering an empty-string caBundle the sync client
        # would then have to interpret.
        if key != "caBundle"
    }
    rendered_pki_authority["caDiscovery"] = CA_DISCOVERY_PEERS
    rendered_pki_authority["servers"] = self_assembly_peer_servers(swarm_db)
    return rendered_pki_authority


def read_self_assembly_peers(swarm_db: dict) -> list[str]:
    """`swarm_db.peers`, which a self-assembly config must carry.

    Non-empty is part of reading the field, not a check one caller happens to
    make: on this path `peers` IS the deployment, and the cost of treating a
    missing list as "no peers" is a node that quietly becomes a swarm of one -
    in the PKI chain (SUP-981), in the seed rule (SUP-982) and in the gossip
    bootstrap list (SUP-988) alike.
    """
    peers = read_string_list(swarm_db.get("peers"), "swarm_db.peers")
    if not peers:
        raise ValueError(
            "Invalid config: 'pki_authority.caDiscovery' is set, so "
            "'swarm_db.peers' must list every node of this deployment, "
            "including this one"
        )
    return peers


def self_assembly_peer_addresses(swarm_db: dict, port: int) -> list[str]:
    """`swarm_db.peers` on `port`, deduplicated by host, with this node dropped.

    ONE derivation of "the rest of my deployment" for every consumer of it. The
    list is written once by the template and read for three different ports'
    worth of purposes, so the self-exclusion and the deduplication live here and
    the callers only choose a port. A caller that re-derived either would be a
    node that probes, enrols or gossips against a different set than the other
    two - and on this path the set IS the swarm.
    """
    peers = read_self_assembly_peers(swarm_db)
    own_address = swarm_db.get("advertise_addr")
    own_host = None
    if has_non_empty_value(own_address, "swarm_db.advertise_addr", str):
        own_host = extract_host_from_address(own_address, "swarm_db.advertise_addr")

    addresses = []
    seen_hosts = set()
    for peer in peers:
        host = extract_host_from_address(peer, "swarm_db.peers")
        if host == own_host or host in seen_hosts:
            continue
        seen_hosts.add(host)
        addresses.append(format_host_port(host, port))
    return addresses


def self_assembly_peer_servers(swarm_db: dict) -> list[str]:
    """`swarm_db.peers` as PKI authority addresses, with this node dropped.

    The servers the sync client discovers a root from and enrols against
    (SUP-981), and the addresses the seed rule probes for quiet (SUP-982).
    """
    return self_assembly_peer_addresses(swarm_db, SYNC_CLIENT_PORT)


def self_assembly_memberlist_join_addresses(swarm_db: dict) -> list[str]:
    """`swarm_db.peers` as gossip bootstrap addresses, with this node dropped.

    SUP-988: a self-assembly config leaves `swarm_db.join_addresses` empty - the
    orchestrator that would have written it does not exist on this path - so
    without this the SwarmDB of every node in the deployment came up with an
    empty `memberlist.join_addresses` and gossiped with nobody. The PKI chain
    assembled and the store did not.
    """
    return self_assembly_peer_addresses(swarm_db, MEMBERLIST_PORT)


def read_vm_mode(vm_mode_path: Path) -> str:
    """The word pki-vm-mode.service already wrote: `init` or `normal`.

    Read back, never recomputed. detect_swarm_pki_state() probes peers and
    persists the seed's quiet-window timestamp, so calling it a second time here
    could reach a different verdict than the one this boot is already acting on.
    The renderer has to AGREE with the vm-mode, not hold an opinion of its own.

    Ordering makes the file certain to exist by the time this runs:
    generate-swarm-db-config.sh is swarm-db.service's ExecStartPre,
    swarm-db.service requires and follows pki-authority-sync.service, and that
    requires and follows pki-vm-mode.service - which is the unit that writes it.
    A seed skips pki-authority-sync on its ExecCondition, which systemd counts
    as success for dependents and still honours the ordering.

    So an unreadable file is a broken image, not a race, and it raises. The
    alternative - falling back to "no peers" - is the one outcome worth
    refusing: on a worker that is a node which quietly becomes a swarm of one,
    which is the whole of SUP-988.
    """
    try:
        first_line = vm_mode_path.read_text(encoding="utf-8").splitlines()[0]
    except (OSError, IndexError) as error:
        raise ValueError(
            f"Cannot read the vm-mode from {vm_mode_path}: {error}. "
            "pki-vm-mode.service writes it before anything that reads it starts, "
            "so this node's boot order is broken"
        ) from error

    vm_mode = first_line.strip()
    if vm_mode not in (VM_MODE_INIT, VM_MODE_NORMAL):
        raise ValueError(
            f"Unexpected vm-mode {vm_mode!r} in {vm_mode_path}: "
            f"expected {VM_MODE_INIT!r} or {VM_MODE_NORMAL!r}"
        )
    return vm_mode


def build_swarm_db_join_addresses(config_data: dict, vm_mode: str | None = None):
    """The `memberlist.join_addresses` this node's swarm-db config must carry.

    Which of the two peer surfaces answers that question is decided HERE, by the
    same `read_ca_discovery` gate that decides the vm-mode, and not a second
    time by the renderer: generate-swarm-db-config.sh asks this and splices in
    the answer.

    On the self-assembly path the answer also depends on `vm_mode`, which the
    caller must supply; the legacy path never reads it.

    **A seed in `init` mode gets an EMPTY list.** SUP-988 made this function
    hand every self-assembly node `peers` minus self, which is right for a
    joiner and deadlocks the seed. swarm-db treats a failed initial join as
    fatal (`swarm-db cluster/cluster.go:336-342`): with a non-empty list it
    returns an error and the process exits. On a cluster that does not exist
    yet, nothing is listening on any peer - the workers cannot run swarm-db
    until they have the seed's CA, and the seed is what serves it - so the
    seed's swarm-db exited and systemd restarted it every 5s forever.
    `swarm-services.service` has `Requires=swarm-db.service`, so the PKI
    authority never stayed up either, and `:9443` and `:7946` never opened: the
    deployment could not assemble, and the one node able to break the tie was
    the one blocked on the others. The legacy bootstrap path never hit this
    because it renders `join_addresses: []`, which swarm-db reads as "first node
    in cluster" (QA + CTO, SUP-984).

    An empty list is exactly as correct as it is on the legacy path: a node in
    `init` mode is creating the swarm, so there is nothing to join. The seed's
    own reboot is unaffected - its peers serve a CA by then, so the seed
    resolves `normal` and gets `peers` minus self, which is how it rejoins the
    swarm it created.

    swarm-db's fatal join is left alone deliberately. For a joiner it is the
    right behaviour and the only thing standing between a failed join and a
    node that silently becomes its own cluster.

    Deliberately unannotated: the legacy branch hands back whatever the config
    holds, which is a string list in every config in use and is not inspected
    here either way.
    """
    if not isinstance(config_data, dict):
        raise ValueError("Invalid config: root must be a mapping")

    swarm_db = ensure_mapping(config_data.get("swarm_db") or {}, "swarm_db")
    pki_authority = ensure_mapping(
        config_data.get("pki_authority") or {}, "pki_authority"
    )

    if read_ca_discovery(pki_authority) is not None:
        if vm_mode not in (VM_MODE_INIT, VM_MODE_NORMAL):
            raise ValueError(
                "A self-assembly config needs this node's vm-mode to render its "
                f"gossip bootstrap list, got {vm_mode!r}: a seed creating the "
                "swarm must join nothing, a node enrolling into it must join its "
                "peers"
            )
        if vm_mode == VM_MODE_INIT:
            return []
        return self_assembly_memberlist_join_addresses(swarm_db)

    # The legacy surface, returned exactly as the config carries it - not
    # validated, not normalised, not even type-checked. Every swarm in use is on
    # this path and the orchestrator that wrote the field also wrote the port;
    # anything done to the value here would be a change to what cluster.sh,
    # OpenStack and bare-metal nodes have gossiped against all along.
    return swarm_db.get("join_addresses") or []


def build_sync_client_pki_authority(config_data: dict) -> dict:
    if not isinstance(config_data, dict):
        raise ValueError("Invalid config: root must be a mapping")

    swarm_db = ensure_mapping(config_data.get("swarm_db") or {}, "swarm_db")
    pki_authority = ensure_mapping(config_data.get("pki_authority"), "pki_authority", allow_empty=False)

    if read_ca_discovery(pki_authority) is not None:
        rendered = {
            "pki_authority": build_discovery_sync_client_pki_authority(
                swarm_db, pki_authority
            )
        }
        apply_sync_client_attestation(rendered["pki_authority"], config_data)
        nvtrust = read_nvtrust(config_data)
        if nvtrust is not None:
            rendered["nvtrust"] = nvtrust_for_sync_client(nvtrust)
        return rendered

    existing_servers = read_string_list(pki_authority.get("servers"), "pki_authority.servers")
    join_addresses = read_string_list(swarm_db.get("join_addresses"), "swarm_db.join_addresses")

    merged_servers = []
    seen_servers = set()
    seen_server_hosts = set()

    for server in existing_servers:
        if server in seen_servers:
            continue
        seen_servers.add(server)
        seen_server_hosts.add(extract_host_from_address(server, "pki_authority.servers"))
        merged_servers.append(server)

    for join_address in join_addresses:
        join_host = extract_host_from_address(join_address, "swarm_db.join_addresses")
        if join_host in seen_server_hosts:
            continue

        normalized_server = normalize_join_address_for_sync_server(join_address)
        if normalized_server in seen_servers:
            continue
        seen_servers.add(normalized_server)
        seen_server_hosts.add(join_host)
        merged_servers.append(normalized_server)

    rendered_pki_authority = dict(pki_authority)
    rendered_pki_authority["servers"] = merged_servers
    apply_sync_client_attestation(rendered_pki_authority, config_data)
    rendered = {"pki_authority": rendered_pki_authority}
    nvtrust = read_nvtrust(config_data)
    if nvtrust is not None:
        rendered["nvtrust"] = nvtrust_for_sync_client(nvtrust)
    return rendered


_ATTESTATION_MODES = ("online", "offline")
_OFFLINE_CPU_TYPE = "tdx"
_LOCAL_PCCS_URL = "https://localhost:8081/sgx/certification/v4/"
_PCCS_CA_PATH = "/etc/swarm/pccs-site-ca.pem"
# Same shape as sp-vm-tools normalize_remote_pccs_url: an origin, or a
# certification URL whose suffix must not be appended a second time.
_PCCS_URL_RE = re.compile(r"^(https://[^/]+)(/sgx/certification/v[0-9]+.*)?$")


def normalize_pccs_url(url: str) -> str:
    """Return the certification URL QCNL and attestation-wasm both request."""
    match = _PCCS_URL_RE.fullmatch(url.rstrip("/"))
    if not match:
        raise ValueError(
            "Invalid config: attestation.tdx.pccsUrl must be an https origin "
            "or a .../sgx/certification/vN URL"
        )
    return match.group(1) + "/sgx/certification/v4/"


def apply_sync_client_attestation(rendered_pki_authority: dict, config_data: dict) -> None:
    """Record the mode, and the site URL a joiner's attestation-wasm must use.

    The sync client fetches TDX collateral itself. QCNL does not apply to it,
    so an offline config that only sets attestationMode still calls Intel PCS.
    """
    attestation = read_attestation(config_data)
    rendered_pki_authority["attestationMode"] = attestation["mode"]
    if attestation["mode"] == "offline":
        rendered_pki_authority["pccsUrl"] = attestation["pccsUrl"]
        if "pccsCaPem" in attestation:
            rendered_pki_authority["pccsCaPem"] = attestation["pccsCaPem"]


def read_attestation(config_data: dict) -> dict:
    raw = config_data.get("attestation")
    if raw is None:
        return {"mode": "online"}
    if not isinstance(raw, dict):
        raise ValueError("Invalid config: 'attestation' must be a mapping")

    unknown = sorted(set(raw) - {"mode", "tdx"})
    if unknown:
        raise ValueError(
            "Invalid config: unknown attestation keys: " + ", ".join(unknown)
        )

    mode = raw.get("mode", "online")
    if isinstance(mode, str):
        mode = mode.strip()
    if mode not in _ATTESTATION_MODES:
        raise ValueError(
            "Invalid config: attestation.mode must be 'online' or 'offline'"
        )
    if mode == "online":
        return {"mode": "online"}

    tdx = raw.get("tdx")
    if not isinstance(tdx, dict):
        raise ValueError(
            "Invalid config: attestation.tdx is required when mode is offline"
        )
    unknown_tdx = sorted(set(tdx) - {"pccsUrl", "pccsCaPem"})
    if unknown_tdx:
        raise ValueError(
            "Invalid config: unknown attestation.tdx keys: " + ", ".join(unknown_tdx)
        )

    pccs_url = tdx.get("pccsUrl")
    if isinstance(pccs_url, str):
        pccs_url = pccs_url.strip()
    if not isinstance(pccs_url, str):
        raise ValueError(
            "Invalid config: attestation.tdx.pccsUrl must be an https URL"
        )
    pccs_url = normalize_pccs_url(pccs_url)

    if "pccsCaPem" not in tdx:
        return {"mode": "offline", "pccsUrl": pccs_url}
    pccs_ca = tdx.get("pccsCaPem")
    if isinstance(pccs_ca, str):
        pccs_ca = pccs_ca.strip()
    if not isinstance(pccs_ca, str) or "BEGIN CERTIFICATE" not in pccs_ca:
        raise ValueError(
            "Invalid config: attestation.tdx.pccsCaPem must be a PEM certificate"
        )
    if not pccs_ca.endswith("\n"):
        pccs_ca += "\n"

    return {"mode": "offline", "pccsUrl": pccs_url, "pccsCaPem": pccs_ca}


def render_qcnl(pccs_url: str, use_secure_cert: bool) -> str:
    payload = {
        "pccs_url": pccs_url,
        "use_secure_cert": use_secure_cert,
        "pccs_api_version": "3.1",
        "retry_times": 6,
        "retry_delay": 10,
        "pck_cache_expire_hours": 168,
        "verify_collateral_cache_expire_hours": 168,
    }
    return json.dumps(payload, indent=2) + "\n"


def detect_cpu_type(cpu_type_path: Path = Path(SWARM_CPU_TYPE_FILE)) -> str:
    cpu_type_path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "/usr/bin/pki-cert-generator",
            "get-attestation-type",
            "--output",
            str(cpu_type_path),
        ],
        check=True,
    )
    cpu_type = read_first_line(cpu_type_path)
    if cpu_type is None:
        raise ValueError(f"CPU type file is missing or empty: {cpu_type_path}")
    return cpu_type


def enforce_offline_platform(cpu_type_path: Path = Path(SWARM_CPU_TYPE_FILE)) -> None:
    cpu_type = detect_cpu_type(cpu_type_path)
    if cpu_type != _OFFLINE_CPU_TYPE:
        raise ValueError(
            f"Offline attestation admits only {_OFFLINE_CPU_TYPE}, detected '{cpu_type}'"
        )


def apply_tdx_collateral(
    config_data: dict,
    qcnl_path: Path,
    ca_path: Path,
    mode_path: Path,
) -> str:
    attestation = read_attestation(config_data)
    mode_path.parent.mkdir(parents=True, exist_ok=True)
    qcnl_path.parent.mkdir(parents=True, exist_ok=True)
    # Mode first: a crash while rewriting QCNL must not leave "online" next to
    # a site URL, which would start the in-guest PCCS.
    mode_path.write_text(attestation["mode"] + "\n", encoding="utf-8")
    if attestation["mode"] == "online":
        qcnl_path.write_text(
            render_qcnl(_LOCAL_PCCS_URL, False),
            encoding="utf-8",
        )
        if ca_path.exists():
            ca_path.unlink()
    else:
        qcnl_path.write_text(
            render_qcnl(attestation["pccsUrl"], True),
            encoding="utf-8",
        )
        if "pccsCaPem" in attestation:
            ca_path.parent.mkdir(parents=True, exist_ok=True)
            ca_path.write_text(attestation["pccsCaPem"], encoding="utf-8")
        else:
            ca_path.unlink(missing_ok=True)
    return attestation["mode"]


def run_get_vm_mode(config_path: Path, output_path: Path) -> int:
    if not config_path.exists():
        log("ERROR", f"Config file does not exist: {config_path}")
        return 255

    try:
        config_data = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
        if not isinstance(config_data, dict):
            raise ValueError("Invalid config: root must be a mapping")

        vm_mode = detect_swarm_pki_state(config_data)
        # Fail here, before pki-cert-init and pki-authority-sync, on a bad section.
        read_nvtrust(config_data)
        attestation = read_attestation(config_data)
        if attestation["mode"] == "offline":
            enforce_offline_platform()
        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(f"{vm_mode}\n", encoding="utf-8")
        log("INFO", f"Detected vm-mode '{vm_mode}' and saved to {output_path}")

        try:
            refresh_maa_endpoint()
        except Exception as error:
            log("WARN", f"Failed to refresh MAA endpoint: {error}")

        return 0
    except SeedRuleUndecided as undecided:
        # Nothing is written to `output_path`, so pki-cert-init and
        # pki-authority-sync both stay condition-skipped and no half-made
        # decision reaches them. pki-vm-mode.service retries this attempt in
        # RestartSec=30; the quiet window completes across those attempts.
        log(
            "INFO",
            f"vm-mode is not decided yet: {undecided.verdict.reason}. "
            "pki-vm-mode.service retries this attempt",
        )
        return SEED_RULE_UNDECIDED_EXIT_CODE
    except Exception as error:
        log("ERROR", f"Failed to detect vm-mode from /sp/swarm/config.yaml: {error}")
        return 255


def run_configure(template_path: Path, output_path: Path, mode: str = VM_MODE_INIT):
    if not template_path.exists():
        log("ERROR", f"Template file does not exist: {template_path}")
        return 1

    try:
        if mode == VM_MODE_RESTORE:
            require_restored_swarm_key()
        else:
            generate_swarm_key()
        log("INFO", f"Loading template from {template_path}")
        template_data = yaml.safe_load(template_path.read_text(encoding="utf-8"))
        if not isinstance(template_data, dict):
            raise ValueError("Invalid template: root must be a mapping")

        validate_cert_lifetimes(template_data)
        log("INFO", "Certificate lifetimes are consistent with their issuers")

        network_type = detect_network_type()
        log("INFO", f"Detected networkType={network_type}")

        swarm_config_path = Path("/sp/swarm/config.yaml")
        nvtrust = None
        swarm_config = {}
        network_id = None
        if swarm_config_path.exists():
            swarm_config = load_swarm_config(swarm_config_path)
            nvtrust = read_nvtrust(swarm_config)
            pki_authority = swarm_config.get("pki_authority") or {}
            if not isinstance(pki_authority, dict):
                raise ValueError("Invalid config: 'pki_authority' must be a mapping")
            network_id = read_network_id(
                pki_authority,
                # A self-assembly seed cannot create a usable root without it.
                required=read_ca_discovery(pki_authority) is not None,
            )
        log("INFO", f"NVIDIA verifier={nvtrust['verifier'] if nvtrust else 'nras'}")
        log("INFO", f"Root networkID={network_id or '<not declared>'}")

        rendered_data = patch_template(
            template_data, network_type, nvtrust, network_id
        )

        attestation = read_attestation(swarm_config)
        if attestation["mode"] == "offline":
            rendered_data["tdx"] = {
                k: v for k, v in attestation.items() if k != "mode"
            }

        if mode == VM_MODE_RESTORE:
            # Last, so the import entries carry none of the fields patch_template
            # just set on the roots: on a restore the network type and the
            # network ID are read back off the restored root itself, which is the
            # only answer that cannot contradict what every other node verifies.
            rendered_data = restore_template(rendered_data)
            log(
                "INFO",
                "Rendered a restore config: the chain is imported from disk and "
                "only this node's certificate is issued",
            )

        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(
            dump_yaml(rendered_data),
            encoding="utf-8",
        )

        log("INFO", f"Rendered config saved to {output_path}")
        return 0
    except Exception as error:
        log("ERROR", f"Failed to render cert-gen config: {error}")
        return 1


def run_validate_template(template_path: Path) -> int:
    """Check the template's lifetime hierarchy without touching the host.

    `run_configure` runs the same check at bootstrap. Exposing it as its own command is
    what lets CI reject a template that would only fail once a cloud is already booting.
    """
    if not template_path.exists():
        log("ERROR", f"Template file does not exist: {template_path}")
        return 1

    try:
        template_data = yaml.safe_load(template_path.read_text(encoding="utf-8"))
        if not isinstance(template_data, dict):
            raise ValueError("Invalid template: root must be a mapping")

        validate_cert_lifetimes(template_data)
        log("INFO", f"Certificate lifetimes in {template_path} are consistent with their issuers")
        return 0
    except Exception as error:
        log("ERROR", f"Template validation failed: {error}")
        return 1


def run_configure_sync_client(config_path: Path, output_path: Path) -> int:
    if not config_path.exists():
        log("ERROR", f"Config file does not exist: {config_path}")
        return 1

    try:
        log("INFO", f"Loading swarm config from {config_path}")
        config_data = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
        rendered_data = build_sync_client_pki_authority(config_data)

        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(
            dump_yaml(rendered_data),
            encoding="utf-8",
        )

        log("INFO", f"Rendered sync-client config saved to {output_path}")
        return 0
    except Exception as error:
        log("ERROR", f"Failed to render sync-client config: {error}")
        return 1


def run_swarm_db_join_addresses(
    config_path: Path, vm_mode_path: Path = Path(SWARM_VM_MODE_FILE)
) -> int:
    """Print the memberlist bootstrap list as a JSON array on stdout.

    stdout rather than an `--output` file, unlike every other subcommand here:
    the one caller is generate-swarm-db-config.sh, which needs the value in a
    shell variable to splice into the config it renders. log() writes to stderr,
    so stdout carries the JSON and nothing else.
    """
    if not config_path.exists():
        log("ERROR", f"Config file does not exist: {config_path}")
        return 1

    try:
        config_data = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
        # Read only where it is needed: a legacy config must keep rendering on
        # an image whose vm-mode file this subcommand never had to look at.
        pki_authority = ensure_mapping(
            config_data.get("pki_authority") or {}, "pki_authority"
        )
        vm_mode = (
            read_vm_mode(vm_mode_path)
            if read_ca_discovery(pki_authority) is not None
            else None
        )
        join_addresses = build_swarm_db_join_addresses(config_data, vm_mode)
        print(json.dumps(join_addresses))
        return 0
    except Exception as error:
        log("ERROR", f"Failed to render swarm-db join addresses: {error}")
        return 1


def run_restore_config(config_path: Path) -> int:
    """Print the validated `restore` section as JSON on stdout.

    stdout rather than an `--output` file, for the same reason
    `swarm-db-join-addresses` uses it: the one caller is a shell script that
    needs the value in a variable. log() writes to stderr, so stdout carries the
    JSON and nothing else.

    This is also the only validation of the restore section that runs before
    anything is fetched: swarm-restore.sh reads it first and fails the unit on a
    non-zero exit, so a malformed section costs a console block rather than a
    half-finished restore.
    """
    if not config_path.exists():
        log("ERROR", f"Config file does not exist: {config_path}")
        return 1

    try:
        config_data = load_swarm_config(config_path)
        restore = read_restore(config_data)
        if restore is None:
            raise ValueError(
                f"{config_path} carries no 'restore' section; this node is not "
                "configured to restore a swarm"
            )
        if not restore["enabled"]:
            raise ValueError(
                f"{config_path} has 'restore.enabled' unset or false; this node is "
                "not configured to restore a swarm"
            )
        print(json.dumps(restore, sort_keys=True))
        return 0
    except Exception as error:
        log("ERROR", f"Failed to read the restore configuration: {error}")
        return 1


def run_apply_tdx_collateral(
    config_path: Path,
    qcnl_path: Path,
    ca_path: Path,
    mode_path: Path,
) -> int:
    if not config_path.exists():
        log("ERROR", f"Config file does not exist: {config_path}")
        return 1
    try:
        config_data = load_swarm_config(config_path)
        # Reject a non-tdx platform before QCNL or the site CA is written.
        if read_attestation(config_data)["mode"] == "offline":
            enforce_offline_platform()
        mode = apply_tdx_collateral(config_data, qcnl_path, ca_path, mode_path)
        log("INFO", f"TDX collateral mode '{mode}' written to {qcnl_path}")
        return 0
    except Exception as error:
        log("ERROR", f"Failed to apply TDX collateral: {error}")
        return 1


def generate_swarm_key(swarm_key_path: Path = Path(SWARM_KEY_FILE)) -> None:
    """Generate a 32-byte swarm key once and reuse it on subsequent runs."""

    if swarm_key_path.exists():
        log("INFO", f"Swarm key file already exists at {swarm_key_path}, skipping generation")
        return

    log("INFO", "Generating new 32-byte swarm key")
    swarm_key = secrets.token_hex(32)

    try:
        if not swarm_key_path.parent.exists():
            swarm_key_path.parent.mkdir(parents=True, exist_ok=True)
            log("INFO", f"Created directory {swarm_key_path.parent}")

        with open(swarm_key_path, "w", encoding="utf-8") as file:
            file.write(swarm_key)

        swarm_key_path.chmod(0o600)

        log("INFO", f"Swarm key generated and saved to {swarm_key_path}")
    except Exception as error:
        error_msg = f"Failed to save swarm key: {error}"
        log("ERROR", error_msg)
        raise Exception(error_msg) from error

def main():
    parser = argparse.ArgumentParser(description="PKI configuration helper")
    subparsers = parser.add_subparsers(dest="command", required=True)

    configure_parser = subparsers.add_parser(
        "configure",
        help="Patch cert-gen template and render final config",
    )
    configure_parser.add_argument("--template", required=True, help="Path to cert-gen config template")
    configure_parser.add_argument("--output", required=True, help="Path to rendered cert-gen config")
    configure_parser.add_argument(
        "--mode",
        choices=(VM_MODE_INIT, VM_MODE_RESTORE),
        default=VM_MODE_INIT,
        help=(
            f"'{VM_MODE_INIT}' renders the chain-generation config; "
            f"'{VM_MODE_RESTORE}' renders a config that imports the restored chain "
            "from disk and issues only this node's certificate (default: "
            f"{VM_MODE_INIT})"
        ),
    )

    validate_template_parser = subparsers.add_parser(
        "validate-template",
        help="Check that no certificate in the cert-gen template outlives its signer",
    )
    validate_template_parser.add_argument(
        "--template",
        required=True,
        help="Path to cert-gen config template",
    )

    configure_sync_client_parser = subparsers.add_parser(
        "configure-sync-client",
        help="Render PKI sync-client swarm-env config",
    )
    configure_sync_client_parser.add_argument(
        "--config",
        default="/sp/swarm/config.yaml",
        help="Path to swarm config (default: /sp/swarm/config.yaml)",
    )
    configure_sync_client_parser.add_argument(
        "--output",
        required=True,
        help="Path to rendered sync-client config",
    )

    swarm_db_join_addresses_parser = subparsers.add_parser(
        "swarm-db-join-addresses",
        help="Print this node's memberlist join addresses as JSON on stdout",
    )
    swarm_db_join_addresses_parser.add_argument(
        "--config",
        default="/sp/swarm/config.yaml",
        help="Path to swarm config (default: /sp/swarm/config.yaml)",
    )
    swarm_db_join_addresses_parser.add_argument(
        "--vm-mode-file",
        default=SWARM_VM_MODE_FILE,
        help=f"Path to the vm-mode written by pki-vm-mode.service (default: {SWARM_VM_MODE_FILE})",
    )

    get_vm_mode_parser = subparsers.add_parser(
        "get-vm-mode",
        help="Detect vm-mode (init/normal) from /sp/swarm/config.yaml and save to file",
    )
    get_vm_mode_parser.add_argument(
        "--config",
        default="/sp/swarm/config.yaml",
        help="Path to swarm config (default: /sp/swarm/config.yaml)",
    )
    get_vm_mode_parser.add_argument(
        "--output",
        required=True,
        help="Path to output vm-mode file",
    )

    restore_config_parser = subparsers.add_parser(
        "restore-config",
        help="Validate the 'restore' section and print it as JSON on stdout",
    )
    restore_config_parser.add_argument(
        "--config",
        default="/sp/swarm/config.yaml",
        help="Path to swarm config (default: /sp/swarm/config.yaml)",
    )

    collateral_parser = subparsers.add_parser(
        "apply-tdx-collateral",
        help="Point QCNL at the local PCCS or the configured site PCCS",
    )
    collateral_parser.add_argument(
        "--config",
        default="/sp/swarm/config.yaml",
        help="Path to swarm config (default: /sp/swarm/config.yaml)",
    )
    collateral_parser.add_argument(
        "--qcnl",
        default="/etc/sgx_default_qcnl.conf",
        help="QCNL config to write",
    )
    collateral_parser.add_argument(
        "--ca",
        default=_PCCS_CA_PATH,
        help="Site PCCS CA certificate path",
    )
    collateral_parser.add_argument(
        "--mode-out",
        default="/etc/swarm/tdx-collateral-mode",
        help="File that receives online or offline",
    )

    args = parser.parse_args()

    if args.command == "configure":
        return run_configure(Path(args.template), Path(args.output), args.mode)

    if args.command == "validate-template":
        return run_validate_template(Path(args.template))

    if args.command == "configure-sync-client":
        return run_configure_sync_client(Path(args.config), Path(args.output))

    if args.command == "swarm-db-join-addresses":
        return run_swarm_db_join_addresses(
            Path(args.config), Path(args.vm_mode_file)
        )

    if args.command == "get-vm-mode":
        return run_get_vm_mode(Path(args.config), Path(args.output))

    if args.command == "restore-config":
        return run_restore_config(Path(args.config))

    if args.command == "apply-tdx-collateral":
        return run_apply_tdx_collateral(
            Path(args.config),
            Path(args.qcnl),
            Path(args.ca),
            Path(args.mode_out),
        )

    log("ERROR", f"Unsupported command: {args.command}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
