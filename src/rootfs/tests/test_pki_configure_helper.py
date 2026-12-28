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
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from datetime import datetime, timedelta, timezone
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
        self.assertEqual(rendered["pki_authority"]["attestationMode"], "online")

    def test_sync_client_keeps_amd_mirror_settings_for_pinned_and_discovered_roots(self):
        settings = {
            "kdsUrl": "https://mirror.example/amd",
            "checkRevocation": True,
            "crlRefreshMinutes": 60,
        }
        for data in (config(**FULL_PEER_INFO), self_assembly_config()):
            data["pki_authority"].update(settings)
            rendered = helper.build_sync_client_pki_authority(data)["pki_authority"]
            self.assertEqual({key: rendered[key] for key in settings}, settings)
            self.assertEqual(rendered["attestationMode"], "online")

    def test_sync_client_records_offline_attestation_mode(self):
        rendered = helper.build_sync_client_pki_authority({
            **config(**FULL_PEER_INFO),
            "attestation": {
                "mode": "offline",
                "tdx": {
                    "pccsUrl": "https://pccs.example/sgx/certification/v4/",
                    "pccsCaPem": CA,
                },
            },
        })
        self.assertEqual(rendered["pki_authority"]["attestationMode"], "offline")
        self.assertEqual(rendered["pki_authority"]["pccsCaPem"].strip(), CA.strip())
        self.assertEqual(
            rendered["pki_authority"]["pccsUrl"],
            "https://pccs.example/sgx/certification/v4/",
        )
        self.assertNotIn("pccsUrl", helper.build_sync_client_pki_authority(config())["pki_authority"])

    def test_sync_client_records_attestation_mode_on_the_discovery_path(self):
        rendered = helper.build_sync_client_pki_authority({
            **self_assembly_config(),
            "attestation": {
                "mode": "offline",
                "tdx": {
                    "pccsUrl": "https://pccs.example/sgx/certification/v4/",
                    "pccsCaPem": CA,
                },
            },
        })
        self.assertEqual(rendered["pki_authority"]["attestationMode"], "offline")
        self.assertEqual(rendered["pki_authority"]["pccsCaPem"].strip(), CA.strip())
        self.assertEqual(
            rendered["pki_authority"]["pccsUrl"],
            "https://pccs.example/sgx/certification/v4/",
        )
        self.assertEqual(rendered["pki_authority"]["caDiscovery"], "peers")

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


CA_PEM = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"


class ReadAttestationTest(unittest.TestCase):
    def test_absent_section_is_online(self):
        self.assertEqual(helper.read_attestation({}), {"mode": "online"})

    def test_online_ignores_tdx(self):
        self.assertEqual(
            helper.read_attestation({"attestation": {"mode": "online", "tdx": {}}}),
            {"mode": "online"},
        )

    def test_offline_accepts_public_tls(self):
        settings = {"mode": "offline", "tdx": {"pccsUrl": "https://pccs.example"}}
        rendered = {}
        helper.apply_sync_client_attestation(rendered, {"attestation": settings})
        self.assertNotIn("pccsCaPem", rendered)
        self.assertEqual(rendered["pccsUrl"], "https://pccs.example/sgx/certification/v4/")

    def test_offline_requires_url_and_valid_optional_ca(self):
        for section in (
            {"mode": "offline"},
            {"mode": "offline", "tdx": {}},
            {"mode": "offline", "tdx": {"pccsUrl": "http://pccs.example/", "pccsCaPem": CA_PEM}},
            {"mode": "offline", "tdx": {"pccsUrl": "https://pccs.example/", "pccsCaPem": "nope"}},
            {"mode": "offline", "tdx": {"pccsUrl": "https://pccs.example/other", "pccsCaPem": CA_PEM}},
        ):
            with self.subTest(section=section):
                with self.assertRaises(ValueError):
                    helper.read_attestation({"attestation": section})

    def test_offline_returns_url_and_pem(self):
        rendered = helper.read_attestation({
            "attestation": {
                "mode": "offline",
                "tdx": {
                    "pccsUrl": " https://pccs.example/sgx/certification/v4/ ",
                    "pccsCaPem": CA_PEM.strip(),
                },
            }
        })
        self.assertEqual(rendered["mode"], "offline")
        self.assertEqual(rendered["pccsUrl"], "https://pccs.example/sgx/certification/v4/")
        self.assertTrue(rendered["pccsCaPem"].endswith("\n"))

    def test_offline_origin_is_stored_as_the_certification_url(self):
        rendered = helper.read_attestation({
            "attestation": {
                "mode": "offline",
                "tdx": {
                    "pccsUrl": "https://pccs.example:8081",
                    "pccsCaPem": CA_PEM,
                },
            }
        })
        self.assertEqual(
            rendered["pccsUrl"],
            "https://pccs.example:8081/sgx/certification/v4/",
        )

    def test_unknown_key_is_rejected(self):
        with self.assertRaises(ValueError):
            helper.read_attestation({"attestation": {"mode": "online", "cache": True}})

    def test_get_vm_mode_rejects_offline_without_url(self):
        data = config(bootstrap=True)
        data["attestation"] = {"mode": "offline"}
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "mode"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            self.assertEqual(helper.run_get_vm_mode(config_path, output_path), 255)
            self.assertFalse(output_path.exists())

    def test_get_vm_mode_rejects_non_tdx_when_offline(self):
        data = config(bootstrap=True)
        data["attestation"] = {
            "mode": "offline",
            "tdx": {"pccsUrl": "https://pccs.example/sgx/certification/v4/", "pccsCaPem": CA_PEM},
        }
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "mode"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            original = helper.detect_cpu_type
            helper.detect_cpu_type = lambda cpu_type_path=None: "tdx-azure"
            try:
                self.assertEqual(helper.run_get_vm_mode(config_path, output_path), 255)
                self.assertFalse(output_path.exists())
            finally:
                helper.detect_cpu_type = original

    def test_get_vm_mode_accepts_tdx_when_offline(self):
        data = config(bootstrap=True)
        data["attestation"] = {
            "mode": "offline",
            "tdx": {"pccsUrl": "https://pccs.example/sgx/certification/v4/", "pccsCaPem": CA_PEM},
        }
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            output_path = Path(tmp) / "mode"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            original = helper.detect_cpu_type
            helper.detect_cpu_type = lambda cpu_type_path=None: "tdx"
            try:
                self.assertEqual(helper.run_get_vm_mode(config_path, output_path), 0)
                self.assertEqual(output_path.read_text(encoding="utf-8").strip(), "init")
            finally:
                helper.detect_cpu_type = original

    def test_apply_writes_local_qcnl_for_online(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            qcnl = root / "qcnl.conf"
            ca = root / "pccs-site.crt"
            ca.write_text(CA_PEM, encoding="utf-8")
            mode = root / "mode"
            self.assertEqual(
                helper.apply_tdx_collateral({}, qcnl, ca, mode),
                "online",
            )
            text = qcnl.read_text(encoding="utf-8")
            self.assertIn("https://localhost:8081/sgx/certification/v4/", text)
            self.assertIn('"use_secure_cert": false', text)
            self.assertFalse(ca.exists())

    def test_apply_writes_site_qcnl_for_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            qcnl = root / "qcnl.conf"
            ca = root / "pccs-site.crt"
            mode = root / "mode"
            helper.apply_tdx_collateral(
                {
                    "attestation": {
                        "mode": "offline",
                        "tdx": {
                            "pccsUrl": "https://pccs.example/sgx/certification/v4/",
                            "pccsCaPem": CA_PEM,
                        },
                    }
                },
                qcnl,
                ca,
                mode,
            )
            text = qcnl.read_text(encoding="utf-8")
            self.assertIn("https://pccs.example/sgx/certification/v4/", text)
            self.assertIn('"use_secure_cert": true', text)
            quoted = "https://pccs.example/sgx/certification/v4/?q=a\"b"
            rendered = helper.render_qcnl(quoted, True)
            self.assertIn(json.dumps(quoted), rendered)
            self.assertEqual(ca.read_text(encoding="utf-8"), CA_PEM)
            self.assertEqual(mode.read_text(encoding="utf-8").strip(), "offline")

    def test_public_pccs_removes_the_previous_site_ca(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ca = root / "site.pem"
            ca.write_text(CA_PEM, encoding="utf-8")
            helper.apply_tdx_collateral(
                {"attestation": {"mode": "offline", "tdx": {"pccsUrl": "https://pccs.example"}}},
                root / "qcnl", ca, root / "mode",
            )
            self.assertFalse(ca.exists())
            self.assertTrue(json.loads((root / "qcnl").read_text())["use_secure_cert"])

    def test_apply_collateral_rejects_non_tdx_before_writing(self):
        data = {
            "attestation": {
                "mode": "offline",
                "tdx": {
                    "pccsUrl": "https://pccs.example/sgx/certification/v4/",
                    "pccsCaPem": CA_PEM,
                },
            }
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config_path = root / "config.yaml"
            config_path.write_text(yaml.dump(data), encoding="utf-8")
            qcnl = root / "qcnl.conf"
            ca = root / "pccs-site.crt"
            mode = root / "mode"
            original = helper.detect_cpu_type
            helper.detect_cpu_type = lambda cpu_type_path=None: "tdx-azure"
            try:
                self.assertEqual(
                    helper.run_apply_tdx_collateral(config_path, qcnl, ca, mode),
                    1,
                )
            finally:
                helper.detect_cpu_type = original
            self.assertFalse(qcnl.exists())
            self.assertFalse(ca.exists())
            self.assertFalse(mode.exists())

    def test_cert_init_does_not_require_pccs_directly(self):
        unit = (SRC / "rootfs/files/configs/pki-service/systemd/pki-cert-init.service").read_text(
            encoding="utf-8"
        )
        self.assertNotIn("pccs.service", unit)
        self.assertIn("tdx-collateral.service", unit)
        self.assertIn(
            "BindReadOnlyPaths=-/etc/swarm/pccs-qpl-bundle.pem:/etc/ssl/certs/ca-certificates.crt",
            unit,
        )

    def test_site_ca_stays_out_of_the_system_store(self):
        self.assertEqual(helper._PCCS_CA_PATH, "/etc/swarm/pccs-site-ca.pem")
        script = (SRC / "rootfs/files/configs/usr/local/bin/tdx-collateral.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("/etc/swarm/pccs-qpl-bundle.pem", script)
        self.assertNotIn("update-ca-certificates\n", script.split("legacy_ca")[0])
        sync = (SRC / "rootfs/files/configs/usr/local/bin/pki-authority-sync.sh").read_text(
            encoding="utf-8"
        )
        self.assertNotIn("NODE_EXTRA_CA_CERTS", sync)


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

    def test_the_seed_rule_is_the_only_thing_that_can_init(self):
        # Every config in this class leaves `swarm_db.seed` out, so condition 1
        # of the seed rule refuses each of them before any probe runs. The rule
        # itself is SeedRulePureFunction and the classes below it.
        self.assertEqual(
            helper.detect_swarm_pki_state(self_assembly_config()), "normal"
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


# --- SUP-982: the seed rule --------------------------------------------------

SEED_NOW = datetime(2026, 12, 2, 15, 0, 0, tzinfo=timezone.utc)
SEED_DEADLINE = "2026-12-02T17:00:00Z"
QUIET = helper.SEED_QUIET_WINDOW_SECONDS


def seed_config(*, seed=True, deadline=SEED_DEADLINE, **kwargs) -> dict:
    extra = dict(kwargs.pop("extra_swarm_db", None) or {})
    if seed is not None:
        extra["seed"] = seed
    if deadline is not None:
        extra["bootstrap_before"] = deadline
    return self_assembly_config(extra_swarm_db=extra, **kwargs)


class SeedRulePureFunction(unittest.TestCase):
    """One case per row of the ADR D3 failure-mode table.

    The rule is a function of (`seed`, now vs. `bootstrap_before`, probe
    results), which is what makes the whole table reachable here instead of
    only on an Azure deployment - the same property `boot_guard_verdict` has on
    the OpenStack side.
    """

    def verdict(
        self,
        *,
        seed=True,
        deadline=SEED_DEADLINE,
        now=SEED_NOW,
        serving=(),
        quiet_since=None,
    ) -> helper.SeedRuleVerdict:
        self.probed = 0

        def probe():
            self.probed += 1
            return list(serving)

        return helper.seed_rule_verdict(
            seed=seed,
            bootstrap_before=(
                None if deadline is None else helper.read_bootstrap_before(
                    {"bootstrap_before": deadline}, required=True
                )
            ),
            now=now,
            probe_serving=probe,
            quiet_since=quiet_since,
        )

    # --- row 1: normal creation ---

    def test_normal_creation_waits_out_the_window_then_creates(self):
        first = self.verdict()
        self.assertIsNone(first.mode)
        self.assertEqual(first.reason_class, helper.SEED_REASON_QUIET_WINDOW)
        self.assertEqual(first.quiet_since, SEED_NOW)

        midway = self.verdict(
            now=SEED_NOW + timedelta(seconds=QUIET - 1), quiet_since=SEED_NOW
        )
        self.assertIsNone(midway.mode)
        self.assertEqual(midway.quiet_since, SEED_NOW)

        completed = self.verdict(
            now=SEED_NOW + timedelta(seconds=QUIET), quiet_since=SEED_NOW
        )
        self.assertEqual(completed.mode, "init")
        self.assertEqual(completed.reason_class, helper.SEED_REASON_MAY_CREATE)

    # --- row 2: seed reboot, peers healthy ---

    def test_seed_reboot_with_a_serving_peer_enrols(self):
        # The whole of SUP-982: this is what promote_bootstrap_config achieves
        # today by rewriting the config, achieved without rewriting anything.
        verdict = self.verdict(serving=("10.0.0.5:9443",))
        self.assertEqual(verdict.mode, "normal")
        self.assertEqual(verdict.reason_class, helper.SEED_REASON_PEER_SERVES_CA)
        self.assertEqual(verdict.serving, ("10.0.0.5:9443",))

    def test_a_serving_peer_discards_a_streak_already_in_progress(self):
        # A peer that comes back one probe before the window closes must reset
        # it, not merely lose this round: a continuous window is the condition.
        verdict = self.verdict(
            now=SEED_NOW + timedelta(seconds=QUIET - 1),
            quiet_since=SEED_NOW,
            serving=("10.0.0.5:9443",),
        )
        self.assertEqual(verdict.mode, "normal")
        self.assertIsNone(verdict.quiet_since)

    # --- row 3: seed reboot, peers unreachable, inside the window ---

    def test_seed_reboot_inside_the_window_with_no_peer_recreates(self):
        # The accepted residual risk of the design (ADR D3, "Residual risks"):
        # if those peers were alive and merely partitioned, this forks. It is
        # mitigated by the window being hours wide, not engineered away.
        verdict = self.verdict(
            now=SEED_NOW + timedelta(seconds=QUIET), quiet_since=SEED_NOW
        )
        self.assertEqual(verdict.mode, "init")

    # --- row 4: seed reboot after the window ---

    def test_seed_reboot_after_the_window_enrols_and_never_probes(self):
        verdict = self.verdict(now=datetime(2026, 12, 2, 17, 0, 1, tzinfo=timezone.utc))
        self.assertEqual(verdict.mode, "normal")
        self.assertEqual(verdict.reason_class, helper.SEED_REASON_WINDOW_CLOSED)
        self.assertEqual(self.probed, 0)

    def test_the_deadline_is_exclusive(self):
        verdict = self.verdict(now=datetime(2026, 12, 2, 17, 0, 0, tzinfo=timezone.utc))
        self.assertEqual(verdict.reason_class, helper.SEED_REASON_WINDOW_CLOSED)

    # --- row 5: partition during creation ---

    def test_a_worker_never_creates_a_swarm_and_never_probes(self):
        # Condition 1 removes the race at creation time entirely: on the far
        # side of a partition a worker sees no CA and still cannot init, so two
        # nodes of one deployment can never both create a swarm.
        for seed in (None, False):
            with self.subTest(seed=seed):
                verdict = self.verdict(seed=seed, deadline=None)
                self.assertEqual(verdict.mode, "normal")
                self.assertEqual(verdict.reason_class, helper.SEED_REASON_NOT_DECLARED)
                self.assertEqual(self.probed, 0)

    # --- rows 6 and 7: full-cluster restart ---

    def test_a_full_restart_after_the_window_leaves_the_cluster_down(self):
        # Identical to today (ADR 0.4): nobody holds the PKI material and
        # nobody may create new material. Down, never forked.
        now = datetime(2026, 12, 3, 9, 0, 0, tzinfo=timezone.utc)
        self.assertEqual(self.verdict(now=now).reason_class, helper.SEED_REASON_WINDOW_CLOSED)
        self.assertEqual(
            self.verdict(seed=False, now=now).reason_class, helper.SEED_REASON_NOT_DECLARED
        )

    def test_a_full_restart_inside_the_window_rebuilds_an_empty_cluster(self):
        # Sized so this can only happen within hours of the deployment, when
        # there is nothing to lose.
        verdict = self.verdict(
            now=SEED_NOW + timedelta(seconds=QUIET), quiet_since=SEED_NOW
        )
        self.assertEqual(verdict.mode, "init")

    # --- the inputs themselves ---

    def test_the_probe_runs_only_once_the_first_two_conditions_pass(self):
        self.verdict()
        self.assertEqual(self.probed, 1)

    def test_a_clock_that_went_backwards_restarts_the_streak(self):
        verdict = self.verdict(
            now=SEED_NOW - timedelta(seconds=60), quiet_since=SEED_NOW
        )
        self.assertIsNone(verdict.mode)
        self.assertEqual(verdict.quiet_since, SEED_NOW - timedelta(seconds=60))

    def test_a_declared_seed_without_a_deadline_is_refused(self):
        with self.assertRaises(ValueError) as caught:
            helper.seed_rule_verdict(
                seed=True,
                bootstrap_before=None,
                now=SEED_NOW,
                probe_serving=lambda: [],
                quiet_since=None,
            )
        self.assertIn("swarm_db.bootstrap_before", str(caught.exception))

    def test_only_the_conditions_that_were_evaluated_are_reported(self):
        self.assertEqual(
            self.verdict(seed=False, deadline=None).conditions,
            {"seed_declared": False},
        )
        self.assertEqual(
            self.verdict(now=datetime(2026, 12, 2, 18, 0, tzinfo=timezone.utc)).conditions,
            {"seed_declared": True, "creation_window_open": False},
        )
        self.assertEqual(
            self.verdict(serving=("10.0.0.5:9443",)).conditions,
            {
                "seed_declared": True,
                "creation_window_open": True,
                "no_peer_serves_ca": False,
            },
        )

    def test_no_reason_names_a_peer_address(self):
        # :9180 serves these records over plain HTTP on a port opened with no
        # source restriction, and pki-authority-sync.json already names the
        # authorities. The addresses stay on the console.
        verdict = self.verdict(serving=("10.0.0.5:9443", "10.0.0.6:9443"))
        self.assertNotIn("10.0.0.", verdict.reason)
        self.assertIn("2 peer(s)", verdict.reason)


class SeedRuleInTheModeDecision(unittest.TestCase):
    """The rule as `detect_swarm_pki_state` reaches it, sentinel and all."""

    def setUp(self):
        self.sentinel = Path(tempfile.mkdtemp()) / "quiet-since"
        self.addCleanup(lambda: shutil.rmtree(self.sentinel.parent, ignore_errors=True))
        self.probed = []

    def detect(self, data, *, now=SEED_NOW, serving=()):
        def probe(servers):
            self.probed.append(list(servers))
            return [server for server in servers if server in serving]

        return helper.detect_swarm_pki_state(
            data, now=now, probe_peers=probe, quiet_since_path=self.sentinel
        )

    def test_a_worker_enrols_without_touching_the_network(self):
        self.assertEqual(self.detect(seed_config(seed=False)), "normal")
        self.assertEqual(self.probed, [])
        self.assertFalse(self.sentinel.exists())

    def test_an_undeclared_seed_enrols(self):
        self.assertEqual(self.detect(seed_config(seed=None)), "normal")

    def test_the_window_accumulates_across_attempts(self):
        data = seed_config()
        for offset in (0, 30, 60):
            with self.subTest(offset=offset):
                with self.assertRaises(helper.SeedRuleUndecided):
                    self.detect(data, now=SEED_NOW + timedelta(seconds=offset))
                self.assertEqual(
                    helper.read_quiet_since(self.sentinel), SEED_NOW
                )
        self.assertEqual(
            self.detect(data, now=SEED_NOW + timedelta(seconds=QUIET)), "init"
        )

    def test_a_peer_answering_mid_window_clears_the_sentinel(self):
        data = seed_config()
        with self.assertRaises(helper.SeedRuleUndecided):
            self.detect(data)
        self.assertTrue(self.sentinel.exists())
        self.assertEqual(
            self.detect(
                data,
                now=SEED_NOW + timedelta(seconds=60),
                serving=("10.0.0.5:9443",),
            ),
            "normal",
        )
        self.assertFalse(self.sentinel.exists())

    def test_the_probed_addresses_are_the_ones_discovery_is_given(self):
        data = seed_config(advertise="10.0.0.4:7946")
        with self.assertRaises(helper.SeedRuleUndecided):
            self.detect(data)
        self.assertEqual(self.probed, [["10.0.0.5:9443", "10.0.0.6:9443"]])
        self.assertEqual(
            self.probed[0],
            helper.build_sync_client_pki_authority(data)["pki_authority"]["servers"],
        )

    def test_a_seed_without_a_deadline_is_a_config_error(self):
        with self.assertRaises(ValueError) as caught:
            self.detect(seed_config(deadline=None))
        self.assertIn("swarm_db.bootstrap_before", str(caught.exception))

    def test_a_worker_without_a_deadline_is_fine(self):
        self.assertEqual(self.detect(seed_config(seed=False, deadline=None)), "normal")

    def test_seed_must_be_a_boolean(self):
        for value in ("true", 1, []):
            with self.subTest(seed=value):
                with self.assertRaises(ValueError) as caught:
                    self.detect(seed_config(seed=value))
                self.assertIn("swarm_db.seed", str(caught.exception))

    def test_an_unusable_sentinel_restarts_the_window(self):
        data = seed_config()
        for content in ("", "   ", "not-a-number", "12 34"):
            with self.subTest(content=content):
                self.sentinel.write_text(content, encoding="utf-8")
                with self.assertRaises(helper.SeedRuleUndecided):
                    self.detect(data)
                self.assertEqual(helper.read_quiet_since(self.sentinel), SEED_NOW)

    def test_an_init_verdict_keeps_the_sentinel_so_a_rerun_agrees(self):
        data = seed_config()
        self.sentinel.write_text(
            f"{int((SEED_NOW - timedelta(seconds=QUIET)).timestamp())}\n",
            encoding="utf-8",
        )
        self.assertEqual(self.detect(data), "init")
        self.assertEqual(self.detect(data), "init")

    def test_a_probe_that_could_not_run_is_not_silence(self):
        def broken(_servers):
            raise OSError("no curl here")

        with self.assertRaises(OSError):
            helper.detect_swarm_pki_state(
                seed_config(),
                now=SEED_NOW,
                probe_peers=broken,
                quiet_since_path=self.sentinel,
            )

    def test_a_blind_attempt_restarts_the_window(self):
        data = seed_config()
        with self.assertRaises(helper.SeedRuleUndecided):
            self.detect(data)
        self.assertEqual(helper.read_quiet_since(self.sentinel), SEED_NOW)

        def broken(_servers):
            raise OSError("no curl here")

        with self.assertRaises(OSError):
            helper.detect_swarm_pki_state(
                data,
                now=SEED_NOW + timedelta(seconds=30),
                probe_peers=broken,
                quiet_since_path=self.sentinel,
            )
        self.assertIsNone(helper.read_quiet_since(self.sentinel))

        # ... so the window that was already running is not credited with the
        # ten minutes nothing was watching.
        with self.assertRaises(helper.SeedRuleUndecided):
            self.detect(data, now=SEED_NOW + timedelta(seconds=QUIET + 60))


class SeedRuleBootstrapBefore(unittest.TestCase):
    def read(self, value, *, required=True):
        return helper.read_bootstrap_before({"bootstrap_before": value}, required=required)

    def test_a_quoted_rfc3339_string(self):
        self.assertEqual(self.read("2026-12-02T17:00:00Z"), SEED_NOW + timedelta(hours=2))

    def test_an_offset_is_normalised_to_utc(self):
        self.assertEqual(self.read("2026-12-02T20:00:00+03:00"), SEED_NOW + timedelta(hours=2))

    def test_surrounding_whitespace_is_tolerated(self):
        self.assertEqual(self.read("  2026-12-02T17:00:00Z "), SEED_NOW + timedelta(hours=2))

    def test_an_unquoted_scalar_arrives_as_a_datetime(self):
        # PyYAML parses an unquoted RFC 3339 scalar itself, converts it to UTC
        # and drops the tzinfo. Read as UTC, which is what it means by it.
        parsed = yaml.safe_load("bootstrap_before: 2026-12-02T20:00:00+03:00\n")
        self.assertIsInstance(parsed["bootstrap_before"], datetime)
        self.assertEqual(
            helper.read_bootstrap_before(parsed, required=True),
            SEED_NOW + timedelta(hours=2),
        )

    def test_absent_is_none_when_not_required(self):
        for value in (None, "", "   "):
            with self.subTest(value=value):
                self.assertIsNone(self.read(value, required=False))

    def test_absent_is_an_error_when_required(self):
        for value in (None, "", "   "):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    self.read(value)

    def test_a_date_without_a_time_is_rejected(self):
        parsed = yaml.safe_load("bootstrap_before: 2026-12-02\n")
        with self.assertRaises(ValueError) as caught:
            helper.read_bootstrap_before(parsed, required=True)
        self.assertIn("must name an instant", str(caught.exception))

    def test_a_non_timestamp_is_rejected(self):
        for value in ("tomorrow", "2026-13-02T00:00:00Z", True, 1764694800, ["now"]):
            with self.subTest(value=value):
                with self.assertRaises(ValueError) as caught:
                    self.read(value)
                self.assertIn("swarm_db.bootstrap_before", str(caught.exception))


class SeedRulePeerProbe(unittest.TestCase):
    """The sensor behind condition 3, against a stub curl.

    Worth its own test because both ways of getting it wrong are silent: a
    probe that always answers "no" lets a seed fork a live cluster, and one that
    always answers "yes" means no cluster is ever created.
    """

    def fake_curl(self, script: str) -> Path:
        directory = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(directory, ignore_errors=True))
        path = directory / "curl"
        path.write_text(f"#!/bin/bash\n{script}\n", encoding="utf-8")
        path.chmod(0o755)
        return path

    def probe(self, script, server="10.0.0.5:9443"):
        curl = self.fake_curl(script)
        with unittest.mock.patch.dict(os.environ, {"SP_CURL": str(curl)}):
            return helper.probe_peer_serves_ca(server)

    def test_a_pem_body_is_a_serving_peer(self):
        self.assertTrue(self.probe(f'echo "{CA.strip()}"'))

    def test_a_refused_connection_is_silence(self):
        self.assertFalse(self.probe("exit 7"))

    def test_an_answer_without_a_certificate_is_not_a_root(self):
        self.assertFalse(self.probe('echo "{\\"error\\":\\"not ready\\"}"'))

    def test_the_request_is_the_one_ca_discovery_makes(self):
        log_file = Path(tempfile.mkdtemp()) / "argv"
        self.addCleanup(lambda: shutil.rmtree(log_file.parent, ignore_errors=True))
        self.probe(f'printf "%s\\n" "$@" > {log_file}; exit 7')
        argv = log_file.read_text(encoding="utf-8").split("\n")
        self.assertIn("https://10.0.0.5:9443/api/v1/pki/certs/ca", argv)
        self.assertIn("--insecure", argv)
        self.assertIn("--fail", argv)

    def test_results_keep_the_order_of_the_peer_list(self):
        curl = self.fake_curl(
            f'case "${{*}}" in *10.0.0.6*|*10.0.0.4*) echo "{CA.strip()}";; *) exit 7;; esac'
        )
        with unittest.mock.patch.dict(os.environ, {"SP_CURL": str(curl)}):
            self.assertEqual(
                helper.probe_peers_serving_ca(
                    ["10.0.0.4:9443", "10.0.0.5:9443", "10.0.0.6:9443"]
                ),
                ["10.0.0.4:9443", "10.0.0.6:9443"],
            )

    def test_an_empty_peer_list_is_silence(self):
        self.assertEqual(helper.probe_peers_serving_ca([]), [])

    def test_a_missing_curl_is_not_silence(self):
        with unittest.mock.patch.dict(os.environ, {"SP_CURL": "/nonexistent/curl"}):
            with self.assertRaises(RuntimeError) as caught:
                helper.probe_peers_serving_ca(["10.0.0.5:9443"])
        self.assertIn("never happened as silence", str(caught.exception))


class SeedRuleHealthRecord(unittest.TestCase):
    """The record an operator reads when a cluster does not assemble.

    Published through the real sp-health-publish, so the record has to satisfy
    its validation rather than this test's idea of it.
    """

    PUBLISHER = SRC / "rootfs/files/configs/usr/local/bin/sp-health-publish"

    def setUp(self):
        self.directory = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(self.directory, ignore_errors=True))
        # /run/sp-health holds records only: the sentinel is scratch state and
        # lives in the publisher's own directory, here as on a real node.
        self.state_dir = self.directory / "sp-health"
        self.state_dir.mkdir()
        self.sentinel = self.directory / "quiet-since"

    def record(self, data, *, now=SEED_NOW, serving=()):
        environment = {
            "SP_HEALTH_PUBLISH": str(self.PUBLISHER),
            "SP_HEALTH_STATE_DIR": str(self.state_dir),
        }
        with unittest.mock.patch.dict(os.environ, environment):
            try:
                mode = helper.detect_swarm_pki_state(
                    data,
                    now=now,
                    probe_peers=lambda servers: list(serving),
                    quiet_since_path=self.sentinel,
                )
            except helper.SeedRuleUndecided:
                mode = None
        path = self.state_dir / f"{helper.SEED_RULE_RECORD}.json"
        return mode, json.loads(path.read_text(encoding="utf-8"))

    def test_the_quiet_window_is_an_attempt_in_progress(self):
        mode, record = self.record(seed_config())
        self.assertIsNone(mode)
        self.assertEqual(record["state"], "attempting")
        self.assertEqual(record["reason_class"], helper.SEED_REASON_QUIET_WINDOW)
        self.assertFalse(record["final"])
        self.assertFalse(record["terminal"])
        # The gate for this unit is pki-vm-mode.json, written by
        # sp-boot-attempt. A second gate record would be counted twice.
        self.assertFalse(record["gate"])
        self.assertEqual(record["unit"], "pki-vm-mode.service")
        self.assertEqual(record["ttl_sec"], helper.SEED_RULE_HEALTH_TTL_SECONDS)

    def test_a_decided_verdict_is_this_publisher_s_last_word(self):
        mode, record = self.record(seed_config(seed=False))
        self.assertEqual(mode, "normal")
        self.assertEqual(record["state"], "ok")
        self.assertTrue(record["final"])
        self.assertEqual(record["reason_class"], helper.SEED_REASON_NOT_DECLARED)
        self.assertEqual(record["seed_declared"], False)
        self.assertNotIn("creation_window_open", record)

    def test_every_refusal_publishes_its_own_class(self):
        for name, kwargs, expected in (
            ("seed not declared", {"seed": False}, helper.SEED_REASON_NOT_DECLARED),
            (
                "window closed",
                {"deadline": "2026-12-02T14:00:00Z"},
                helper.SEED_REASON_WINDOW_CLOSED,
            ),
        ):
            with self.subTest(refusal=name):
                mode, record = self.record(seed_config(**kwargs))
                self.assertEqual(mode, "normal")
                self.assertEqual(record["reason_class"], expected)

    def test_a_serving_peer_is_published_as_a_refusal_without_its_address(self):
        mode, record = self.record(seed_config(), serving=("10.0.0.5:9443",))
        self.assertEqual(mode, "normal")
        self.assertEqual(record["reason_class"], helper.SEED_REASON_PEER_SERVES_CA)
        self.assertEqual(record["no_peer_serves_ca"], False)
        self.assertNotIn("10.0.0.", record["reason"])

    def test_a_sentinel_that_cannot_be_written_says_so(self):
        # The window can then never complete, so without this the node sits in
        # `attempting` for the rest of the deployment's life with nothing on
        # :9180 to explain it.
        # A regular file where the sentinel's parent directory should be, so
        # the mkdir inside persist_quiet_since fails. A read-only directory
        # would not do it: the image build runs these suites as root, and root
        # writes through the mode bits.
        blocker = self.directory / "not-a-directory"
        blocker.write_text("", encoding="utf-8")
        self.sentinel = blocker / "quiet-since"

        mode, record = self.record(seed_config())
        self.assertIsNone(mode)
        self.assertEqual(record["state"], "attempting")
        self.assertEqual(record["reason_class"], helper.SEED_REASON_QUIET_WINDOW)
        self.assertIn("cannot be written", record["reason"])
        # The path is a /run path and not a secret, but the record is served on
        # an unauthenticated port and the log line already names it.
        self.assertNotIn(str(self.sentinel), record["reason"])

    def test_creating_the_swarm_is_published_too(self):
        self.sentinel.write_text(
            f"{int((SEED_NOW - timedelta(seconds=QUIET)).timestamp())}\n",
            encoding="utf-8",
        )
        mode, record = self.record(seed_config())
        self.assertEqual(mode, "init")
        self.assertEqual(record["reason_class"], helper.SEED_REASON_MAY_CREATE)
        self.assertEqual(record["state"], "ok")
        self.assertTrue(record["final"])

    def test_the_legacy_path_publishes_nothing(self):
        # D6: a config without the gate must behave exactly as before, and that
        # includes writing no record a reader did not have yesterday.
        environment = {
            "SP_HEALTH_PUBLISH": str(self.PUBLISHER),
            "SP_HEALTH_STATE_DIR": str(self.state_dir),
        }
        with unittest.mock.patch.dict(os.environ, environment):
            self.assertEqual(helper.detect_swarm_pki_state(config(bootstrap=True)), "init")
            self.assertEqual(
                helper.detect_swarm_pki_state(config(**FULL_PEER_INFO)), "normal"
            )
        self.assertEqual(list(self.state_dir.iterdir()), [])


class SeedRuleGetVmMode(unittest.TestCase):
    """`get-vm-mode` end to end, as pki-vm-mode.service runs it.

    What this adds over the unit tests above is the thing the units cannot
    show: an undecided window writes NO mode file and exits non-zero, so
    pki-cert-init and pki-authority-sync both stay condition-skipped and
    systemd's existing retry loop owns the wait.
    """

    def setUp(self):
        self.directory = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: shutil.rmtree(self.directory, ignore_errors=True))
        self.config_path = self.directory / "config.yaml"
        self.output_path = self.directory / "swarm-vm-mode"
        self.sentinel = self.directory / "quiet-since"

    def run_helper(self, data, *, curl_script="exit 7"):
        self.config_path.write_text(yaml.safe_dump(data), encoding="utf-8")
        curl = self.directory / "curl"
        curl.write_text(f"#!/bin/bash\n{curl_script}\n", encoding="utf-8")
        curl.chmod(0o755)
        return subprocess.run(
            [
                sys.executable, str(HELPER), "get-vm-mode",
                "--config", str(self.config_path),
                "--output", str(self.output_path),
            ],
            capture_output=True,
            text=True,
            env={
                **os.environ,
                "SP_CURL": str(curl),
                "SP_SEED_QUIET_SINCE_FILE": str(self.sentinel),
                "SP_HEALTH_PUBLISH": "/nonexistent/sp-health-publish",
            },
        )

    def test_an_open_quiet_window_writes_no_mode_and_asks_for_a_retry(self):
        result = self.run_helper(seed_config(deadline="2099-01-01T00:00:00Z"))
        self.assertEqual(result.returncode, helper.SEED_RULE_UNDECIDED_EXIT_CODE)
        self.assertFalse(self.output_path.exists())
        self.assertIn("not decided yet", result.stderr)
        self.assertTrue(self.sentinel.exists())

    def test_a_completed_quiet_window_creates_the_swarm(self):
        self.sentinel.parent.mkdir(parents=True, exist_ok=True)
        self.sentinel.write_text(
            f"{int(datetime.now(timezone.utc).timestamp()) - QUIET - 1}\n",
            encoding="utf-8",
        )
        result = self.run_helper(seed_config(deadline="2099-01-01T00:00:00Z"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.output_path.read_text(encoding="utf-8"), "init\n")

    def test_a_peer_serving_a_ca_makes_the_seed_enrol(self):
        result = self.run_helper(
            seed_config(deadline="2099-01-01T00:00:00Z"),
            curl_script=f'echo "{CA.strip()}"',
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.output_path.read_text(encoding="utf-8"), "normal\n")

    def test_a_worker_enrols_immediately(self):
        result = self.run_helper(seed_config(seed=False))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.output_path.read_text(encoding="utf-8"), "normal\n")

    def test_a_malformed_deadline_is_an_error_and_not_a_retry(self):
        result = self.run_helper(seed_config(deadline="whenever"))
        self.assertEqual(result.returncode, 255)
        self.assertFalse(self.output_path.exists())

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
                "attestationMode": "online",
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
                "  - 10.0.0.6:9443\n"
                "  attestationMode: online\n",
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
                "  - 10.0.0.10:9443\n"
                "  attestationMode: online\n",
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


# --- SUP-988: the gossip bootstrap list --------------------------------------
#
# `memberlist.join_addresses` in /etc/swarm-db/config.yaml decides which nodes a
# node's SwarmDB gossips with. A self-assembly config carries no
# `swarm_db.join_addresses` at all, so reading only that field gave every node
# of such a deployment an empty list - each one a swarm of one, with no quorum
# layer to notice and no partition to heal. The renderer
# (generate-swarm-db-config.sh) asks for the list here instead of deciding for
# itself; its own end is test_generate_swarm_db_config.sh.

GENERATOR = SRC / "rootfs/files/configs/usr/local/bin/generate-swarm-db-config.sh"


class SwarmDbJoinAddresses(unittest.TestCase):
    """The self-assembly bootstrap list of a node ENROLLING into the swarm.

    `vm_mode="normal"` throughout: that is the mode of every node that is not
    the seed creating the cluster, and of the seed itself on every boot after
    the first. The seed's own first boot is SeedJoinsNothing below, and it is
    the opposite answer from the same config.
    """

    def joined(self, **kwargs) -> list:
        return helper.build_swarm_db_join_addresses(
            self_assembly_config(**kwargs), helper.VM_MODE_NORMAL
        )

    def test_peers_become_join_addresses_on_the_gossip_port(self):
        self.assertEqual(
            self.joined(),
            ["10.0.0.4:7946", "10.0.0.5:7946", "10.0.0.6:7946"],
        )

    def test_this_node_is_dropped_from_its_own_peer_list(self):
        self.assertEqual(
            self.joined(advertise="10.0.0.5:7946"),
            ["10.0.0.4:7946", "10.0.0.6:7946"],
        )

    def test_the_gossip_port_is_rendered_whatever_port_the_config_names(self):
        # `peers` is one deployment-wide list, and the template that writes it
        # has no reason to prefer either port.
        self.assertEqual(
            self.joined(peers=["10.0.0.4:9443", "10.0.0.5"], advertise="10.0.0.6"),
            ["10.0.0.4:7946", "10.0.0.5:7946"],
        )

    def test_duplicate_peers_are_rendered_once(self):
        self.assertEqual(
            self.joined(peers=["10.0.0.4:7946", "10.0.0.4:9443", "10.0.0.5:7946"]),
            ["10.0.0.4:7946", "10.0.0.5:7946"],
        )

    def test_ipv6_peers_are_bracketed(self):
        self.assertEqual(
            self.joined(
                peers=["[2001:db8::4]:7946", "2001:db8::5"],
                advertise="[2001:db8::5]:9443",
            ),
            ["[2001:db8::4]:7946"],
        )

    def test_a_deployment_of_one_bootstraps_against_nobody(self):
        # The empty list is correct here and only here: the only peer is this
        # node. It is the same empty list a bootstrap node has always rendered.
        self.assertEqual(self.joined(peers=["10.0.0.4:7946"], advertise="10.0.0.4"), [])

    def test_peers_are_required(self):
        # Not "no peers, so no bootstrap list": that is the silent swarm-of-one
        # this issue is about. Same refusal as the mode decision.
        for peers in (None, []):
            with self.subTest(peers=peers):
                with self.assertRaises(ValueError) as caught:
                    self.joined(peers=peers)
                self.assertIn("swarm_db.peers", str(caught.exception))

    def test_a_malformed_gate_is_an_error_not_a_legacy_config(self):
        with self.assertRaises(ValueError) as caught:
            self.joined(discovery="peerz")
        self.assertIn("pki_authority.caDiscovery", str(caught.exception))

    def test_the_gossip_and_pki_lists_name_the_same_nodes(self):
        # The point of deriving both from self_assembly_peer_addresses: a node
        # that gossips with a different set than it enrols against would hold
        # the swarm's PKI and none of its data, or the reverse.
        def hosts(addresses):
            return [helper.extract_host_from_address(a, "x") for a in addresses]

        for kwargs in (
            {},
            {"advertise": "10.0.0.5"},
            {"advertise": "10.0.0.5:7946"},
            {"peers": ["10.0.0.4:9443", "10.0.0.4:7946", "10.0.0.5"]},
            {"peers": ["[2001:db8::4]:7946", "2001:db8::5"], "advertise": "2001:db8::5"},
        ):
            with self.subTest(**kwargs):
                data = self_assembly_config(**kwargs)
                self.assertEqual(
                    hosts(
                        helper.build_swarm_db_join_addresses(
                            data, helper.VM_MODE_NORMAL
                        )
                    ),
                    hosts(helper.self_assembly_peer_servers(data["swarm_db"])),
                )

    def test_the_renderer_binds_the_port_this_module_maps_peers_to(self):
        # A tripwire across the two files: the gossip port is declared here and
        # hard-coded in the generator's memberlist block. If one moves without
        # the other, every self-assembly node bootstraps against a closed port.
        script = GENERATOR.read_text(encoding="utf-8")
        for key in ("bind_port", "advertise_port"):
            with self.subTest(key=key):
                self.assertIn(f"'{key}': {helper.MEMBERLIST_PORT},", script)


class SeedJoinsNothing(unittest.TestCase):
    """SUP-984: the seed of a fresh deployment must bootstrap against NOTHING.

    swarm-db treats a failed initial join as fatal - a non-empty
    `memberlist.join_addresses` whose join fails returns an error and the
    process exits (`swarm-db cluster/cluster.go:336-342`). On a cluster that
    does not exist yet nothing is listening on any peer, and nothing can be:
    the workers cannot start swarm-db until they have the seed's CA, and the
    seed is what serves it. So SUP-988's `peers` minus self, which is right for
    a joiner, deadlocked the seed - swarm-db exited and restarted every 5s,
    `swarm-services.service` went with it (`Requires=swarm-db.service`), the
    PKI authority never stayed up, and `:9443` and `:7946` never opened. From
    outside, three nodes that looked merely slow for 1800s.

    The legacy bootstrap path never hit this because it renders `[]`, which
    swarm-db logs as "Starting as first node in cluster". `init` mode now
    renders the same thing, for the same reason.

    swarm-db's fatal join is deliberately left alone: for a joiner it is the
    only thing between a failed join and a node that becomes its own cluster.
    """

    def test_a_seed_creating_the_swarm_joins_nothing(self):
        self.assertEqual(
            helper.build_swarm_db_join_addresses(
                self_assembly_config(), helper.VM_MODE_INIT
            ),
            [],
        )

    def test_the_same_config_in_normal_mode_joins_its_peers(self):
        # One config, one node, opposite answers: the vm-mode is the only input
        # that differs, which is what makes the seed's reboot safe.
        data = self_assembly_config(advertise="10.0.0.5:7946")
        self.assertEqual(
            helper.build_swarm_db_join_addresses(data, helper.VM_MODE_INIT), []
        )
        self.assertEqual(
            helper.build_swarm_db_join_addresses(data, helper.VM_MODE_NORMAL),
            ["10.0.0.4:7946", "10.0.0.6:7946"],
        )

    def test_init_wins_over_a_peers_list_of_any_shape(self):
        for kwargs in (
            {},
            {"advertise": "10.0.0.5"},
            {"peers": ["10.0.0.4:9443", "10.0.0.5", "10.0.0.6"]},
            {"peers": ["[2001:db8::4]:7946"], "advertise": "2001:db8::4"},
        ):
            with self.subTest(**kwargs):
                self.assertEqual(
                    helper.build_swarm_db_join_addresses(
                        self_assembly_config(**kwargs), helper.VM_MODE_INIT
                    ),
                    [],
                )

    def test_a_missing_or_unexpected_vm_mode_is_refused(self):
        # Neither default is safe, so there is no default: "no peers" on a
        # worker is SUP-988, "peers" on a seed is the deadlock above.
        for vm_mode in (None, "", "INIT", "bootstrap", "normal ", 1):
            with self.subTest(vm_mode=vm_mode):
                with self.assertRaises(ValueError) as caught:
                    helper.build_swarm_db_join_addresses(
                        self_assembly_config(), vm_mode
                    )
                self.assertIn("vm-mode", str(caught.exception))

    def test_the_path_the_detector_writes_is_the_path_the_renderer_reads(self):
        # A tripwire across three files. pki-vm-mode.sh writes the word,
        # generate-swarm-db-config.sh names the file it passes in, and this
        # module holds the reader's default. They are the same path spelled
        # three times: if one moves, every self-assembly node refuses to render
        # its swarm-db config, because the reader is looking at a file nobody
        # writes. Same shape as the gossip-port tripwire above.
        writer = (SRC / "rootfs/files/configs/usr/local/bin/pki-vm-mode.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            f'"${{SP_VM_MODE_OUTPUT:-{helper.SWARM_VM_MODE_FILE}}}"', writer
        )
        self.assertIn(
            f'"${{SP_SWARM_DB_VM_MODE_FILE:-{helper.SWARM_VM_MODE_FILE}}}"',
            GENERATOR.read_text(encoding="utf-8"),
        )

    def test_the_mode_the_detector_writes_is_the_mode_the_renderer_reads(self):
        # A tripwire across the two halves of SUP-984's fix: detect_swarm_pki_state
        # writes one of these words to /etc/swarm/swarm-vm-mode and this renderer
        # reads it back. If one side ever spells it differently, every
        # self-assembly node refuses to render rather than guessing - loud, but
        # only because the words are named in one place.
        self.assertEqual(
            {helper.VM_MODE_INIT, helper.VM_MODE_NORMAL}, {"init", "normal"}
        )
        self.assertEqual(
            helper.detect_swarm_pki_state(config(join=["10.0.0.10:7946"], ca=CA, servers=["10.0.0.10:9443"])),
            helper.VM_MODE_NORMAL,
        )
        self.assertEqual(helper.detect_swarm_pki_state(config()), helper.VM_MODE_INIT)


class VmModeFileIsReadNotRecomputed(unittest.TestCase):
    """read_vm_mode() takes the word pki-vm-mode.service already wrote.

    Not recomputed: detect_swarm_pki_state() probes peers and persists the
    seed's quiet-window timestamp, so a second call could reach a different
    verdict than the one the boot is already acting on.
    """

    def read(self, body: str | None) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "swarm-vm-mode"
            if body is not None:
                path.write_text(body, encoding="utf-8")
            return helper.read_vm_mode(path)

    def test_the_word_is_read_with_its_trailing_newline_stripped(self):
        # run_get_vm_mode writes f"{mode}\n", so the newline is the normal case.
        for body, expected in (
            ("init\n", "init"),
            ("normal\n", "normal"),
            ("init", "init"),
            ("  normal  \n", "normal"),
            ("init\nleftover\n", "init"),
        ):
            with self.subTest(body=body):
                self.assertEqual(self.read(body), expected)

    def test_an_absent_file_names_the_unit_that_should_have_written_it(self):
        with self.assertRaises(ValueError) as caught:
            self.read(None)
        self.assertIn("pki-vm-mode.service", str(caught.exception))

    def test_an_empty_or_unexpected_word_is_refused(self):
        for body in ("", "\n", "nonsense\n", "INIT\n"):
            with self.subTest(body=body):
                with self.assertRaises(ValueError):
                    self.read(body)


class LegacySwarmDbJoinAddressesAreUntouched(unittest.TestCase):
    """The orchestrator path's bootstrap list, as the config carries it.

    Every swarm in use boots from this field, written by cluster.sh,
    spvm_cloud.py or an operator. Nothing here validates, normalises or reorders
    it: whatever those three wrote is what SwarmDB has always gossiped against.
    """

    def test_a_join_config_renders_its_own_addresses_verbatim(self):
        data = config(join=["10.0.0.10:7946", "10.0.0.12:9999", " 10.0.0.13 "], ca=CA)
        data["pki_authority"]["servers"] = ["10.0.0.10:9443"]
        self.assertEqual(
            helper.build_swarm_db_join_addresses(data),
            ["10.0.0.10:7946", "10.0.0.12:9999", " 10.0.0.13 "],
        )

    def test_a_bootstrap_config_renders_an_empty_list(self):
        for data in (config(), {"swarm_db": {"node_name": "node-1"}}, {}):
            with self.subTest(data=data):
                self.assertEqual(helper.build_swarm_db_join_addresses(data), [])

    def test_a_stray_peers_list_is_not_read_without_the_gate(self):
        # Same property as GateAbsenceTable, for the renderer: the new field is
        # unreachable while `caDiscovery` is absent, so a copied Azure config or
        # a half-finished edit cannot redirect a legacy node's gossip.
        data = with_self_assembly_fields(config(join=["10.0.0.10:7946"], ca=CA))
        data["pki_authority"]["servers"] = ["10.0.0.10:9443"]
        self.assertEqual(
            helper.build_swarm_db_join_addresses(data), ["10.0.0.10:7946"]
        )


class SwarmDbJoinAddressesCommand(unittest.TestCase):
    """The subcommand generate-swarm-db-config.sh actually calls."""

    def run_command(self, body: str, vm_mode: str | None = "normal"):
        with tempfile.TemporaryDirectory() as tmp:
            config_path = Path(tmp) / "config.yaml"
            config_path.write_text(body, encoding="utf-8")
            vm_mode_path = Path(tmp) / "swarm-vm-mode"
            if vm_mode is not None:
                vm_mode_path.write_text(f"{vm_mode}\n", encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(HELPER), "swarm-db-join-addresses",
                 "--config", str(config_path),
                 "--vm-mode-file", str(vm_mode_path)],
                capture_output=True, text=True,
            )

    def test_the_list_is_json_on_stdout_and_nothing_else(self):
        result = self.run_command(
            yaml.dump(self_assembly_config(advertise="10.0.0.5"))
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads(result.stdout), ["10.0.0.4:7946", "10.0.0.6:7946"]
        )
        self.assertEqual(result.stdout.count("\n"), 1)

    def test_a_rejected_config_exits_non_zero_with_an_empty_stdout(self):
        # The caller splices stdout into the config it renders, under `set -e`.
        # A non-zero exit keeps swarm-db from starting; printing a fallback here
        # would start it isolated instead.
        result = self.run_command(
            yaml.dump(self_assembly_config(peers=None))
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("swarm_db.peers", result.stderr)

    def test_a_missing_config_is_an_error(self):
        result = subprocess.run(
            [sys.executable, str(HELPER), "swarm-db-join-addresses",
             "--config", "/nonexistent/config.yaml"],
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_a_seed_gets_an_empty_list_through_the_subcommand(self):
        # The whole of SUP-984's fix, as generate-swarm-db-config.sh sees it.
        result = self.run_command(
            yaml.dump(self_assembly_config(advertise="10.0.0.5")), vm_mode="init"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [])

    def test_a_missing_vm_mode_file_stops_the_render(self):
        # The generator splices stdout into the config it renders under `set -e`,
        # so a non-zero exit keeps swarm-db from starting. Printing a fallback
        # would start it isolated (a worker) or deadlocked (a seed) instead.
        result = self.run_command(
            yaml.dump(self_assembly_config()), vm_mode=None
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("pki-vm-mode.service", result.stderr)

    def test_a_legacy_config_renders_without_a_vm_mode_file(self):
        # Most of the fleet has no self-assembly gate, and a render that needed
        # the vm-mode would break every one of those swarms.
        data = config(join=["10.0.0.10:7946"], ca=CA)
        data["pki_authority"]["servers"] = ["10.0.0.10:9443"]
        result = self.run_command(yaml.dump(data), vm_mode=None)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), ["10.0.0.10:7946"])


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

    def test_cert_generator_receives_only_scoped_tdx_settings(self):
        data = self_assembly_config()
        data["attestation"] = {
            "mode": "offline",
            "tdx": {"pccsUrl": "https://pccs.example", "pccsCaPem": CA_PEM},
        }
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self._configure(tmp, data), 0)
            rendered = yaml.safe_load(self.output_path.read_text(encoding="utf-8"))
            self.assertEqual(rendered["tdx"], {
                "pccsUrl": "https://pccs.example/sgx/certification/v4/",
                "pccsCaPem": CA_PEM,
            })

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


# --- SUP-1186: the restore mode ---------------------------------------------
#
# A restore is the one boot where the node has been told that an entire swarm is
# gone and that it is the node bringing it back. Two kinds of mistake are fatal
# and neither is visible without a real power-off, so both are pinned here:
# restoring when the node should have enrolled (a second ring on the same chain),
# and generating when the node should have restored (a second, unrelated swarm
# that no existing node can join).


def restore_section(**overrides):
    section = {
        "enabled": True,
        "swarm_id": "swarm-global-id",
        "store": {"backend": "s3", "bucket": "payloads"},
        "custodians": [
            {"backend": "sp-attested-key-service", "endpoint": "https://ks.example"},
            {"backend": "azure-skr", "key_id": "https://v.managedhsm.azure.net/keys/k"},
        ],
        "threshold": {"k": 2, "n": 3},
    }
    section.update(overrides)
    return {key: value for key, value in section.items() if value is not None}


def restore_config(*, peers=False, bootstrap=True, **overrides):
    config_data = config(bootstrap=bootstrap, **(FULL_PEER_INFO if peers else {}))
    config_data["restore"] = restore_section(**overrides)
    return config_data


class RestoreModeDecision(unittest.TestCase):
    def test_no_peer_info_and_restore_enabled_restores(self):
        self.assertEqual(helper.detect_swarm_pki_state(restore_config()), "restore")

    def test_peer_info_wins_over_the_restore_declaration(self):
        # The same precedence rule that ends the bootstrap role ends the restore
        # role: once this node's config names the swarm it just restored, its
        # next boot enrols. Without this a restored node would unseal the payload
        # again on every reboot and write a second ring's worth of rows.
        self.assertEqual(
            helper.detect_swarm_pki_state(restore_config(peers=True)), "normal"
        )

    def test_restore_disabled_still_creates_a_swarm(self):
        self.assertEqual(
            helper.detect_swarm_pki_state(restore_config(enabled=False)), "init"
        )

    def test_no_restore_section_is_unchanged(self):
        self.assertEqual(helper.detect_swarm_pki_state(config(bootstrap=True)), "init")

    def test_restore_with_bootstrap_refused_is_a_config_error(self):
        with self.assertRaises(ValueError) as error:
            helper.detect_swarm_pki_state(restore_config(bootstrap=False))
        self.assertIn("'swarm_db.bootstrap' is false", str(error.exception))

    def test_restore_without_a_bootstrap_declaration_restores(self):
        # The `init` path warns here, because an undeclared bootstrap on a node
        # that already created a swarm generates a second chain. A restore says
        # in so many words which swarm it is bringing back, so there is nothing
        # to guess and nothing to warn about.
        self.assertEqual(
            helper.detect_swarm_pki_state(restore_config(bootstrap="absent")), "restore"
        )

    def test_restore_cannot_be_combined_with_ca_discovery(self):
        config_data = restore_config(bootstrap="absent")
        config_data["swarm_db"].pop("bootstrap", None)
        config_data["swarm_db"]["peers"] = ["10.0.0.10"]
        config_data["pki_authority"]["caDiscovery"] = "peers"
        config_data["pki_authority"].pop("caBundle", None)
        config_data["pki_authority"].pop("servers", None)
        with self.assertRaises(ValueError) as error:
            helper.detect_swarm_pki_state(config_data)
        self.assertIn("caDiscovery", str(error.exception))


class ReadRestoreSection(unittest.TestCase):
    def test_absent_section_is_none(self):
        self.assertIsNone(helper.read_restore(config(bootstrap=True)))

    def test_defaults(self):
        restore = helper.read_restore(restore_config(threshold=None))
        self.assertEqual(restore["min_version"], 0)
        self.assertEqual(restore["root_fingerprint"], "")
        self.assertIs(restore["allow_new_swarm"], False)
        # Two custodians and no threshold means both of them, which is the only
        # reading that does not quietly weaken the configuration.
        self.assertEqual(restore["threshold"], {"k": 2, "n": 2})

    def test_an_unknown_key_is_rejected(self):
        with self.assertRaises(ValueError) as error:
            helper.read_restore(restore_config(custodian="typo"))
        self.assertIn("'custodian'", str(error.exception))

    def test_enabled_requires_the_fields_that_name_what_to_restore(self):
        for field in ("swarm_id", "store", "custodians"):
            with self.subTest(field=field):
                with self.assertRaises(ValueError) as error:
                    helper.read_restore(restore_config(**{field: None}))
                self.assertIn(f"restore.{field}", str(error.exception))

    def test_a_disabled_section_is_still_type_checked(self):
        with self.assertRaises(ValueError):
            helper.read_restore(
                restore_config(enabled=False, min_version="newest")
            )

    def test_a_disabled_section_may_be_incomplete(self):
        restore = helper.read_restore(
            restore_config(enabled=False, swarm_id=None, store=None, custodians=None)
        )
        self.assertIs(restore["enabled"], False)

    def test_the_global_id_must_name_the_swarm_being_restored(self):
        config_data = restore_config()
        config_data["global_id"] = "a-different-swarm"
        with self.assertRaises(ValueError) as error:
            helper.read_restore(config_data)
        self.assertIn("global_id", str(error.exception))

    def test_a_matching_global_id_is_accepted(self):
        config_data = restore_config()
        config_data["global_id"] = "swarm-global-id"
        self.assertEqual(
            helper.read_restore(config_data)["swarm_id"], "swarm-global-id"
        )

    def test_a_config_without_a_global_id_is_accepted(self):
        # Not every provider config carries one, and the restore does not need
        # it: it is the write 00-initialize-secrets.sh makes from it that has to
        # agree, and a config that makes no claim cannot disagree.
        self.assertIsNotNone(helper.read_restore(restore_config()))

    def test_an_unknown_store_backend_is_rejected(self):
        with self.assertRaises(ValueError) as error:
            helper.read_restore(restore_config(store={"backend": "dropbox"}))
        self.assertIn("restore.store.backend", str(error.exception))

    def test_a_duplicate_custodian_backend_is_rejected(self):
        # Two entries for one backend would both be asked for the same share, so
        # the k-of-n count would overstate how many independent parties have to
        # agree - which is the entire security claim of the scheme.
        with self.assertRaises(ValueError) as error:
            helper.read_restore(
                restore_config(
                    custodians=[{"backend": "azure-skr"}, {"backend": "azure-skr"}]
                )
            )
        self.assertIn("twice", str(error.exception))

    def test_k_cannot_exceed_n(self):
        with self.assertRaises(ValueError) as error:
            helper.read_restore(restore_config(threshold={"k": 3, "n": 2}))
        self.assertIn("cannot exceed", str(error.exception))

    def test_n_cannot_be_smaller_than_the_configured_custodians(self):
        with self.assertRaises(ValueError) as error:
            helper.read_restore(restore_config(threshold={"k": 1, "n": 1}))
        self.assertIn("threshold.n", str(error.exception))

    def test_n_may_exceed_the_configured_custodians(self):
        # An offline Shamir share held by a person is one of the n and is not
        # reachable from a config.
        restore = helper.read_restore(restore_config(threshold={"k": 2, "n": 5}))
        self.assertEqual(restore["threshold"], {"k": 2, "n": 5})

    def test_min_version_must_be_a_non_negative_integer(self):
        for bad in (-1, True, "3", 1.5):
            with self.subTest(value=bad):
                with self.assertRaises(ValueError):
                    helper.read_restore(restore_config(min_version=bad))

    def test_the_root_pin_is_normalised_to_the_verifier_spelling(self):
        # tee-pki compares X509Certificate.fingerprint256, which is
        # colon-separated uppercase hex. An operator copying a fingerprint out of
        # openssl or a browser gets a different spelling of the same bytes, and a
        # pin that silently never matches is worse than no pin.
        digest = "ab" * 32
        expected = ":".join(["AB"] * 32)
        for spelling in (digest, digest.upper(), expected, expected.lower()):
            with self.subTest(spelling=spelling):
                restore = helper.read_restore(restore_config(root_fingerprint=spelling))
                self.assertEqual(restore["root_fingerprint"], expected)

    def test_a_root_pin_that_is_not_a_sha256_digest_is_rejected(self):
        for bad in ("deadbeef", "zz" * 32, "ab" * 31):
            with self.subTest(value=bad):
                with self.assertRaises(ValueError) as error:
                    helper.read_restore(restore_config(root_fingerprint=bad))
                self.assertIn("root_fingerprint", str(error.exception))


class RestoreTemplate(unittest.TestCase):
    """The reduced cert-gen config a restore boot renders.

    Derived from the shipped generation template rather than being a second
    file, so these tests run against the template the image actually ships.
    """

    def setUp(self):
        self.template = yaml.safe_load(TEMPLATE_PATH.read_text(encoding="utf-8"))
        self.rendered = helper.restore_template(copy.deepcopy(self.template))
        self.by_id = {cert["id"]: cert for cert in self.rendered["certificates"]}

    def test_every_ca_is_imported_and_nothing_is_generated(self):
        roles = {
            cert["id"]: cert["certRole"] for cert in self.template["certificates"]
        }
        for cert_id, role in roles.items():
            with self.subTest(cert=cert_id):
                if role == "endentity":
                    self.assertEqual(self.by_id[cert_id]["certRole"], "endentity")
                else:
                    self.assertEqual(self.by_id[cert_id]["certRole"], "existing")

    def test_the_import_path_is_where_the_chain_was_generated_to(self):
        # And therefore where swarm-restore.service writes the restored PEMs and
        # where 00-initialize-secrets.sh reads them from. One value, three
        # readers, taken from the template so it cannot drift.
        for cert in self.template["certificates"]:
            if cert["certRole"] == "endentity":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertEqual(
                    self.by_id[cert["id"]]["importPath"], cert["outputPath"]
                )

    def test_the_signer_graph_is_carried_over(self):
        for cert in self.template["certificates"]:
            if cert["certRole"] != "subroot":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertEqual(self.by_id[cert["id"]]["signer"], cert["signer"])

    def test_an_imported_root_declares_no_signer(self):
        for cert in self.template["certificates"]:
            if cert["certRole"] != "root":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertNotIn("signer", self.by_id[cert["id"]])

    def test_imported_entries_carry_no_generation_parameters(self):
        # certParams, outputPath, ownChallenge, networkType and networkID all
        # describe how a certificate would be MADE. On a restore every one of
        # them is already fixed in the certificate being imported, and a second
        # answer in the config is a second answer that can disagree - which for
        # networkType would mean downgrading a trusted swarm on restore.
        for cert in self.rendered["certificates"]:
            if cert["certRole"] != "existing":
                continue
            with self.subTest(cert=cert["id"]):
                self.assertEqual(
                    set(cert), {"id", "certRole", "certType", "importPath"}
                    if "signer" not in cert
                    else {"id", "certRole", "certType", "importPath", "signer"},
                )

    def test_the_node_certificate_entry_is_passed_through_untouched(self):
        vm = next(c for c in self.template["certificates"] if c["certRole"] == "endentity")
        self.assertEqual(self.by_id[vm["id"]], vm)

    def test_a_template_with_no_end_entity_is_rejected(self):
        template = copy.deepcopy(self.template)
        template["certificates"] = [
            cert for cert in template["certificates"] if cert["certRole"] != "endentity"
        ]
        with self.assertRaises(ValueError) as error:
            helper.restore_template(template)
        self.assertIn("end-entity", str(error.exception))

    def test_a_template_with_no_ca_is_rejected(self):
        template = copy.deepcopy(self.template)
        template["certificates"] = [
            cert for cert in template["certificates"] if cert["certRole"] == "endentity"
        ]
        with self.assertRaises(ValueError) as error:
            helper.restore_template(template)
        self.assertIn("at least one CA", str(error.exception))

    def test_a_ca_without_an_output_path_is_rejected(self):
        template = copy.deepcopy(self.template)
        template["certificates"][0].pop("outputPath")
        with self.assertRaises(ValueError) as error:
            helper.restore_template(template)
        self.assertIn("outputPath", str(error.exception))


class ConfigureInRestoreMode(unittest.TestCase):
    """`configure --mode restore` must never mint a swarm key.

    generate_swarm_key() skips an existing file, so the restored key survives it
    - but the file being ABSENT on a restore boot is not a case to paper over by
    minting one. That key encrypts memberlist gossip: a fresh one here and this
    node's ring runs on a key no other node of the swarm holds, which is the
    exact fork the three-phase ordering exists to prevent.
    """

    def _configure(self, mode: str, *, swarm_key: str | None):
        with tempfile.TemporaryDirectory() as tmp:
            key_path = Path(tmp) / "swarm.key"
            if swarm_key is not None:
                key_path.write_text(swarm_key, encoding="utf-8")
            template_path = Path(tmp) / "template.yaml"
            template_path.write_text(
                TEMPLATE_PATH.read_text(encoding="utf-8"), encoding="utf-8"
            )
            output_path = Path(tmp) / "cert-gen-config.yaml"

            original_detect = helper.detect_network_type
            original_key_file = helper.SWARM_KEY_FILE
            original_generate = helper.generate_swarm_key
            helper.detect_network_type = lambda: "untrusted"
            # require_restored_swarm_key resolves this at call time, so the
            # restore path below runs the real guard. generate_swarm_key still
            # binds the path into its signature, so the init path gets a stand-in
            # that writes where this test can see it - which is the assertion
            # that matters here: whether the generator is reached at all.
            helper.SWARM_KEY_FILE = str(key_path)
            helper.generate_swarm_key = lambda: key_path.write_text(
                "generated", encoding="utf-8"
            )
            try:
                code = helper.run_configure(template_path, output_path, mode)
            finally:
                helper.detect_network_type = original_detect
                helper.SWARM_KEY_FILE = original_key_file
                helper.generate_swarm_key = original_generate

            rendered = (
                yaml.safe_load(output_path.read_text(encoding="utf-8"))
                if output_path.exists()
                else None
            )
            return code, rendered, key_path.exists()

    def test_restore_mode_renders_the_import_template(self):
        code, rendered, _ = self._configure("restore", swarm_key="deadbeef")
        self.assertEqual(code, 0)
        roles = {cert["certRole"] for cert in rendered["certificates"]}
        self.assertEqual(roles, {"existing", "endentity"})

    def test_restore_mode_refuses_when_the_swarm_key_was_not_restored(self):
        code, rendered, key_exists = self._configure("restore", swarm_key=None)
        self.assertEqual(code, 1)
        self.assertIsNone(rendered)
        self.assertFalse(key_exists, "a restore must not mint a swarm key")

    def test_restore_mode_refuses_an_empty_swarm_key(self):
        code, _, _ = self._configure("restore", swarm_key="  \n")
        self.assertEqual(code, 1)

    def test_init_mode_still_generates_the_key_and_the_chain(self):
        code, rendered, key_exists = self._configure("init", swarm_key=None)
        self.assertEqual(code, 0)
        self.assertTrue(key_exists)
        self.assertNotIn(
            "existing", {cert["certRole"] for cert in rendered["certificates"]}
        )


if __name__ == "__main__":
    unittest.main()
