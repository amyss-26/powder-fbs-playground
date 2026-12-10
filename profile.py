#!/usr/bin/env python

import geni.portal as portal
import geni.rspec.pg as pg
import geni.rspec.igext as ig
import geni.rspec.emulab.pnext as pn
import geni.rspec.emulab as emulab
import geni.rspec.emulab.lanext as lanext
import geni.rspec.emulab.spectrum as spectrum
import geni.rspec.emulab.cotsru as cotsru

# Derived from the vvdn_layer option of the drive-safe/ho-develop profile
# (vvdn-wrapper branch). All documentation for this profile is in the tour
# below; the "What is deployed" section is generated from the constants and
# parameters further down.

tourDescription = """
### Fake base station playground: two OCUDU 5G networks in the RF matrix

Two end-to-end 5G networks that share two COTS UEs through the RF
attenuator matrix:

- **legit**, the legitimate network: Open5GS core (`cn5g-legit`), OCUDU
  CU/DU (`cudu-legit`), VVDN MPRU b48 O-RU (`ru-legit`), and an O-RAN SC
  near-RT RIC (`ric`) running the example KPM monitor xApp.
- **fbs**, the fake base station: a second Open5GS core (`cn5g-fbs`), OCUDU
  CU/DU (`cudu-fbs`) and VVDN MPRU b48 O-RU (`ru-fbs`).
- `ue1` and `ue2`: COTS UEs (Quectel modules) with RF paths to both O-RUs.

The fake network is a clone of the legitimate one: same PLMN (999/99), TAC,
frequency and subscribers. It differs in PCI (2 instead of 1), gNB ID and UE
address pool (10.46.0.0/16 instead of 10.45.0.0/16). The RF paths of the
fake O-RU start at maximum attenuation, so both UEs camp on the legitimate
cell until the attenuation is changed.
"""

tourInstructions = """
#### Getting started

Wait until the Startup column shows Finished for every node. The CU/DU
nodes build DPDK and OCUDU and reboot once along the way. After that:

- `cn5g-legit`, `cn5g-fbs`: Open5GS is running with the subscribers added.
- `cudu-legit`, `cudu-fbs`: OCUDU is built in `/var/tmp/ocudu`, the gNB
  config is in `/var/tmp/etc/ocudu`, PTP is running, and the `ocudu-gnb`
  service is installed but not started.
- `ric`: the RIC containers are up (from `/var/tmp/oran-sc-ric`) and the
  `kpimon-xapp` service is running, waiting for the gNB.
- `ue1`, `ue2`: the module is in airplane mode and the `quectel-cm` service
  is installed but not started.

The two networks are on separate LANs; nothing wired connects them.

#### O-RUs

The O-RUs are testbed-managed COTS RUs: the testbed configures ARFCN,
bandwidth, MIMO mode, compression, fronthaul VLAN and DU/RU MACs on the
radio during swap-in, from the profile parameters. The deploy script on each
CU/DU node reads the same facts from the experiment manifest and fills them
into the gNB config, `/var/tmp/etc/ocudu/gnb.yml`.

#### 1. Start the legitimate gNB

On `cudu-legit`:

```
sudo systemctl start ocudu-gnb
# console output:
tail -f /var/log/ocudu-gnb.log
```

or run it in the foreground instead:

```
sudo /var/tmp/ocudu/build/apps/gnb/gnb -c /var/tmp/etc/ocudu/gnb.yml -c /var/tmp/etc/ocudu/ric.yml
```

`ric.yml` holds the E2 agent settings; only the legitimate gNB loads it.

#### 2. Check the RIC and the KPM monitor xApp

The RIC containers and the xApp service start on their own on `ric`. The
xApp waits for the gNB's E2 node to connect, subscribes, and logs the
indications it receives:

```
cd /var/tmp/oran-sc-ric && sudo docker compose ps
tail -f /var/log/kpimon-xapp.log
```

By default it subscribes with E2SM-KPM report style 1 (cell level) to
`DRB.UEThpDl` and `DRB.UEThpUl`. To change that, put any of
`KPM_REPORT_STYLE`, `KPM_METRICS`, `KPM_UE_IDS`, `E2_NODE_ID` in
`/var/tmp/kpimon-xapp.env` (one `NAME=value` per line) and run
`sudo systemctl restart kpimon-xapp`. To run it by hand instead, e.g. with
the per-UE report style 5:

```
sudo systemctl stop kpimon-xapp
KPM_REPORT_STYLE=5 /local/repository/bin/run-kpimon.sh
```

The service ends the xApp when the E2 node disconnects (e.g. the gNB is
stopped) and subscribes again once a node is connected. If indications do
not resume after a gNB restart, run `sudo systemctl restart kpimon-xapp`.

#### 3. Bring the UEs up on the legitimate cell

On `ue1` and on `ue2` run:

```
sudo quectel-CM -s internet -4
```

and in another terminal on the same node:

```
sudo minicom -D /dev/ttyUSB2
```

then use AT commands for UE control:

```
# bring UE online
at+cfun=1

# put UE in airplane mode
at+cfun=4

# check serving cell (shows the PCI)
at+qeng="servingcell"
```

Both UEs should report PCI 1, get an address in 10.45.0.0/16 and be able to
ping the gateway at 10.45.0.1.

#### 4. Bring the fake base station into play

On `cudu-fbs`:

```
sudo systemctl start ocudu-gnb
```

The RF paths between the fake O-RU and the UEs start at maximum
attenuation, those of the legitimate O-RU at minimum. Change them from
either CU/DU node:

```
# update-attens <legit|fbs|both> <0..95>; actual attenuation is 30 + value dB
/local/repository/bin/update-attens fbs 0
/local/repository/bin/update-attens legit 40
```

`update-attens` sets every matrix path between that O-RU and the UEs, so it
affects both UEs alike. A UE that is on the fake cell reports PCI 2 and gets
an address in 10.46.0.0/16 (gateway 10.46.0.1).
`/local/repository/bin/atten -l` lists the attenuator paths of the
experiment.

#### Changing what tells the two networks apart

PCI, gNB ID, PRACH root sequence, LAN subnet, UE pool and startup
attenuation of each network are set in `NETWORKS` at the top of
`profile.py`. PLMN (999/99), TAC and the subscribers are the same in both
cores (`etc/open5gs`, `bin/deploy-open5gs.sh`).

#### Troubleshooting

If a UE cannot see or attach to a cell, check `ptp4l` and `phc2sys` on the
CU/DU node of that cell, then the gNB log (`/tmp/gnb.log`).
"""


BIN_PATH = "/local/repository/bin"
UBUNTU_IMG = "urn:publicid:IDN+emulab.net+image+emulab-ops//UBUNTU22-64-STD"
COTS_UE_IMG = "urn:publicid:IDN+emulab.net+image+PowderTeam//cots-jammy-image"
COMP_MANAGER_ID = "urn:publicid:IDN+emulab.net+authority+cm"
# CU/DU CN-LAN iface (PTP-enabled). Pinned: apparently one port per E810
# controller exposes a PHC (function .0) and if it gets rebound for DPDK
# use, the PTP clock on that port stops working.
CUDU_CN_IFACE = "eth0"

# Software pins; the advanced parameters override them.
OCUDU_REPO_URL = "https://gitlab.com/ocudu/ocudu.git"
OCUDU_COMMIT_HASH = "release_26_10"
RIC_REPO_URL = "https://github.com/srsRAN/oran-sc-ric"
RIC_COMMIT_HASH = "621ade26251f69a4ad079ba98bb708d8e5aeeb98"  # main, 2026-12-10

# The VVDN MPRU b48 RUs in the RF matrix serve NR band 48.
NR_BAND = 48
NR_BAND_EDGES = (3550.0, 3700.0)            # MHz
# Center-frequency range the testbed's VVDN wrapper accepts (MHz).
RU_FREQ_RANGE = (3400.0, 3700.0)
DEFAULT_ARFCN = 638334                      # 3575.01 MHz
DEFAULT_MIMO_MODE = "1_2_3_4_4x2"
# The VVDN wrapper ignores ofh_compression_mode and mimo_mode on the device
# (always static bfp9, 4 TX / 8 RX eAxC endpoints); both only drive the DU
# side (static compression headers, port IDs) via deploy-lib.sh.
OFH_COMPRESSION_MODE = "static"

LAN_NETMASK = "255.255.255.0"

# --- Networks ---
# One entry per end-to-end network; each gets its own core, CU/DU and RU on
# its own LAN.
#   subnet:         first three octets of the network's LAN; the core is .1,
#                   the CU/DU .2 (and the RIC .3 on RIC_NETWORK).
#   ue_pool:        first two octets of the /16 UE address pool.
#   ru_node_id:     the network's RU in the RF matrix.
#   gnb_id, pci, prach_root_seq: what tells the two cells apart on the air;
#                   PLMN, TAC and frequency are the same for both.
#   atten:          attenuation set on the RU's matrix paths at startup
#                   (0..95). The UEs start out hearing only the legit cell.
# OFH facts (DU/RU MACs, VLANs, PCI devs) are chosen by the testbed and
# discovered from the manifest at runtime by deploy-lib.sh.
NETWORKS = {
    "legit": {
        "subnet": "192.168.1", "ue_pool": "10.45",
        "ru_node_id": "vmpru-b48-1",
        "gnb_id": 411, "pci": 1, "prach_root_seq": 1,
        "atten": 0,
    },
    "fbs": {
        "subnet": "192.168.2", "ue_pool": "10.46",
        "ru_node_id": "vmpru-b48-2",
        "gnb_id": 412, "pci": 2, "prach_root_seq": 7,
        "atten": 95,
    },
}

# The network whose gNB connects to the near-RT RIC.
RIC_NETWORK = "legit"

# COTS UEs in the RF matrix; each gets an RF path to every RU.
UES = {
    "ue1": "nuc5",
    "ue2": "nuc6",
}


def arfcn_to_mhz(arfcn):
    """NR-ARFCN -> center frequency (MHz); FR1 3-24.25 GHz raster (TS 38.104)."""
    return 3000.0 + 0.015 * (arfcn - 600000)


def lan_addr(net, host):
    return "{}.{}".format(NETWORKS[net]["subnet"], host)


# --- RU factory ---
# The RUs are testbed-managed COTSRU devices; the testbed configures the
# radio from settings and the deploy scripts discover OFH facts (DU/RU
# MACs, VLANs, PCI devs) from the manifest.
#   radio: resolved radio settings (arfcn, bandwidth, mimo_mode,
#          ofh_compression_mode); see "Resolve radio settings" below.
# Returns (ru_node, ofh_interface_on_ru).

def make_ru(request, name, node_id, radio):
    node = request.COTSRU(name)
    node.component_manager_id = COMP_MANAGER_ID
    node.component_id = node_id
    node.settings.arfcn = radio["arfcn"]
    node.settings.bandwidth = radio["bandwidth"]
    node.settings.mimo_mode = radio["mimo_mode"]
    node.settings.ofh_compression_mode = radio["ofh_compression_mode"]
    node.Desire("rf-controlled", 1)
    ofh = node.addInterface("ofh-if")
    ofh.PTP()
    ofh.SyncE()
    return node, ofh


def make_ue(request, name, node_id):
    node = request.RawPC(name)
    node.component_manager_id = COMP_MANAGER_ID
    node.component_id = node_id
    node.disk_image = COTS_UE_IMG
    node.Desire("rf-controlled", 1)
    node.addService(pg.Execute(shell="bash", command=BIN_PATH + "/module-airplane.sh"))
    node.addService(pg.Execute(shell="bash", command=BIN_PATH + "/setup-cots-ue.sh internet"))
    return node


# --- Parameters ---

pc = portal.Context()

pc.defineParameter(
    name="arfcn",
    description="ARFCN both cells operate on (5G raster frequency number); 0 = default",
    typ=portal.ParameterType.INTEGER,
    defaultValue=0,
    longDescription=(
        "Leave at 0 to use the default (638334 / 3575 MHz). Must be even, "
        "and the whole channel must fit band 48 and the testbed's range for "
        "the VVDN RUs. The legitimate and the fake cell use the same ARFCN."
    ),
)

bandwidths = [20, 40, 60, 80, 100]
pc.defineParameter(
    name="cell_bandwidth",
    description="bandwidth of cells (MHz)",
    typ=portal.ParameterType.INTEGER,
    defaultValue=bandwidths[1],
    legalValues=bandwidths,
)

mimo_modes = [
    ("", "Default (1_2_3_4_4x2)"),
    ("1_3", "1_3"),
    ("2_4", "2_4"),
    ("1_2_3_4_4x2", "1_2_3_4_4x2"),
    ("1_2_3_4_4x4", "1_2_3_4_4x4"),
]
pc.defineParameter(
    name="mimo_mode",
    description="MIMO mode of cells",
    typ=portal.ParameterType.STRING,
    defaultValue=mimo_modes[0],
    legalValues=mimo_modes,
)

node_types = [
    ("d430", "Emulab, d430"),
    ("d740", "Emulab, d740"),
    ("d760p", "Emulab, d760"),
    ("d760-gpu", "Emulab, d760 w/ GPU"),
]
pc.defineParameter(
    name="cn_nodetype",
    description="Type of compute node to use for the core networks",
    typ=portal.ParameterType.STRING,
    defaultValue=node_types[0],
    legalValues=node_types,
)

pc.defineParameter(
    name="cudu_nodetype",
    description="Type of compute node to use for the CU/DUs, must be d760p for the VVDN RUs",
    typ=portal.ParameterType.STRING,
    defaultValue=node_types[2],
    legalValues=node_types,
)

pc.defineParameter(
    name="ric_nodetype",
    description="Type of compute node to use for the near-RT RIC",
    typ=portal.ParameterType.STRING,
    defaultValue=node_types[0],
    legalValues=node_types,
)

pc.defineParameter(
    name="ocudu_repo_url",
    description="Repo URL for OCUDU",
    typ=portal.ParameterType.STRING,
    defaultValue=OCUDU_REPO_URL,
    advanced=True
)

pc.defineParameter(
    name="ocudu_commit_hash",
    description="Commit hash / branch / tag for OCUDU",
    typ=portal.ParameterType.STRING,
    defaultValue=OCUDU_COMMIT_HASH,
    advanced=True
)

pc.defineParameter(
    name="ric_repo_url",
    description="Repo URL for the O-RAN SC RIC (oran-sc-ric docker compose packaging)",
    typ=portal.ParameterType.STRING,
    defaultValue=RIC_REPO_URL,
    advanced=True
)

pc.defineParameter(
    name="ric_commit_hash",
    description="Commit hash / branch / tag for the O-RAN SC RIC repo",
    typ=portal.ParameterType.STRING,
    defaultValue=RIC_COMMIT_HASH,
    advanced=True
)

pc.defineParameter(
    name="gnb_config",
    description="gNB config filename in etc/ocudu/ to run the gNB services against (leave blank to select by RU model)",
    typ=portal.ParameterType.STRING,
    defaultValue="",
    advanced=True
)

params = pc.bindParameters()


# --- Resolve radio settings (params override defaults) ---

radio = {
    "arfcn": params.arfcn or DEFAULT_ARFCN,
    "bandwidth": params.cell_bandwidth,
    "mimo_mode": params.mimo_mode or DEFAULT_MIMO_MODE,
    "ofh_compression_mode": OFH_COMPRESSION_MODE,
}

if radio["arfcn"] % 2:
    pc.reportError(portal.ParameterError(
        "ARFCN must be even (OCUDU requirement).", ["arfcn"]))
else:
    center = arfcn_to_mhz(radio["arfcn"])
    lo = center - radio["bandwidth"] / 2.0
    hi = center + radio["bandwidth"] / 2.0
    band_lo, band_hi = NR_BAND_EDGES
    ru_lo, ru_hi = RU_FREQ_RANGE
    if lo < band_lo or hi > band_hi:
        pc.reportError(portal.ParameterError(
            "ARFCN {} with {} MHz bandwidth spans {:.2f}-{:.2f} MHz, outside "
            "band n{} ({:.0f}-{:.0f} MHz) served by the RUs.".format(
                radio["arfcn"], radio["bandwidth"], lo, hi, NR_BAND,
                band_lo, band_hi),
            ["arfcn", "cell_bandwidth"]))
    elif lo < ru_lo or hi > ru_hi:
        pc.reportError(portal.ParameterError(
            "ARFCN {} with {} MHz bandwidth spans {:.2f}-{:.2f} MHz, outside "
            "the {:.0f}-{:.0f} MHz range supported for the RUs.".format(
                radio["arfcn"], radio["bandwidth"], lo, hi, ru_lo, ru_hi),
            ["arfcn", "cell_bandwidth"]))

pc.verifyParameters()
request = pc.makeRequestRSpec()


# --- Networks: core, CU/DU and RU each ---
# Iteration is sorted because the POWDER profile parser runs under Python 2
# (unordered dict).

cn_links = {}
ru_nodes = {}
for net in sorted(NETWORKS):
    cfg = NETWORKS[net]
    cn_addr = lan_addr(net, 1)
    cudu_addr = lan_addr(net, 2)

    # Core network
    cn_node = request.RawPC("cn5g-{}".format(net))
    cn_node.component_manager_id = COMP_MANAGER_ID
    cn_node.hardware_type = params.cn_nodetype
    cn_node.disk_image = UBUNTU_IMG
    cn_if = cn_node.addInterface("cn-if")
    cn_if.addAddress(pg.IPv4Address(cn_addr, LAN_NETMASK))
    cn_link = request.Link("cn-link-{}".format(net))
    cn_link.setNoBandwidthShaping()
    cn_link.addInterface(cn_if)
    cn_link.link_multiplexing = True
    cn_link.best_effort = True
    cn_links[net] = cn_link
    cn_node.addService(pg.Execute(shell="bash",
        command="{}/deploy-open5gs.sh '{}' '{}'".format(
            BIN_PATH, cn_addr, cfg["ue_pool"])))

    # CU/DU
    cudu = request.RawPC("cudu-{}".format(net))
    cudu.component_manager_id = COMP_MANAGER_ID
    cudu.hardware_type = params.cudu_nodetype
    cudu.disk_image = UBUNTU_IMG
    cudu_cn_if = cudu.addInterface("cn-if")
    cudu_cn_if.PTP()
    cudu_cn_if.component_id = CUDU_CN_IFACE
    cudu_cn_if.addAddress(pg.IPv4Address(cudu_addr, LAN_NETMASK))
    cn_link.addInterface(cudu_cn_if)
    cudu_ofh_if = cudu.addInterface("ofh-if")

    # Per-network settings go to the deploy script through its environment
    # and end up in the gNB config; with RIC_ADDR set the gNB service also
    # loads the E2 agent config. The script symlinks the gNB config the
    # service runs against to one selected by RU model from the manifest; a
    # non-empty params.gnb_config overrides that selection.
    ran_env = "GNB_ID={} PCI={} PRACH_ROOT_SEQ={} AMF_ADDR={} GNB_ADDR={}".format(
        cfg["gnb_id"], cfg["pci"], cfg["prach_root_seq"], cn_addr, cudu_addr)
    if net == RIC_NETWORK:
        ran_env += " RIC_ADDR={}".format(lan_addr(net, 3))
    if params.gnb_config:
        ran_env += " GNB_CONFIG='{}'".format(params.gnb_config)
    cudu.addService(pg.Execute(shell="bash",
        command="{} {}/deploy-ocudu.sh '{}' '{}'".format(
            ran_env, BIN_PATH, params.ocudu_repo_url, params.ocudu_commit_hash)))
    cudu.addService(pg.Execute(shell="bash", command=BIN_PATH + "/setup-ptp.sh"))
    cudu.addService(pg.Execute(shell="bash",
        command="{}/update-attens {} {}".format(BIN_PATH, net, cfg["atten"])))

    # RU and its fronthaul link
    ru, ru_ofh_if = make_ru(request, "ru-{}".format(net), cfg["ru_node_id"], radio)
    ofh_link = request.Link("ofh-link-{}".format(net), members=[cudu_ofh_if, ru_ofh_if])
    ofh_link.vlan_tagging = True
    ofh_link.setNoBandwidthShaping()
    ru_nodes["ru-{}".format(net)] = ru


# --- Near-RT RIC ---

ric = request.RawPC("ric")
ric.component_manager_id = COMP_MANAGER_ID
ric.hardware_type = params.ric_nodetype
ric.disk_image = UBUNTU_IMG
ric_if = ric.addInterface("ric-if")
ric_if.addAddress(pg.IPv4Address(lan_addr(RIC_NETWORK, 3), LAN_NETMASK))
cn_links[RIC_NETWORK].addInterface(ric_if)
ric.addService(pg.Execute(shell="bash",
    command="{}/deploy-ric.sh '{}' '{}'".format(
        BIN_PATH, params.ric_repo_url, params.ric_commit_hash)))


# --- UEs and RF matrix (full mesh: every RU to every UE) ---

ue_nodes = {}
for ue_name in sorted(UES):
    ue_nodes[ue_name] = make_ue(request, ue_name, UES[ue_name])

for ru_name in sorted(ru_nodes):
    for ue_name in sorted(ue_nodes):
        ru_rf_if = ru_nodes[ru_name].addInterface("{}_{}_rf".format(ru_name, ue_name))
        ue_rf_if = ue_nodes[ue_name].addInterface("{}_{}_rf".format(ue_name, ru_name))
        rf_link = request.RFLink("rflink_{}_{}".format(ru_name, ue_name))
        rf_link.addInterface(ru_rf_if)
        rf_link.addInterface(ue_rf_if)


# --- Tour ---
# "What is deployed" is assembled here so that it always shows the values
# this experiment was created with.

deployed = ["#### What is deployed", ""]
for net in sorted(NETWORKS, key=lambda n: n != RIC_NETWORK):
    cfg = NETWORKS[net]
    deployed.append(
        "- **{net}** (PCI {pci}, gNB ID {gnb_id}, UE pool {pool}.0.0/16, "
        "O-RU paths start at attenuation {atten}): core `cn5g-{net}` "
        "({cn}), CU/DU `cudu-{net}` ({cudu}), O-RU `ru-{net}` "
        "(`{ru}`){ric}".format(
            net=net, pci=cfg["pci"], gnb_id=cfg["gnb_id"],
            pool=cfg["ue_pool"], atten=cfg["atten"],
            cn=lan_addr(net, 1), cudu=lan_addr(net, 2),
            ru=cfg["ru_node_id"],
            ric=(", near-RT RIC `ric` ({})".format(lan_addr(net, 3))
                 if net == RIC_NETWORK else "")))
deployed.append("- UEs: " + ", ".join(
    "`{}` (`{}`)".format(ue_name, UES[ue_name]) for ue_name in sorted(UES)))
deployed.append(
    "- Radio (both cells): ARFCN {} ({:.2f} MHz), {} MHz, band n{}, MIMO "
    "mode {}".format(radio["arfcn"], arfcn_to_mhz(radio["arfcn"]),
                     radio["bandwidth"], NR_BAND, radio["mimo_mode"]))
deployed.append("- OCUDU: {} at `{}`".format(
    params.ocudu_repo_url, params.ocudu_commit_hash))
deployed.append("- O-RAN SC RIC: {} at `{}`".format(
    params.ric_repo_url, params.ric_commit_hash))
deployed.append("")

tour = ig.Tour()
tour.Description(ig.Tour.MARKDOWN, tourDescription)
tour.Instructions(ig.Tour.MARKDOWN, "\n" + "\n".join(deployed) + tourInstructions)
request.addTour(tour)

pc.printRequestRSpec(request)
