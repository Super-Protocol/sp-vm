#!/usr/bin/env python3
"""Unit tests for pki_configure_helper.py — the script every guest runs at boot.

Two things it decides, both only observable on a real VM and both covered here
instead:

* **The VM mode** (SUP-655). The mode decides whether a boot creates a new PKI
  chain and a new swarm key or enrols into an existing swarm, and nothing the
  `init` path writes survives a reboot. A wrong decision on the node that
  bootstrapped the swarm partitions or forks it.
* **The certificate lifetime hierarchy** (SUP-653). The chain is generated once,
  on the bootstrap node, and nothing renews it, so a certificate configured to
  outlive the certificate that signs it is orphaned before it expires — a fault
  that only surfaces months later, as an evidence bundle that no longer
  verifies.

Run with: python3 -m unittest discover -s src/rootfs/tests -p 'test_*.py'
"""

import copy
import importlib.util
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[2]
HELPER = SRC / "rootfs/files/configs/pki-service/scripts/pki_configure_helper.py"
TEMPLATE_PATH = SRC / "rootfs/files/configs/pki-service/conf/cert-gen-config-template.yaml"
CLUSTER_CONFIG_TOOL = SRC.parent / "scripts/azure/cluster_config.py"

_spec = importlib.util.spec_from_file_location("pki_configure_helper", HELPER)
helper = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(helper)

yaml = helper.yaml

# --- SUP-655: the VM mode decision ------------------------------------------

CA = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"


def config(*, join=None, ca=None, servers=None, bootstrap="absent"):
    swarm_db = {"node_name": "node-1", "join_addresses": join if join is not None else []}
    if bootstrap != "absent":
        swarm_db["bootstrap"] = bootstrap
    return {
        "swarm_db": swarm_db,
        "pki_authority": {
            "networkID": "swarm",
            "caBundle": ca if ca is not None else "",
            "servers": servers if servers is not None else [],
        },
    }


FULL_PEER_INFO = {"join": ["10.0.0.10:7946"], "ca": CA, "servers": ["10.0.0.10:9443"]}


class DetectSwarmPkiState(unittest.TestCase):
    def test_no_peer_info_and_bootstrap_declared_creates_a_swarm(self):
        self.assertEqual(helper.detect_swarm_pki_state(config(bootstrap=True)), "init")

    def test_no_peer_info_and_no_declaration_still_creates_a_swarm(self):
        # Every provider_config written before swarm_db.bootstrap existed has
        # this shape; it must keep bootstrapping.
        self.assertEqual(helper.detect_swarm_pki_state(config()), "init")

    def test_no_peer_info_and_bootstrap_refused_is_an_error(self):
        with self.assertRaises(ValueError) as caught:
            helper.detect_swarm_pki_state(config(bootstrap=False))
        self.assertIn("Refusing to create a swarm", str(caught.exception))

    def test_peer_info_enrols(self):
        self.assertEqual(helper.detect_swarm_pki_state(config(**FULL_PEER_INFO)), "normal")

    def test_peer_info_wins_over_the_bootstrap_declaration(self):
        # This is the reboot of the node that bootstrapped the swarm: its
        # provider_config still says bootstrap, and now also names the swarm it
        # created. It must enrol, not generate a second chain.
        self.assertEqual(
            helper.detect_swarm_pki_state(config(bootstrap=True, **FULL_PEER_INFO)),
            "normal",
        )

    def test_peer_info_with_bootstrap_refused_enrols(self):
        self.assertEqual(
            helper.detect_swarm_pki_state(config(bootstrap=False, **FULL_PEER_INFO)),
            "normal",
        )

    def test_partial_peer_info_is_an_error(self):
        for name, partial in (
            ("join addresses only", {"join": ["10.0.0.10:7946"]}),
            ("ca only", {"ca": CA}),
            ("servers only", {"servers": ["10.0.0.10:9443"]}),
            ("no servers", {"join": ["10.0.0.10:7946"], "ca": CA}),
            ("no ca", {"join": ["10.0.0.10:7946"], "servers": ["10.0.0.10:9443"]}),
        ):
            for bootstrap in (True, False, "absent"):
                with self.subTest(partial=name, bootstrap=bootstrap):
                    with self.assertRaises(ValueError) as caught:
                        helper.detect_swarm_pki_state(config(bootstrap=bootstrap, **partial))
                    self.assertIn("either all empty", str(caught.exception))

    def test_bootstrap_must_be_a_boolean(self):
        with self.assertRaises(ValueError) as caught:
            helper.detect_swarm_pki_state(config(bootstrap="yes"))
        self.assertIn("swarm_db.bootstrap", str(caught.exception))

    def test_a_missing_swarm_db_section_creates_a_swarm(self):
        self.assertEqual(helper.detect_swarm_pki_state({"pki_authority": {}}), "init")

    def test_non_mapping_sections_are_rejected(self):
        with self.assertRaises(ValueError):
            helper.detect_swarm_pki_state({"swarm_db": ["10.0.0.10"]})
        with self.assertRaises(ValueError):
            helper.detect_swarm_pki_state({"pki_authority": ["10.0.0.10"]})


class ReadOptionalBool(unittest.TestCase):
    def test_absent_is_none(self):
        self.assertIsNone(helper.read_optional_bool(None, "swarm_db.bootstrap"))

    def test_booleans_pass_through(self):
        self.assertIs(helper.read_optional_bool(True, "swarm_db.bootstrap"), True)
        self.assertIs(helper.read_optional_bool(False, "swarm_db.bootstrap"), False)

    def test_a_string_is_rejected(self):
        # YAML `bootstrap: "false"` is a non-empty string, and treating it as
        # truthy would create a swarm on a node told not to.
        with self.assertRaises(ValueError):
            helper.read_optional_bool("false", "swarm_db.bootstrap")


# --- SUP-653: the certificate lifetime hierarchy ------------------------------

def _template() -> dict:
    return yaml.safe_load(TEMPLATE_PATH.read_text(encoding="utf-8"))


def _lifetime(template: dict, cert_id: str) -> int:
    for cert in template["certificates"]:
        if cert["id"] == cert_id:
            return cert["certParams"]["lifetimeDays"]
    raise AssertionError(f"no certificate '{cert_id}' in the template")


def _set_lifetime(template: dict, cert_role: str, days: int) -> dict:
    patched = copy.deepcopy(template)
    for cert in patched["certificates"]:
        if cert["certRole"] == cert_role:
            cert["certParams"]["lifetimeDays"] = days
    return patched


class ShippedTemplateTest(unittest.TestCase):
    def test_shipped_template_passes_the_guard(self):
        helper.validate_cert_lifetimes(_template())

    def test_every_subroot_lives_as_long_as_its_root(self):
        template = _template()
        for cert in template["certificates"]:
            if cert["certRole"] != "subroot":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertEqual(
                    cert["certParams"]["lifetimeDays"],
                    _lifetime(template, cert["signer"]),
                    "a subroot shorter than its root reintroduces the SUP-653 cliff",
                )

    def test_the_retired_ninety_day_subroots_are_rejected(self):
        # The pre-SUP-653 template: 3650-day roots, 90-day subroots, a 365-day VM
        # certificate signed by one of them.
        regressed = _set_lifetime(_template(), "subroot", 90)
        with self.assertRaises(ValueError) as caught:
            helper.validate_cert_lifetimes(regressed)
        self.assertIn("must not outlive its issuer", str(caught.exception))


class ValidateCertLifetimesTest(unittest.TestCase):
    def test_accepts_a_subordinate_shorter_than_its_signer(self):
        helper.validate_cert_lifetimes(
            {
                "certificates": [
                    {"id": "root", "certRole": "root", "certParams": {"lifetimeDays": 3650}},
                    {
                        "id": "leaf",
                        "certRole": "endentity",
                        "signer": "root",
                        "certParams": {"lifetimeDays": 365},
                    },
                ]
            }
        )

    def test_accepts_a_subordinate_equal_to_its_signer(self):
        helper.validate_cert_lifetimes(
            {
                "certificates": [
                    {"id": "root", "certRole": "root", "certParams": {"lifetimeDays": 3650}},
                    {
                        "id": "sub",
                        "certRole": "subroot",
                        "signer": "root",
                        "certParams": {"lifetimeDays": 3650},
                    },
                ]
            }
        )

    def test_rejects_a_subordinate_longer_than_its_signer(self):
        with self.assertRaises(ValueError) as caught:
            helper.validate_cert_lifetimes(
                {
                    "certificates": [
                        {"id": "sub", "certRole": "subroot", "signer": "root",
                         "certParams": {"lifetimeDays": 90}},
                        {"id": "root", "certRole": "root",
                         "certParams": {"lifetimeDays": 30}},
                    ]
                }
            )
        self.assertIn("'sub' lives 90 days", str(caught.exception))

    def test_rejects_an_unknown_signer(self):
        with self.assertRaises(ValueError) as caught:
            helper.validate_cert_lifetimes(
                {
                    "certificates": [
                        {"id": "leaf", "certRole": "endentity", "signer": "typo",
                         "certParams": {"lifetimeDays": 1}},
                    ]
                }
            )
        self.assertIn("unknown certificate 'typo'", str(caught.exception))

    def test_rejects_a_duplicate_certificate_id(self):
        with self.assertRaises(ValueError) as caught:
            helper.validate_cert_lifetimes(
                {
                    "certificates": [
                        {"id": "root", "certRole": "root", "certParams": {"lifetimeDays": 10}},
                        {"id": "root", "certRole": "root", "certParams": {"lifetimeDays": 10}},
                    ]
                }
            )
        self.assertIn("duplicate certificate id", str(caught.exception))

    def test_rejects_a_missing_or_non_integer_lifetime(self):
        for lifetime in (None, 0, -1, "3650", 3650.0, True):
            with self.subTest(lifetime=lifetime):
                params = {} if lifetime is None else {"lifetimeDays": lifetime}
                with self.assertRaises(ValueError):
                    helper.validate_cert_lifetimes(
                        {"certificates": [{"id": "root", "certRole": "root", "certParams": params}]}
                    )

    def test_rejects_a_template_without_a_certificates_list(self):
        for template in ({}, {"certificates": {}}, {"certificates": "root"}):
            with self.subTest(template=template):
                with self.assertRaises(ValueError):
                    helper.validate_cert_lifetimes(template)


class RunValidateTemplateTest(unittest.TestCase):
    def test_exit_zero_for_the_shipped_template(self):
        self.assertEqual(helper.run_validate_template(TEMPLATE_PATH), 0)

    def test_exit_one_for_a_template_with_an_orphaned_certificate(self):
        regressed = _set_lifetime(_template(), "subroot", 90)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "cert-gen-config-template.yaml"
            path.write_text(yaml.dump(regressed, sort_keys=False), encoding="utf-8")
            self.assertEqual(helper.run_validate_template(path), 1)

    def test_exit_one_for_a_missing_template(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(helper.run_validate_template(Path(tmp) / "absent.yaml"), 1)


class ReadNvtrustTest(unittest.TestCase):
    def test_absent_section(self):
        self.assertIsNone(helper.read_nvtrust({}))

    def test_proxy_with_urls(self):
        rendered = helper.read_nvtrust({
            "nvtrust": {
                "verifier": " proxy ",
                "rimUrl": " https://rim.example ",
                "ocspUrl": "https://ocsp.example",
                "timeout": 120000,
                "tmp": " /tmp/nvtrust-tmp ",
            }
        })
        self.assertEqual(
            rendered,
            {
                "verifier": "proxy",
                "rimUrl": "https://rim.example",
                "ocspUrl": "https://ocsp.example",
                "timeout": 120000,
                "tmp": "/tmp/nvtrust-tmp",
            },
        )

    def test_local_is_rejected(self):
        with self.assertRaises(ValueError):
            helper.read_nvtrust({"nvtrust": {"verifier": "local"}})

    def test_unknown_key_is_rejected(self):
        with self.assertRaises(ValueError) as caught:
            helper.read_nvtrust({"nvtrust": {"verifier": "nras", "cache": "/tmp"}})
        self.assertIn("unknown nvtrust keys: cache", str(caught.exception))

    def test_timeout_and_tmp_must_be_usable(self):
        for section in (
            {"timeout": 0},
            {"timeout": -1},
            {"timeout": True},
            {"timeout": "120000"},
            {"tmp": "  "},
            {"tmp": 12},
        ):
            with self.subTest(section=section):
                with self.assertRaises(ValueError):
                    helper.read_nvtrust({"nvtrust": section})

    def test_sync_client_keeps_verifier_urls_only(self):
        rendered = helper.build_sync_client_pki_authority({
            **config(**FULL_PEER_INFO),
            "nvtrust": {
                "verifier": "proxy",
                "rimUrl": "https://rim.example",
                "ocspUrl": "https://ocsp.example",
                "timeout": 120000,
                "tmp": "/tmp/nvtrust-tmp",
            },
        })
        self.assertEqual(
            rendered["nvtrust"],
            {
                "verifier": "proxy",
                "rimUrl": "https://rim.example",
                "ocspUrl": "https://ocsp.example",
            },
        )

    def test_get_vm_mode_rejects_malformed_nvtrust_before_writing_the_mode(self):
        data = config(bootstrap=True)
        data["nvtrust"] = {"verifier": "local"}
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "mode"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            self.assertEqual(helper.run_get_vm_mode(config_path, output_path), 255)
            self.assertFalse(output_path.exists())

    def test_get_vm_mode_accepts_nvtrust_settings(self):
        data = config(bootstrap=True)
        data["nvtrust"] = {
            "verifier": " nras ",
            "timeout": 120000,
            "tmp": "/tmp/nvtrust-tmp",
        }
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "mode"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            original = helper.refresh_maa_endpoint
            helper.refresh_maa_endpoint = lambda: None
            try:
                self.assertEqual(helper.run_get_vm_mode(config_path, output_path), 0)
            finally:
                helper.refresh_maa_endpoint = original
            self.assertEqual(output_path.read_text(encoding="utf-8"), "init\n")

    def test_non_string_url_is_rejected(self):
        with self.assertRaises(ValueError):
            helper.read_nvtrust({
                "nvtrust": {
                    "verifier": "proxy",
                    "rimUrl": 12,
                    "ocspUrl": "https://ocsp.example",
                }
            })

    def test_patch_template_passes_the_section_through(self):
        template = {"certificates": [{"certRole": "root"}], "nvtrust": {"timeout": 120000}}
        patched = helper.patch_template(template, "untrusted", {"verifier": "nras"})
        self.assertEqual(patched["nvtrust"], {"verifier": "nras"})
        self.assertEqual(patched["certificates"][0]["networkType"], "untrusted")


# --- SUP-981: the self-assembly gate ----------------------------------------
#
# The compatibility claim of docs/09-self-assembly.md D6 rests on one property:
# `pki_authority.caDiscovery` is the ONLY thing that can divert
# detect_swarm_pki_state, and it exists in no config in use. Everything below
# tests that property from both sides - the new fields never divert the
# decision while the gate is absent, and the gate never coexists with the
# legacy surface.

SELF_ASSEMBLY_PEERS = ["10.0.0.4:7946", "10.0.0.5:7946", "10.0.0.6:7946"]

# Every row of DetectSwarmPkiState above, as data. Each is re-run twice: as the
# config that exists today, and with the three self-assembly fields present but
# the gate absent - the shape a stray template value, a half-finished edit or a
# copied Azure config produces. A row whose outcome moved between the two would
# mean a legacy node's mode can be changed by a field it is not supposed to
# read at all.
GATE_ABSENCE_TABLE = (
    ("no peer info, bootstrap declared", {"bootstrap": True}, "init"),
    ("no peer info, no declaration", {}, "init"),
    ("no peer info, bootstrap refused", {"bootstrap": False}, "Refusing to create a swarm"),
    ("full peer info", FULL_PEER_INFO, "normal"),
    ("full peer info, bootstrap declared", {"bootstrap": True, **FULL_PEER_INFO}, "normal"),
    ("full peer info, bootstrap refused", {"bootstrap": False, **FULL_PEER_INFO}, "normal"),
    ("join addresses only", {"join": ["10.0.0.10:7946"]}, "either all empty"),
    ("ca only", {"ca": CA}, "either all empty"),
    ("servers only", {"servers": ["10.0.0.10:9443"]}, "either all empty"),
    ("no servers", {"join": ["10.0.0.10:7946"], "ca": CA}, "either all empty"),
    ("no ca", {"join": ["10.0.0.10:7946"], "servers": ["10.0.0.10:9443"]}, "either all empty"),
    ("non-boolean bootstrap", {"bootstrap": "yes"}, "swarm_db.bootstrap"),
)


def with_self_assembly_fields(data: dict) -> dict:
    """The new fields, without the gate that makes them mean anything."""
    patched = copy.deepcopy(data)
    patched["swarm_db"]["peers"] = list(SELF_ASSEMBLY_PEERS)
    patched["swarm_db"]["seed"] = True
    patched["swarm_db"]["bootstrap_before"] = "2026-12-02T16:35:00Z"
    return patched


def self_assembly_config(
    *,
    peers=SELF_ASSEMBLY_PEERS,
    discovery="peers",
    network_id="swarm-9f1c0c5e",
    advertise=None,
    extra_swarm_db=None,
    extra_pki=None,
) -> dict:
    swarm_db = {"node_name": "node-1"}
    if peers is not None:
        swarm_db["peers"] = peers
    if advertise is not None:
        swarm_db["advertise_addr"] = advertise
    swarm_db.update(extra_swarm_db or {})
    pki_authority = {}
    if network_id is not None:
        pki_authority["networkID"] = network_id
    if discovery is not None:
        pki_authority["caDiscovery"] = discovery
    pki_authority.update(extra_pki or {})
    return {"swarm_db": swarm_db, "pki_authority": pki_authority}


class GateAbsenceTable(unittest.TestCase):
    def test_every_legacy_row_is_unchanged_by_the_new_fields(self):
        for name, fields, expected in GATE_ABSENCE_TABLE:
            base = config(**fields)
            for variant, data in (
                ("as rendered today", base),
                ("with the new fields and no gate", with_self_assembly_fields(base)),
            ):
                with self.subTest(row=name, variant=variant):
                    if expected in ("init", "normal"):
                        self.assertEqual(helper.detect_swarm_pki_state(data), expected)
                    else:
                        with self.assertRaises(ValueError) as caught:
                            helper.detect_swarm_pki_state(data)
                        self.assertIn(expected, str(caught.exception))

    def test_the_table_mirrors_the_legacy_suite(self):
        # A tripwire on the mirror, not an equivalence proof. The legacy suite
        # has one method per row except test_partial_peer_info_is_an_error,
        # which is five rows in one, and its two structural rows (a missing
        # section, a non-mapping section) have no self-assembly variant to
        # speak of. A row added there without a row here would be a legacy
        # shape nothing proves the gate leaves alone, so both counts have to be
        # updated deliberately.
        legacy_methods = [
            name for name in dir(DetectSwarmPkiState) if name.startswith("test_")
        ]
        self.assertEqual(len(legacy_methods), 10)
        self.assertEqual(len(GATE_ABSENCE_TABLE), 12)


class SelfAssemblyGate(unittest.TestCase):
    def test_the_gate_enrols_and_discovers(self):
        self.assertEqual(
            helper.detect_swarm_pki_state(self_assembly_config()), "normal"
        )

    def test_a_single_peer_is_enough(self):
        self.assertEqual(
            helper.detect_swarm_pki_state(
                self_assembly_config(peers=["10.0.0.4:7946"])
            ),
            "normal",
        )

    def test_the_seed_rule_is_not_in_this_issue(self):
        # SUP-982 is the only thing that may return init on this branch; until
        # it lands, a declared seed still enrols.
        self.assertEqual(
            helper.detect_swarm_pki_state(
                self_assembly_config(extra_swarm_db={"seed": True})
            ),
            "normal",
        )

    def test_peers_are_required(self):
        for peers in (None, []):
            with self.subTest(peers=peers):
                with self.assertRaises(ValueError) as caught:
                    helper.detect_swarm_pki_state(self_assembly_config(peers=peers))
                self.assertIn("swarm_db.peers", str(caught.exception))

    def test_peers_must_be_a_list_of_non_empty_strings(self):
        for peers in ("10.0.0.4:7946", [""], ["  "], [10]):
            with self.subTest(peers=peers):
                with self.assertRaises(ValueError) as caught:
                    helper.detect_swarm_pki_state(self_assembly_config(peers=peers))
                self.assertIn("swarm_db.peers", str(caught.exception))

    def test_the_network_id_is_required(self):
        # With no pinned bundle it is the only thing tying a discovered root to
        # this swarm, so a node without one could not refuse a foreign root.
        for network_id in (None, "", "   "):
            with self.subTest(network_id=network_id):
                with self.assertRaises(ValueError) as caught:
                    helper.detect_swarm_pki_state(
                        self_assembly_config(network_id=network_id)
                    )
                self.assertIn("pki_authority.networkID", str(caught.exception))

    def test_the_gate_names_its_source(self):
        for discovery in ("", "dns", "true", True, 1, ["peers"]):
            with self.subTest(discovery=discovery):
                with self.assertRaises(ValueError) as caught:
                    helper.detect_swarm_pki_state(
                        self_assembly_config(discovery=discovery)
                    )
                self.assertIn("pki_authority.caDiscovery", str(caught.exception))

    def test_a_null_gate_is_an_absent_gate(self):
        data = self_assembly_config(discovery=None)
        data["pki_authority"]["caDiscovery"] = None
        data["swarm_db"]["bootstrap"] = True
        self.assertEqual(helper.detect_swarm_pki_state(data), "init")

    def test_a_surrounding_whitespace_gate_is_accepted(self):
        self.assertEqual(
            helper.detect_swarm_pki_state(self_assembly_config(discovery=" peers ")),
            "normal",
        )

    def test_a_config_carrying_both_surfaces_is_rejected(self):
        for name, swarm_db, pki in (
            ("join addresses", {"join_addresses": ["10.0.0.10:7946"]}, {}),
            ("bootstrap true", {"bootstrap": True}, {}),
            ("bootstrap false", {"bootstrap": False}, {}),
            ("ca bundle", {}, {"caBundle": CA}),
            ("servers", {}, {"servers": ["10.0.0.10:9443"]}),
        ):
            with self.subTest(legacy=name):
                with self.assertRaises(ValueError) as caught:
                    helper.detect_swarm_pki_state(
                        self_assembly_config(extra_swarm_db=swarm_db, extra_pki=pki)
                    )
                message = str(caught.exception)
                self.assertIn("cannot be combined with", message)

    def test_every_legacy_field_is_named_when_several_conflict(self):
        with self.assertRaises(ValueError) as caught:
            helper.detect_swarm_pki_state(
                self_assembly_config(
                    extra_swarm_db={"join_addresses": ["10.0.0.10:7946"], "bootstrap": False},
                    extra_pki={"caBundle": CA, "servers": ["10.0.0.10:9443"]},
                )
            )
        message = str(caught.exception)
        for field in (
            "swarm_db.join_addresses",
            "pki_authority.caBundle",
            "pki_authority.servers",
            "swarm_db.bootstrap",
        ):
            self.assertIn(field, message)

    def test_empty_legacy_fields_do_not_conflict(self):
        # A renderer that writes the keys and leaves them empty means "absent",
        # which is the one shape a mixed config must still accept.
        self.assertEqual(
            helper.detect_swarm_pki_state(
                self_assembly_config(
                    extra_swarm_db={"join_addresses": []},
                    extra_pki={"caBundle": "", "servers": []},
                )
            ),
            "normal",
        )


class SelfAssemblySyncClientConfig(unittest.TestCase):
    def rendered(self, **kwargs) -> dict:
        return helper.build_sync_client_pki_authority(self_assembly_config(**kwargs))

    def test_peers_become_pki_servers_on_the_sync_client_port(self):
        self.assertEqual(
            self.rendered()["pki_authority"],
            {
                "networkID": "swarm-9f1c0c5e",
                "caDiscovery": "peers",
                "servers": [
                    "10.0.0.4:9443",
                    "10.0.0.5:9443",
                    "10.0.0.6:9443",
                ],
            },
        )

    def test_no_ca_bundle_is_rendered(self):
        rendered = self.rendered(extra_pki={"caBundle": ""})["pki_authority"]
        self.assertNotIn("caBundle", rendered)
        self.assertEqual(rendered["caDiscovery"], "peers")

    def test_this_node_is_dropped_from_its_own_peer_list(self):
        self.assertEqual(
            self.rendered(advertise="10.0.0.5")["pki_authority"]["servers"],
            ["10.0.0.4:9443", "10.0.0.6:9443"],
        )

    def test_the_node_is_dropped_whatever_port_the_two_sides_name(self):
        self.assertEqual(
            self.rendered(advertise="10.0.0.5:7946")["pki_authority"]["servers"],
            ["10.0.0.4:9443", "10.0.0.6:9443"],
        )

    def test_an_unknown_own_address_leaves_the_list_whole(self):
        # Harmless by construction: a node that asks itself gets a refused
        # connection, which discovery counts as silence.
        for advertise in (None, "", "   ", "203.0.113.17"):
            with self.subTest(advertise=advertise):
                self.assertEqual(
                    len(self.rendered(advertise=advertise)["pki_authority"]["servers"]),
                    3,
                )

    def test_duplicate_peers_are_rendered_once(self):
        self.assertEqual(
            self.rendered(
                peers=["10.0.0.4:7946", "10.0.0.4:9443", "10.0.0.5:7946"]
            )["pki_authority"]["servers"],
            ["10.0.0.4:9443", "10.0.0.5:9443"],
        )

    def test_ipv6_peers_are_bracketed(self):
        self.assertEqual(
            self.rendered(
                peers=["[2001:db8::4]:7946", "2001:db8::5"],
                advertise="[2001:db8::5]:7946",
            )["pki_authority"]["servers"],
            ["[2001:db8::4]:9443"],
        )

    def test_nvtrust_still_reaches_the_sync_client(self):
        data = self_assembly_config()
        data["nvtrust"] = {"verifier": "proxy", "rimUrl": "https://rim", "ocspUrl": "https://ocsp", "timeout": 1}
        self.assertEqual(
            helper.build_sync_client_pki_authority(data)["nvtrust"],
            {"verifier": "proxy", "rimUrl": "https://rim", "ocspUrl": "https://ocsp"},
        )

    def test_the_rendered_file_is_what_the_sync_client_reads(self):
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "sync-client-config.yaml"
            config_path.write_text(
                yaml.dump(self_assembly_config(advertise="10.0.0.5")), encoding="utf-8"
            )
            self.assertEqual(
                helper.run_configure_sync_client(config_path, output_path), 0
            )
            self.assertEqual(
                output_path.read_text(encoding="utf-8"),
                "pki_authority:\n"
                "  caDiscovery: peers\n"
                "  networkID: swarm-9f1c0c5e\n"
                "  servers:\n"
                "  - 10.0.0.4:9443\n"
                "  - 10.0.0.6:9443\n",
            )


class LegacySyncClientConfigIsByteIdentical(unittest.TestCase):
    """The orchestrator path's rendered sync-client config, byte for byte.

    D6 claims `cluster.sh` is unchanged by construction. This is the claim's
    other half: not just that the mode decision is the same, but that the file
    the sync client actually reads is the same string it was before the gate
    existed. A diff here is a change to every cluster.sh, OpenStack, GCP and
    bare-metal swarm.
    """

    def test_a_join_config_renders_the_same_bytes(self):
        data = config(**FULL_PEER_INFO)
        data["swarm_db"]["advertise_addr"] = "10.0.0.11"
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "sync-client-config.yaml"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            self.assertEqual(
                helper.run_configure_sync_client(config_path, output_path), 0
            )
            self.assertEqual(
                output_path.read_text(encoding="utf-8"),
                "pki_authority:\n"
                "  caBundle: |\n"
                "    -----BEGIN CERTIFICATE-----\n"
                "    MIIB\n"
                "    -----END CERTIFICATE-----\n"
                "  networkID: swarm\n"
                "  servers:\n"
                "  - 10.0.0.10:9443\n",
            )

    def test_the_real_cluster_sh_renderer_produces_that_config(self):
        # Run the orchestrator's own renderer, so the shape above cannot drift
        # away from what cluster.sh writes.
        template = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(template, ignore_errors=True))
        (template / "swarm").mkdir(parents=True)
        (template / "swarm" / "config.yaml").write_text(
            yaml.safe_dump(
                {
                    "swarm_db": {"node_name": "", "advertise_addr": "", "join_addresses": []},
                    "pki_authority": {"networkID": "swarm"},
                }
            ),
            encoding="utf-8",
        )
        ca_file = template / "ca.pem"
        ca_file.write_text(CA.strip(), encoding="utf-8")
        out = template / "rendered"
        subprocess.run(
            [
                sys.executable, str(CLUSTER_CONFIG_TOOL), "render",
                "--template", str(template), "--out", str(out),
                "--node-name", "node-1", "--role", "join",
                "--peer", "10.0.0.10", "--ca", str(ca_file),
            ],
            check=True, capture_output=True, text=True,
        )
        rendered = yaml.safe_load(
            (out / "swarm" / "config.yaml").read_text(encoding="utf-8")
        )

        self.assertNotIn("caDiscovery", rendered["pki_authority"])
        self.assertNotIn("peers", rendered["swarm_db"])
        self.assertEqual(helper.detect_swarm_pki_state(rendered), "normal")
        self.assertEqual(
            helper.build_sync_client_pki_authority(rendered)["pki_authority"]["servers"],
            ["10.0.0.10:9443"],
        )


class RootNetworkIdRendering(unittest.TestCase):
    """The seed's own root must carry the networkID its joiners look for.

    Without it a self-assembly seed creates a root with no extension, and every
    node that discovers that root refuses it - the deployment never assembles,
    and the only symptom is `ca-discovery-root-mismatch` on every joiner.
    """

    def test_every_root_of_the_shipped_template_gets_the_network_id(self):
        patched = helper.patch_template(
            _template(), "trusted", None, "swarm-9f1c0c5e"
        )
        roots = [c for c in patched["certificates"] if c["certRole"] == "root"]
        self.assertEqual(len(roots), 2)
        for cert in roots:
            with self.subTest(cert=cert["id"]):
                self.assertEqual(cert["networkID"], "swarm-9f1c0c5e")

    def test_only_roots_get_it(self):
        # Only the root is the swarm anchor, and only the root is what a
        # discovering node verifies.
        patched = helper.patch_template(
            _template(), "trusted", None, "swarm-9f1c0c5e"
        )
        for cert in patched["certificates"]:
            if cert["certRole"] == "root":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertNotIn("networkID", cert)

    def test_no_declared_network_id_renders_no_extension(self):
        patched = helper.patch_template(_template(), "trusted", None, None)
        for cert in patched["certificates"]:
            with self.subTest(cert=cert["id"]):
                self.assertNotIn("networkID", cert)

    def test_a_template_value_is_never_trusted(self):
        # The rendered root's networkID is what config.yaml says or nothing:
        # a value baked into the image's template would otherwise become the
        # swarm identity of every node built from that image.
        template = _template()
        for cert in template["certificates"]:
            cert["networkID"] = "from-the-template"
        patched = helper.patch_template(template, "trusted", None, None)
        for cert in patched["certificates"]:
            if cert["certRole"] != "root":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertNotIn("networkID", cert)

    def test_the_rendered_value_is_the_trimmed_config_value(self):
        # The verifier trims the extension value it reads back, so an
        # untrimmed one would produce a root no discovering node can match.
        self.assertEqual(
            helper.read_network_id({"networkID": "  swarm-9f1c0c5e \n"}, required=True),
            "swarm-9f1c0c5e",
        )
        patched = helper.patch_template(
            _template(), "trusted", None, "swarm-9f1c0c5e"
        )
        root = next(c for c in patched["certificates"] if c["certRole"] == "root")
        self.assertEqual(root["networkID"], root["networkID"].strip())

    def test_an_untrimmed_rendered_value_is_refused(self):
        with self.assertRaises(ValueError) as caught:
            helper.patch_template(
                {"certificates": [{"id": "root_basic", "certRole": "root", "certParams": {}}]},
                "trusted",
                None,
                " padded ",
            )
        self.assertIn("pki_authority.networkID", str(caught.exception))

    def test_a_non_string_network_id_is_rejected(self):
        for value in (7, True, ["swarm"]):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    helper.read_network_id({"networkID": value}, required=False)

    def test_run_configure_renders_the_declared_network_id(self):
        self.assertEqual(
            self._run_configure(self_assembly_config())["networkID"],
            "swarm-9f1c0c5e",
        )

    def test_run_configure_renders_it_for_the_orchestrator_path_too(self):
        # A pinned-bundle swarm is verified without the extension being looked
        # at, so rendering it costs nothing - and leaves the swarm
        # discoverable later.
        self.assertEqual(
            self._run_configure(config(**FULL_PEER_INFO))["networkID"], "swarm"
        )

    def test_run_configure_without_a_declared_network_id_renders_none(self):
        data = config(bootstrap=True)
        data["pki_authority"].pop("networkID")
        self.assertNotIn("networkID", self._run_configure(data))

    def test_run_configure_refuses_a_gated_config_without_one(self):
        data = self_assembly_config(network_id=None)
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self._configure(tmp, data), 1)

    def _configure(self, tmp: str, swarm_config: dict) -> int:
        swarm_config_path = Path(tmp) / "config.yaml"
        swarm_config_path.write_text(yaml.dump(swarm_config), encoding="utf-8")
        template_path = Path(tmp) / "template.yaml"
        template_path.write_text(TEMPLATE_PATH.read_text(encoding="utf-8"), encoding="utf-8")
        self.output_path = Path(tmp) / "cert-gen-config.yaml"

        original_detect = helper.detect_network_type
        original_generate = helper.generate_swarm_key
        original_path = helper.Path
        helper.detect_network_type = lambda: "trusted"
        helper.generate_swarm_key = lambda *args, **kwargs: None
        # run_configure reads the swarm config from the one absolute path the
        # guest has; point it at this test's copy.
        helper.Path = lambda value=None: (
            swarm_config_path if value == "/sp/swarm/config.yaml" else original_path(value)
        )
        try:
            return helper.run_configure(template_path, self.output_path)
        finally:
            helper.detect_network_type = original_detect
            helper.generate_swarm_key = original_generate
            helper.Path = original_path

    def _run_configure(self, swarm_config: dict) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self._configure(tmp, swarm_config), 0)
            rendered = yaml.safe_load(self.output_path.read_text(encoding="utf-8"))
        return next(c for c in rendered["certificates"] if c["certRole"] == "root")


if __name__ == "__main__":
    unittest.main()
