#!/usr/bin/env python3

import argparse
import concurrent.futures
import ipaddress
import os
import secrets
import statistics
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path

import yaml

SWARM_KEY_FILE = "/etc/swarm/swarm.key"
SWARM_CPU_TYPE_FILE = "/etc/swarm/swarm-cpu-type"
SWARM_NETWORK_TYPE_FILE = "/etc/swarm/swarm-network-type"
SWARM_MAA_ENDPOINT_FILE = "/etc/swarm/swarm-maa-endpoint"
SERVICE_NAME = "pki-configure-helper"
SYNC_CLIENT_PORT = 9443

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


def detect_self_assembly_state(swarm_db: dict, pki_authority: dict) -> str:
    """The vm-mode decision for a self-assembling deployment (SUP-981).

    A node here knows its whole deployment up front - every peer, including
    itself - and no orchestrator will ever hand it a CA, so it discovers the
    trust anchor from its peers instead of being given one. The legacy fields
    cannot appear: see _LEGACY_PEER_FIELDS.

    Returns `normal` for every node in this issue. SUP-982 adds the seed rule,
    which is the only thing that can return `init` on this branch.
    """
    peers = read_string_list(swarm_db.get("peers"), "swarm_db.peers")
    if not peers:
        raise ValueError(
            "Invalid config: 'pki_authority.caDiscovery' is set, so "
            "'swarm_db.peers' must list every node of this deployment, "
            "including this one"
        )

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

    log(
        "INFO",
        f"'pki_authority.caDiscovery: {CA_DISCOVERY_PEERS}' is set with {len(peers)} "
        "peer(s): enrolling in 'normal' mode and discovering the CA from them",
    )
    return "normal"


def detect_swarm_pki_state(config_data: dict) -> str:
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
    ca_discovery = read_ca_discovery(pki_authority)
    if ca_discovery is not None:
        return detect_self_assembly_state(swarm_db, pki_authority)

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
        return "normal"

    if has_join_addresses or has_ca_bundle or has_servers:
        raise ValueError(
            "Inconsistent /sp/swarm/config.yaml: 'swarm_db.join_addresses', "
            "'pki_authority.caBundle' and 'pki_authority.servers' must be either all empty "
            "or all non-empty"
        )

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

    return "init"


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


def normalize_address_for_sync_server(address: str, field_name: str) -> str:
    host = extract_host_from_address(address, field_name)
    try:
        ipaddress.IPv6Address(host)
        return f"[{host}]:{SYNC_CLIENT_PORT}"
    except ValueError:
        return f"{host}:{SYNC_CLIENT_PORT}"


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
    peers = read_string_list(swarm_db.get("peers"), "swarm_db.peers")
    own_address = swarm_db.get("advertise_addr")
    own_host = None
    if has_non_empty_value(own_address, "swarm_db.advertise_addr", str):
        own_host = extract_host_from_address(own_address, "swarm_db.advertise_addr")

    servers = []
    seen_hosts = set()
    for peer in peers:
        host = extract_host_from_address(peer, "swarm_db.peers")
        if host == own_host or host in seen_hosts:
            continue
        seen_hosts.add(host)
        servers.append(normalize_address_for_sync_server(peer, "swarm_db.peers"))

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
    rendered_pki_authority["servers"] = servers
    return rendered_pki_authority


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
    rendered = {"pki_authority": rendered_pki_authority}
    nvtrust = read_nvtrust(config_data)
    if nvtrust is not None:
        rendered["nvtrust"] = nvtrust_for_sync_client(nvtrust)
    return rendered


def run_get_vm_mode(config_path: Path, output_path: Path) -> int:
    if not config_path.exists():
        log("ERROR", f"Config file does not exist: {config_path}")
        return 255

    try:
        config_data = yaml.safe_load(config_path.read_text(encoding="utf-8")) or {}
        if not isinstance(config_data, dict):
            raise ValueError("Invalid config: root must be a mapping")

        vm_mode = detect_swarm_pki_state(config_data)
        # Fail here, before pki-cert-init and pki-authority-sync, on a bad nvtrust section.
        read_nvtrust(config_data)
        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(f"{vm_mode}\n", encoding="utf-8")
        log("INFO", f"Detected vm-mode '{vm_mode}' and saved to {output_path}")

        try:
            refresh_maa_endpoint()
        except Exception as error:
            log("WARN", f"Failed to refresh MAA endpoint: {error}")

        return 0
    except Exception as error:
        log("ERROR", f"Failed to detect vm-mode from /sp/swarm/config.yaml: {error}")
        return 255


def run_configure(template_path: Path, output_path: Path):
    if not template_path.exists():
        log("ERROR", f"Template file does not exist: {template_path}")
        return 1

    try:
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

    args = parser.parse_args()

    if args.command == "configure":
        return run_configure(Path(args.template), Path(args.output))

    if args.command == "validate-template":
        return run_validate_template(Path(args.template))

    if args.command == "configure-sync-client":
        return run_configure_sync_client(Path(args.config), Path(args.output))

    if args.command == "get-vm-mode":
        return run_get_vm_mode(Path(args.config), Path(args.output))

    log("ERROR", f"Unsupported command: {args.command}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
