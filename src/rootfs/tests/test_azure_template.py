#!/usr/bin/env python3
"""The committed one-click Azure template, checked without Azure.

`scripts/azure/template/mainTemplate.json` is the artefact the Deploy to Azure
button and the Marketplace offer consume, and it is the only thing that writes
a one-click node's `/sp/swarm/config.yaml`. Two classes of mistake in it are
expensive and invisible:

  - a config in the wrong shape. The self-assembly branch of
    `pki_configure_helper.py` accepts one shape and rejects anything carrying
    the orchestrator's fields as well (docs/09-self-assembly.md D1), and a node
    whose `advertise_addr` is missing lists ITSELF in its own gossip peers and
    PKI servers - so it forms a swarm of one while its PKI chain assembles
    normally, which is exactly SUP-988 and is not visible from outside the VM;
  - a redeploy that re-mints the cluster identity. A fresh `bootstrap_before`
    re-opens the window in which the seed may create a second Swarm, and two
    separately-created Swarms differ in both the PKI root and the memberlist
    key, so they can never reconcile (D3, "Why a fork is unrecoverable here").

Both are properties of the template's text, so they are checked here rather
than discovered on an Azure bring-up. The config is rendered by evaluating the
committed JSON (arm_expressions.py) and then handed to the real helper, so what
is asserted is what a node would actually read.

Run with: python3 -m unittest discover -s src/rootfs/tests -p 'test_*.py'
"""

import base64
import importlib.util
import json
import re
import unittest
from datetime import datetime
from pathlib import Path

import yaml

TESTS_DIR = Path(__file__).resolve().parent
REPOSITORY_ROOT = TESTS_DIR.parents[2]
TEMPLATE_DIR = REPOSITORY_ROOT / "scripts" / "azure" / "template"
HELPER_PATH = (
    REPOSITORY_ROOT
    / "src"
    / "rootfs"
    / "files"
    / "configs"
    / "pki-service"
    / "scripts"
    / "pki_configure_helper.py"
)

GOSSIP_PORT = 7946
PKI_PORT = 9443

# The ports the guest firewall accepts from anywhere
# (src/rootfs/files/configs/usr/local/bin/hardening-vm.sh). The NSG has to allow
# the same set and nothing more - and never SSH, which a release image closes.
EXPECTED_TCP_PORTS = {"53", "80", "443", "7946", "9180", "9443"}
EXPECTED_UDP_PORTS = {"53", "7946", "51820"}

# Keys a self-assembly config must not carry. The first four are the
# orchestrator's surface, which the gate rejects rather than reconciles; the
# rest are Super Protocol credentials that must never reach a customer.
FORBIDDEN_SWARM_DB_KEYS = ("join_addresses", "bootstrap")
FORBIDDEN_PKI_KEYS = ("caBundle", "servers")
FORBIDDEN_TOP_LEVEL_KEYS = (
    "github",
    "powerdns_api_url",
    "powerdns_api_key",
)


def _load_module(name, path):
    """Import by absolute path: the suites run under `python3 -I`, which keeps
    the script's own directory off sys.path on purpose."""
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


arm = _load_module("arm_expressions", TESTS_DIR / "arm_expressions.py")
helper = _load_module("pki_configure_helper", HELPER_PATH)


def _resolve_variables(template, parameters):
    """Every `variables` entry of one template, including its `copy` loops."""
    raw = dict(template.get("variables") or {})
    copies = raw.pop("copy", [])
    resolved = {}

    pending = dict(raw)
    last_error = None
    for _ in range(len(pending) + 1):
        for name, expression in list(pending.items()):
            try:
                resolved[name] = arm.evaluate(expression, parameters, resolved)
            except arm.ArmError as error:  # depends on a variable not resolved yet
                last_error = error
                continue
            pending.pop(name)
        if not pending:
            break
    if pending:
        raise AssertionError(f"cannot resolve variables {sorted(pending)}: {last_error}")

    pending_copies = {entry["name"]: entry for entry in copies}
    for _ in range(len(pending_copies) + 1):
        for name, entry in list(pending_copies.items()):
            try:
                count = arm.evaluate(entry["count"], parameters, resolved)
                resolved[name] = [
                    arm.evaluate(entry["input"], parameters, resolved, copy_index={name: index})
                    for index in range(count)
                ]
            except arm.ArmError as error:
                last_error = error
                continue
            pending_copies.pop(name)
        if not pending_copies:
            break
    if pending_copies:
        raise AssertionError(f"cannot resolve copy variables {sorted(pending_copies)}: {last_error}")
    return resolved


class AzureTemplateTestCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.main_template = json.loads((TEMPLATE_DIR / "mainTemplate.json").read_text())
        cls.create_ui = json.loads((TEMPLATE_DIR / "createUiDefinition.json").read_text())
        cls.main_bicep = (TEMPLATE_DIR / "main.bicep").read_text()
        cls.nodes_bicep = (TEMPLATE_DIR / "nodes.bicep").read_text()

    # -- helpers ----------------------------------------------------------

    def resources_of(self, template, resource_type):
        return [r for r in template["resources"] if r["type"] == resource_type]

    def one_resource(self, template, resource_type):
        found = self.resources_of(template, resource_type)
        self.assertEqual(len(found), 1, f"expected exactly one {resource_type}, got {len(found)}")
        return found[0]

    @property
    def nested_template(self):
        nested = self.one_resource(self.main_template, "Microsoft.Resources/deployments")
        return nested["properties"]["template"]

    def render_node_configs(self, node_count=3, **overrides):
        """The `/sp/swarm/config.yaml` of every node, as the template writes it."""
        addresses = [f"20.0.0.{index + 1}" for index in range(node_count)]
        parameters = {
            "location": "eastus",
            "nodeNames": [f"swarm-node-{index + 1}" for index in range(node_count)],
            "nodeNicIds": [f"/nic/{index}" for index in range(node_count)],
            "nodeAddresses": addresses,
            "nodeZones": [str((index % 2) + 1) for index in range(node_count)],
            "useZones": True,
            "vmSize": "Standard_DC8as_v5",
            "imageId": "/subscriptions/s/resourceGroups/g/providers/Microsoft.Compute/galleries/gal/images/sp-vm-release/versions/517.0.0",
            "stateDiskSizeGb": 300,
            "servicesVersion": "v0.0.0-storage-tariffs-xn-r5",
            "networkId": "30efc648-a949-5d24-afd3-4ddef460611b",
            "globalId": "1713ee1378f959c2",
            "bootstrapBefore": "2026-12-05T03:34:20Z",
            "baseDomain": "example.com",
            "swarmDomain": "app.1713ee1378f959c2.example.com",
            "pkiDomain": "ca.1713ee1378f959c2.example.com",
        }
        parameters.update(overrides)
        variables = _resolve_variables(self.nested_template, parameters)

        configs = []
        for index in range(node_count):
            descriptor = json.loads(base64.b64decode(variables["userDataDescriptors"][index]))
            inline = descriptor["provider_config"]["inline"]
            self.assertEqual(
                list(inline),
                ["swarm/config.yaml"],
                "userData must carry exactly the one config file, at the path provider-config.sh installs",
            )
            text = base64.b64decode(inline["swarm/config.yaml"]).decode()
            configs.append((text, yaml.safe_load(text)))
        return parameters, configs

    # -- the rendered config ---------------------------------------------

    def test_rendered_config_is_the_self_assembly_shape(self):
        parameters, configs = self.render_node_configs()
        addresses = parameters["nodeAddresses"]

        for index, (text, config) in enumerate(configs):
            with self.subTest(node=index):
                self.assertEqual(
                    config["pki_authority"]["caDiscovery"],
                    "peers",
                    "the gate is what diverts detect_swarm_pki_state; without it the node takes the orchestrator path",
                )
                self.assertEqual(config["pki_authority"]["networkID"], parameters["networkId"])
                self.assertEqual(config["swarm_db"]["node_name"], parameters["nodeNames"][index])
                self.assertEqual(
                    config["swarm_db"]["advertise_addr"],
                    addresses[index],
                    "advertise_addr has to be rendered for every node, or the node keeps itself in its own peer lists (SUP-988)",
                )
                self.assertEqual(
                    config["swarm_db"]["peers"],
                    [f"{address}:{GOSSIP_PORT}" for address in addresses],
                    "peers is the whole deployment including this node (D1)",
                )
                self.assertIn(
                    f"{addresses[index]}:{GOSSIP_PORT}",
                    config["swarm_db"]["peers"],
                    "a node's own advertise_addr must appear in peers, or self-exclusion cannot drop it",
                )
                self.assertEqual(config["swarm_db"]["bootstrap_before"], parameters["bootstrapBefore"])
                self.assertEqual(config["global_id"], parameters["globalId"])
                self.assertEqual(config["base_domain"], parameters["baseDomain"])
                self.assertEqual(config["swarm_domain"], parameters["swarmDomain"])
                self.assertEqual(config["pki_domain"], parameters["pkiDomain"])
                # The YAML has to come through the JSON-in-base64-in-base64 trip
                # with its block structure intact; a flattened peers list is a
                # node that gossips with nobody.
                self.assertIn(f'    - "{addresses[index]}:{GOSSIP_PORT}"', text)

    def test_exactly_one_node_is_the_seed(self):
        for node_count in (3, 4, 9):
            with self.subTest(nodeCount=node_count):
                _, configs = self.render_node_configs(
                    node_count=node_count,
                    nodeNames=[f"swarm-node-{index + 1}" for index in range(node_count)],
                    nodeNicIds=[f"/nic/{index}" for index in range(node_count)],
                    nodeAddresses=[f"20.0.0.{index + 1}" for index in range(node_count)],
                    nodeZones=[str((index % 2) + 1) for index in range(node_count)],
                )
                seeds = [index for index, (_, config) in enumerate(configs) if config["swarm_db"]["seed"]]
                self.assertEqual(
                    seeds,
                    [0],
                    "exactly one node may declare seed: true, and it has to be index 0 - two seeds is a fork at creation time (D3)",
                )
                names = [config["swarm_db"]["node_name"] for _, config in configs]
                self.assertEqual(len(set(names)), node_count, "node names must be unique inside the Swarm")

    def test_rendered_config_carries_no_credential_and_no_second_surface(self):
        _, configs = self.render_node_configs()
        for index, (_, config) in enumerate(configs):
            with self.subTest(node=index):
                self.assertEqual(
                    sorted(config["tags"]),
                    ["services"],
                    "tags.services is the only version a credential-free config carries (D4)",
                )
                for key in FORBIDDEN_SWARM_DB_KEYS:
                    self.assertNotIn(key, config["swarm_db"])
                for key in FORBIDDEN_PKI_KEYS:
                    self.assertNotIn(key, config["pki_authority"])
                for key in FORBIDDEN_TOP_LEVEL_KEYS:
                    self.assertNotIn(key, config)

    def test_bootstrap_before_is_a_deadline_the_helper_accepts(self):
        _, configs = self.render_node_configs()
        for index, (_, config) in enumerate(configs):
            with self.subTest(node=index):
                moment = helper.read_bootstrap_before(config["swarm_db"], required=True)
                self.assertIsNotNone(moment)
                self.assertEqual(
                    moment,
                    datetime.fromisoformat("2026-12-05T03:34:20+00:00"),
                )

    def test_the_helper_derives_every_peer_list_without_the_node_itself(self):
        """The property SUP-988 was: three derivations, none naming this node."""
        parameters, configs = self.render_node_configs()
        addresses = parameters["nodeAddresses"]

        for index, (_, config) in enumerate(configs):
            with self.subTest(node=index):
                others = [address for position, address in enumerate(addresses) if position != index]

                self.assertEqual(helper.read_ca_discovery(config["pki_authority"]), "peers")
                self.assertEqual(
                    helper.build_swarm_db_join_addresses(config, helper.VM_MODE_NORMAL),
                    [f"{address}:{GOSSIP_PORT}" for address in others],
                )
                self.assertEqual(
                    helper.self_assembly_peer_servers(config["swarm_db"]),
                    [f"{address}:{PKI_PORT}" for address in others],
                )

                sync_client = helper.build_sync_client_pki_authority(config)["pki_authority"]
                self.assertEqual(sync_client["caDiscovery"], "peers")
                self.assertEqual(sync_client["servers"], [f"{address}:{PKI_PORT}" for address in others])
                self.assertNotIn(
                    "caBundle",
                    sync_client,
                    "a discovered root is verified by its networkID extension, not by a pinned bundle (D2)",
                )

    def test_the_seed_this_template_declares_bootstraps_against_nothing(self):
        """SUP-984: the config the template writes for its seed, run through the
        real helper in the mode that seed boots in.

        This is the end-to-end form of the deadlock QA found. `seed: true` on
        index 0 means that node resolves `init` on a fresh deployment, and
        swarm-db treats a failed initial join as fatal - so if the derivation
        handed it the other two peers, the one node able to serve a CA would
        exit and restart every 5s while the two that need that CA wait for it.
        An empty list is what makes the cluster able to form at all.
        """
        parameters, configs = self.render_node_configs()
        addresses = parameters["nodeAddresses"]

        for index, (_, config) in enumerate(configs):
            is_seed = config["swarm_db"]["seed"]
            self.assertEqual(is_seed, index == 0)
            with self.subTest(node=index, seed=is_seed):
                if is_seed:
                    self.assertEqual(
                        helper.build_swarm_db_join_addresses(config, helper.VM_MODE_INIT),
                        [],
                        "the seed must bootstrap against nothing on its first boot",
                    )
                # Every node, the seed included, rejoins its peers once the
                # swarm exists - which is what makes the seed's reboot safe.
                others = [a for position, a in enumerate(addresses) if position != index]
                self.assertEqual(
                    helper.build_swarm_db_join_addresses(config, helper.VM_MODE_NORMAL),
                    [f"{address}:{GOSSIP_PORT}" for address in others],
                )

    # -- the template's own shape ----------------------------------------

    def test_identity_parameters_are_declared_and_published(self):
        parameters = self.main_template["parameters"]
        outputs = self.main_template["outputs"]

        self.assertEqual(
            parameters["clusterIdentity"]["allowedValues"],
            ["new", "existing"],
            "the mode has to be stated, so a redeploy cannot default into minting",
        )
        self.assertNotIn(
            "defaultValue",
            parameters["clusterIdentity"],
            "clusterIdentity must have no default: a default is how a redeploy silently mints a new identity",
        )
        for name in ("networkId", "bootstrapBefore", "globalId"):
            with self.subTest(parameter=name):
                self.assertEqual(parameters[name]["defaultValue"], "")
                self.assertIn(name, outputs, "a later deployment can only pass back what this one published")
        self.assertIn("clusterIdentityParameters", outputs)

    def test_the_redeploy_guard_is_on_the_path_of_a_value_the_nodes_use(self):
        """A guard nothing reads is a guard ARM never evaluates."""
        variables = self.main_template["variables"]
        self.assertIn("checkedNetworkId", variables)
        guard = variables["checkedNetworkId"]
        self.assertIn("identityOk", guard)
        # int() of the message is what fails the parameter check, and - unlike
        # json() - quotes its argument back, so the reason reaches the customer.
        self.assertIn("int(variables('identityFailure'))", guard)

        nested = self.one_resource(self.main_template, "Microsoft.Resources/deployments")
        self.assertIn(
            "variables('checkedNetworkId')",
            json.dumps(nested["properties"]["parameters"]),
            "the nodes must take their networkId through the guard, or the guard can be optimised away",
        )
        vnet = self.one_resource(self.main_template, "Microsoft.Network/virtualNetworks")
        self.assertIn("variables('checkedNetworkId')", json.dumps(vnet.get("tags")))

    def test_arm_rejects_an_osd_disk_that_is_not_smaller_than_state(self):
        """ARM has no assert, so an OSD disk as large as state has to fail evaluating a value the nodes use."""
        variables = self.main_template["variables"]
        self.assertIn("checkedDataDiskSizeGb", variables)
        guard = variables["checkedDataDiskSizeGb"]
        self.assertIn("osdDiskOk", guard)
        self.assertIn("int(variables('osdDiskFailure'))", guard)
        nested = self.one_resource(self.main_template, "Microsoft.Resources/deployments")
        self.assertIn(
            "variables('checkedDataDiskSizeGb')",
            json.dumps(nested["properties"]["parameters"]),
            "the nodes must take dataDiskSizeGb through the guard, or the guard can be optimised away",
        )
        self.assertIn("dataDiskSizeGb", variables["osdDiskFailure"])
        self.assertIn("stateDiskSizeGb", variables["osdDiskFailure"])

    def test_the_minted_identity_is_not_random(self):
        variables = self.main_template["variables"]
        self.assertNotIn(
            "newGuid()",
            json.dumps(variables),
            "networkId and globalId are derived from the resource group, so re-minting them re-derives the same values",
        )
        self.assertIn("resourceGroup().id", variables["mintedNetworkId"])
        self.assertIn("resourceGroup().id", variables["mintedGlobalId"])
        # The one value that cannot be derived, and therefore the one a redeploy
        # has to carry back: utcNow() is legal only in a parameter default.
        self.assertIn("utcNow", self.main_template["parameters"]["mintedBootstrapBefore"]["defaultValue"])
        self.assertIn("PT2H", self.main_template["parameters"]["mintedBootstrapBefore"]["defaultValue"])

    def test_nodes_are_spread_across_zones_by_default(self):
        zones = self.main_template["parameters"]["availabilityZones"]["defaultValue"]
        self.assertGreater(len(zones), 1, "the default has to spread the nodes (D3, 'Known limits')")
        public_ip = self.one_resource(self.main_template, "Microsoft.Network/publicIPAddresses")
        self.assertIn("nodeZones", public_ip["zones"])
        vm = self.one_resource(self.nested_template, "Microsoft.Compute/virtualMachines")
        self.assertIn("nodeZones", vm["zones"])

    def test_the_network_allows_exactly_the_guest_firewall_ports(self):
        nsg = self.one_resource(self.main_template, "Microsoft.Network/networkSecurityGroups")
        tcp, udp = set(), set()
        for rule in nsg["properties"]["securityRules"]:
            properties = rule["properties"]
            self.assertEqual(properties["access"], "Allow")
            self.assertEqual(properties["direction"], "Inbound")
            self.assertEqual(properties["sourceAddressPrefix"], "Internet")
            port = properties["destinationPortRange"]
            if properties["protocol"] in ("Tcp", "*"):
                tcp.add(port)
            if properties["protocol"] in ("Udp", "*"):
                udp.add(port)
        self.assertEqual(tcp, EXPECTED_TCP_PORTS)
        self.assertEqual(udp, EXPECTED_UDP_PORTS)
        self.assertNotIn("22", tcp, "a release image closes ssh; the NSG must not advertise it either")

    def test_nodes_have_static_addresses(self):
        public_ip = self.one_resource(self.main_template, "Microsoft.Network/publicIPAddresses")
        self.assertEqual(public_ip["sku"]["name"], "Standard")
        self.assertEqual(
            public_ip["properties"]["publicIPAllocationMethod"],
            "Static",
            "the address is written into the node's own config and into the DNS glue the customer publishes",
        )
        nic = self.one_resource(self.main_template, "Microsoft.Network/networkInterfaces")
        configuration = nic["properties"]["ipConfigurations"][0]["properties"]
        self.assertEqual(configuration["privateIPAllocationMethod"], "Static")

    def test_the_vms_are_confidential_and_specialized(self):
        vm = self.one_resource(self.nested_template, "Microsoft.Compute/virtualMachines")
        properties = vm["properties"]
        self.assertNotIn(
            "osProfile",
            properties,
            "an sp-vm image is specialized: an osProfile would have Azure provision a user into a measured image",
        )
        security = properties["securityProfile"]
        self.assertEqual(security["securityType"], "ConfidentialVM")
        self.assertTrue(security["uefiSettings"]["vTpmEnabled"])
        self.assertFalse(security["uefiSettings"]["secureBootEnabled"])
        self.assertEqual(
            properties["storageProfile"]["osDisk"]["managedDisk"]["securityProfile"]["securityEncryptionType"],
            "VMGuestStateOnly",
        )

    def test_the_state_disk_is_the_tier_the_image_import_was_measured_on(self):
        state_disk_parameter = self.main_template["parameters"]["stateDiskSizeGb"]
        self.assertEqual(state_disk_parameter["defaultValue"], 300)
        self.assertEqual(self.main_template["parameters"]["dataDiskSizeGb"]["defaultValue"], 64)
        self.assertEqual(
            self.main_template["parameters"]["dataDiskSizeGb"]["minValue"],
            1,
            "always-on rook-ceph needs an unused OSD disk; 0 is not a supported one-click mode",
        )
        self.assertEqual(
            state_disk_parameter["minValue"],
            300,
            "300 GB of Premium SSD is a P20, where swarm-images-load took 149-184 s of its 840 s cap; a P10 has a quarter of the IOPS and is unmeasured",
        )
        vm = self.one_resource(self.nested_template, "Microsoft.Compute/virtualMachines")
        parameters = {
            "nodeNames": ["swarm-node-1"],
            "stateDiskSizeGb": 300,
            "dataDiskSizeGb": 64,
        }
        osd_disks = arm.evaluate(
            vm["properties"]["storageProfile"]["dataDisks"],
            parameters,
            copy_index=0,
        )
        self.assertEqual(len(osd_disks), 2)
        self.assertEqual(osd_disks[1]["lun"], 1)
        self.assertEqual(osd_disks[1]["diskSizeGB"], 64)
        self.assertLess(
            osd_disks[1]["diskSizeGB"],
            osd_disks[0]["diskSizeGB"],
            "the OSD disk must stay smaller than the state disk or the guest will LUKS-format it",
        )

    def test_the_image_is_a_pinned_release_build(self):
        image_id = self.main_template["parameters"]["imageId"]["defaultValue"]
        self.assertRegex(
            image_id,
            r"/images/sp-vm-release/versions/\d+\.0\.0$",
            "the pin has to be a release build, whose mrEnclave values the trusted registry enforces",
        )
        self.assertEqual(
            self.main_template["parameters"]["servicesVersion"]["defaultValue"],
            "v0.0.0-storage-tariffs-xn-r5",
            "always-on rook-ceph needs a published bundle whose index.json lists rook-ceph",
        )
        # Routing one id into whichever imageReference property fits is what lets
        # the same template boot a direct, a community and a shared gallery.
        reference = self.nested_template["variables"]["imageReference"]
        for property_name in ("communityGalleryImageId", "sharedGalleryImageId"):
            self.assertIn(property_name, reference)

    def test_the_config_is_inline_and_fetches_nothing(self):
        descriptor = self.nested_template["variables"]["copy"]
        inline = [entry for entry in descriptor if entry["name"] == "userDataDescriptors"]
        self.assertEqual(len(inline), 1)
        expression = inline[0]["input"]
        self.assertIn("'inline'", expression)
        self.assertNotIn(
            "sha256",
            expression,
            "the inline shape carries the bytes, so there is nothing to fetch and no digest to carry",
        )
        self.assertNotIn("Microsoft.Storage", json.dumps(self.main_template["resources"]))

    def test_outputs_carry_what_the_customer_cannot_proceed_without(self):
        outputs = self.main_template["outputs"]
        for name in ("dnsDelegation", "dnsDelegationRecords", "clusterZone", "swarmUiUrl", "nodePublicIpAddresses", "notes"):
            self.assertIn(name, outputs)
        self.assertNotIn(
            "swarm/config.yaml",
            json.dumps(outputs),
            "the config is not an output: deployment outputs are kept by ARM for the life of the resource group",
        )

    # -- the portal form -------------------------------------------------

    def test_the_form_sets_every_parameter_that_has_no_default(self):
        parameters = self.main_template["parameters"]
        ui_outputs = self.create_ui["parameters"]["outputs"]

        required = {
            name for name, body in parameters.items() if "defaultValue" not in body
        }
        self.assertTrue(required, "clusterIdentity and baseDomain are deliberately without a default")
        self.assertTrue(
            required <= set(ui_outputs),
            f"the portal form must supply {sorted(required - set(ui_outputs))}",
        )
        self.assertTrue(
            set(ui_outputs) <= set(parameters),
            f"the form sets parameters the template does not declare: {sorted(set(ui_outputs) - set(parameters))}",
        )

    def test_the_form_offers_only_regions_the_pinned_image_can_boot_in(self):
        location = self.create_ui["parameters"]["config"]["basics"]["location"]
        self.assertTrue(
            location["allowedValues"],
            "a gallery image version boots only where it is replicated, so the region list is not free",
        )

    def test_the_form_asks_for_the_identity_back_only_on_a_redeploy(self):
        steps = {step["name"]: step for step in self.create_ui["parameters"]["steps"]}
        elements = {element["name"]: element for element in steps["identity"]["elements"]}
        self.assertEqual(
            [option["value"] for option in elements["clusterIdentity"]["constraints"]["allowedValues"]],
            ["new", "existing"],
        )
        for name in ("networkId", "bootstrapBefore", "globalId"):
            with self.subTest(element=name):
                self.assertEqual(
                    elements[name]["visible"],
                    "[equals(steps('identity').clusterIdentity, 'existing')]",
                )
                self.assertTrue(elements[name]["constraints"]["required"])

        ui_outputs = self.create_ui["parameters"]["outputs"]
        for name in ("networkId", "bootstrapBefore", "globalId"):
            self.assertIn(
                "equals(steps('identity').clusterIdentity, 'existing')",
                ui_outputs[name],
                "a 'new cluster' run must pass these empty, not whatever was left in a hidden box",
            )

    def test_the_form_mentions_the_confidential_vcpu_quota(self):
        text = json.dumps(self.create_ui)
        self.assertIn("quota", text.lower())
        self.assertIn("DCASv5", text)
        self.assertIn("DCEV6", text)

    # -- the committed JSON against its source ---------------------------

    def test_the_form_and_the_template_pin_the_same_versions(self):
        """The portal form carries its own copy of every default it offers, so a
        pin bumped in one file and not the other ships a button that deploys
        something the template was never checked against. That is the shape of
        the mistake SUP-984's first paid QA run was: a pin out of step with what
        it had to match."""
        parameters = self.main_template["parameters"]
        elements = {
            element["name"]: element
            for step in self.create_ui["parameters"]["steps"]
            for element in step["elements"]
        }
        for name in ("imageId", "servicesVersion"):
            with self.subTest(parameter=name):
                self.assertEqual(
                    elements[name]["defaultValue"],
                    parameters[name]["defaultValue"],
                    f"the form's {name} default is not the template's",
                )
        self.assertEqual(
            int(elements["stateDiskSizeGb"]["defaultValue"]),
            parameters["stateDiskSizeGb"]["defaultValue"],
        )

    def test_the_pinned_image_is_named_in_the_template_docs(self):
        """The guest half of this template is baked into the image, so the pin is
        a dependency a reader has to be able to check. A README that names a
        different build than the template ships is how the pin goes stale
        unnoticed."""
        image_id = self.main_template["parameters"]["imageId"]["defaultValue"]
        version = image_id.rsplit("/", 1)[-1]
        readme = (TEMPLATE_DIR / "README.md").read_text()
        self.assertIn(
            version,
            readme,
            f"scripts/azure/template/README.md does not name the pinned version {version}",
        )
        self.assertIn(
            "The image comes first",
            readme,
            "the README must keep the ordering rule the first paid QA run paid for",
        )

    def test_the_committed_json_matches_the_bicep_sources(self):
        """Not a byte-for-byte check - that is `./build.sh --check`, which needs
        the Bicep compiler. This catches the common half of the same mistake:
        a parameter, an output or a pin edited in Bicep and never recompiled."""
        declared = set(re.findall(r"^param (\w+) ", self.main_bicep, re.MULTILINE))
        self.assertEqual(
            declared,
            set(self.main_template["parameters"]),
            "main.bicep and mainTemplate.json disagree on the parameters - run ./build.sh",
        )
        outputs = set(re.findall(r"^output (\w+) ", self.main_bicep, re.MULTILINE))
        self.assertEqual(
            outputs,
            set(self.main_template["outputs"]),
            "main.bicep and mainTemplate.json disagree on the outputs - run ./build.sh",
        )
        for name in ("imageId", "servicesVersion"):
            with self.subTest(parameter=name):
                self.assertIn(
                    f"'{self.main_template['parameters'][name]['defaultValue']}'",
                    self.main_bicep,
                    f"the {name} pin in mainTemplate.json is not the one in main.bicep - run ./build.sh",
                )
        nodes_parameters = set(re.findall(r"^param (\w+) ", self.nodes_bicep, re.MULTILINE))
        self.assertEqual(nodes_parameters, set(self.nested_template["parameters"]))


if __name__ == "__main__":
    unittest.main()
