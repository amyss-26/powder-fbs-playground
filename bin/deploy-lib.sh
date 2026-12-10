#!/usr/bin/bash
# Shared helpers for deploy-ocudu.sh.
#
# Pulls together: manifest fact gathering, DPDK install, OFH and per-network
# macro substitution. Adapted from deploy-lib.sh in the ho-develop profile
# (vvdn-wrapper).
#
# Sourced (not executed). Callers must have sourced common.sh first.

##############################################################################
# Global state populated by gather_facts.
declare -a NODES
declare -a IFIDS
declare -a MYIFIDS
declare -a MYLINKS
declare -a RUNODES
declare -a OFH_LINKS        # this node's OFH links, sorted by RU client_id
declare -A NAME2TYPE
declare -A NAME2NODEID
declare -A IFID2MAC
declare -A MAC2IFID
declare -A IFID2IP
declare -A IFID2LINK
declare -A LINKID2VLAN
declare -A LINKMEMBERS
declare -A LINK2RU
declare -A MYIFID2SYSIF
declare -A MYIFID2PCIDEV
declare -A RU2ARFCN
declare -A RU2CF
declare -A RU2BW
declare -A RU2MMODE
declare -A RU2DUMAC
declare -A RU2CMPMODE
declare -A SYSFACTS
declare -A VMAC2PMAC
# Per-network macros (GNB_ID, PCI, AMF_ADDR, ...); filled by the caller.
declare -A NETFACTS

NEED_REBOOT=0

# Default misc deps for install_misc_deps; callers can override.
MISC_APT_DEPS=(jq)
MISC_PIP_DEPS=(yq)

##############################################################################
# Small utility helpers

# Exact element match (not a substring/regex match).
in_array() {
    local -n lst=$1
    local item=$2
    local elt
    for elt in "${lst[@]}"; do
        [ "$elt" = "$item" ] && return 0
    done
    return 1
}

# Bare-hex (Emulab form) or colon MAC -> lowercase colon form.
colon_mac() {
    local hex=${1//:/}
    hex=${hex,,}
    echo "${hex:0:2}:${hex:2:2}:${hex:4:2}:${hex:6:2}:${hex:8:2}:${hex:10:2}"
}

has_key() {
    local -n arr=$1
    local key=$2
    [[ -v arr[$key] ]]
}

# Substitute %KEY% tokens in $2 (by ref) with values from associative array $1.
macro_subst() {
    local -n macros=$1
    local -n str=$2
    local key val
    for key in "${!macros[@]}"; do
        val="${macros[$key]}"
        str="${str//%${key}%/${val}}"
    done
}

printassoc() {
    local msg=$1
    local -n map=$2
    echo -e "${msg}: "
    for key in "${!map[@]}"; do
        echo -e "\t${key} -> ${map[$key]}"
    done
}

print_facts() {
    set +x
    echo "Nodes found: ${NODES[@]}"
    printassoc "Node-to-type map" NAME2TYPE
    echo "RU Nodes found: ${RUNODES[@]}"
    printassoc "RU to ARFCN map" RU2ARFCN
    printassoc "RU to bandwidth map" RU2BW
    printassoc "RU to MIMO mode map" RU2MMODE
    echo "Interface ID list: ${IFIDS[@]}"
    printassoc "IFID to MAC address map" IFID2MAC
    printassoc "IFID to IP address map" IFID2IP
    printassoc "IFID to Link ID map" IFID2LINK
    printassoc "Link ID to VLAN tag map" LINKID2VLAN
    printassoc "Link ID to member list map" LINKMEMBERS
    echo "List of OFH links: ${OFH_LINKS[@]}"
    printassoc "OFH link to RU map" LINK2RU
    printassoc "VMAC2PMAC mapping" VMAC2PMAC
    echo "Interfaces in manifest for this node: ${MYIFIDS[@]}"
    echo "Link (IDs) connected to this node: ${MYLINKS[@]}"
    printassoc "Interface ID to system interface name map" MYIFID2SYSIF
    printassoc "Interface ID to system PCI device ID map" MYIFID2PCIDEV
    set -x
}

##############################################################################
# Manifest / system queries

get_manifest_nodeinfo() {
    geni-get manifest | xq -r --xml-force-list node '.rspec.node[] | [."@client_id", ."emulab:vnode"."@name", ."emulab:vnode"."@hardware_type", has("emulab:cotsru_params")] | join(" ")'
}

get_manifest_ifaceinfo() {
    geni-get manifest | xq -r --xml-force-list node --xml-force-list interface 'def xform_mac(m): m | [match("[0-9a-f]{2}"; "ig").string] | join(":"); .rspec.node[].interface[] | [(."@client_id" | split(":"))[], .ip."@address", xform_mac(."@mac_address"), try xform_mac(."emulab:phy_mac"."@mac_address")] | join(" ")'
}

get_node_ifaceinfo() {
    ip -d -j link show | jq -r '.[] | [.address, .ifname, .parentdev] | join(" ")'
}

get_manifest_linkinfo() {
    geni-get manifest | xq -r --xml-force-list link --xml-force-list interface_ref '.rspec.link[] | [."@client_id", ."@vlantag", .interface_ref[]."@client_id"] | join(" ")'
}

get_manifest_ruinfo() {
    local runame=$1

    geni-get manifest | RUNAME="${runame}" xq -r --xml-force-list node '.rspec.node[] | select(."@client_id" == env.RUNAME) | ."emulab:cotsru_params" | to_entries[] | "\(.key) \(.value)"  | sub("@"; "")'
}

##############################################################################
# Install miscellaneous APT + PIP deps (jq, yq by default).
install_misc_deps() {
    echo "Installing miscellaneous dependencies."
    sudo apt-get -q update
    sudo apt-get -q -y install python3-pip ${MISC_APT_DEPS[@]}
    if [ ${#MISC_PIP_DEPS[@]} -gt 0 ]; then
        sudo -H pip -q install "${MISC_PIP_DEPS[@]}"
    fi
}

##############################################################################
# Read everything we need from the experiment manifest + local system.
gather_facts() {
    # Get our short experiment-specific host name from local Elab client datastore
    IFS="." read -r NAME dummy <<< $(cat ${EMUBOOTDIR}/nickname)

    SYSFACTS["NPROC0"]=$(( $(nproc) - 1 ))

    # Node + per-RU params (RU node entries have cotsru_params attribs)
    while read -r name nodeid type has_ruinfo; do
	NODES+=($name)
	NAME2TYPE[$name]=$type
	NAME2NODEID[$name]=$nodeid
	if [ "$has_ruinfo" = "true" ]; then
	    RUNODES+=($name)
	    while read -r key value; do
		case "$key" in
		    "arfcn")
			RU2ARFCN[$name]=$value
			;;
		    "center_frequency")
			RU2CF[$name]=$value
			;;
		    "bandwidth")
			RU2BW[$name]=${value/.*} # "convert" to int
			;;
		    "mimo_mode")
			RU2MMODE[$name]=$value
			;;
		    "du_mac")
			RU2DUMAC[$name]=$(colon_mac "$value")
			;;
		    "ofh_compression_mode")
			RU2CMPMODE[$name]=$value
			;;
		    *)
			echo "Ignoring unhandled RU setting: ${key} = ${value}"
			;;
		esac
	    done <<< $(get_manifest_ruinfo $name)
	fi
    done <<< $(get_manifest_nodeinfo)

    # Per-interface info (assigned MACs, IPs, virt->phy MAC mapping)
    while read -r name ifname ip mac pmac; do
        local ifid="${name}:${ifname}"
        IFIDS+=($ifid)
        IFID2MAC[$ifid]=$mac
        MAC2IFID[$mac]=$ifid
        IFID2IP[$ifid]=$ip
        if [ ! -z $pmac ]; then
            VMAC2PMAC[$mac]=$pmac
        fi
        if [ "$name" = "$NAME" ]; then
            MYIFIDS+=($ifid)
        fi
    done <<< $(get_manifest_ifaceinfo)

    # Match local system ifaces to manifest ifaces (and to PCI devs)
    while read -r mac sysif pcidev; do
        for vmac in "${!VMAC2PMAC[@]}"; do
            local pmac=${VMAC2PMAC[$vmac]}
            if [ "$pmac" = "$mac" ]; then
                if has_key MAC2IFID $vmac && [ ! -z "$pcidev" ]; then
                    local ifid=${MAC2IFID[$vmac]}
                    MYIFID2SYSIF[$ifid]=$sysif
                    MYIFID2PCIDEV[$ifid]=$pcidev
                fi
            fi
        done
        if has_key MAC2IFID $mac; then
            local ifid=${MAC2IFID[$mac]}
            if ! has_key MYIFID2SYSIF $ifid; then
                MYIFID2SYSIF[$ifid]=$sysif
                MYIFID2PCIDEV[$ifid]=$pcidev
            fi
        fi
    done <<< $(get_node_ifaceinfo)

    # Per-link info. An OFH link is a two-member link joining one of this
    # node's interfaces to an RU; RF links (RU <-> UE/SDR) and LANs are not.
    local -a ofh_pairs=()
    while read -r linkid vlan ifaces; do
        LINKID2VLAN[$linkid]=$vlan
        LINKMEMBERS[$linkid]="$ifaces"
        read -r -a ifarr <<< "$ifaces"
        local mine=0 ru=""
        for ifid in "${ifarr[@]}"; do
            IFID2LINK[$ifid]=$linkid
            IFS=":" read -r name ifname <<< "$ifid"
            if [ "$name" = "$NAME" ]; then
                MYLINKS+=($linkid)
                mine=1
            elif in_array RUNODES "$name"; then
                ru=$name
            fi
        done
        if [ ${#ifarr[@]} -eq 2 ] && [ $mine -eq 1 ] && [ -n "$ru" ]; then
            LINK2RU[$linkid]=$ru
            ofh_pairs+=("$ru $linkid")
        fi
    done <<< $(get_manifest_linkinfo)

    # Cell index n (the macro suffix: DU_PCIDEVn, VLANn, ...) follows the
    # RU client_id order (ru1, ru2, ...), not manifest link order.
    OFH_LINKS=()
    if [ ${#ofh_pairs[@]} -gt 0 ]; then
        while read -r ru linkid; do
            OFH_LINKS+=($linkid)
        done < <(printf '%s\n' "${ofh_pairs[@]}" | sort -V)
    fi
}

##############################################################################
# DPDK build + install + IOMMU/hugepages setup. Sets NEED_REBOOT if grub or
# fstab were modified.
setup_dpdk() {
    local dpdk_build_deps=(libnuma-dev meson ninja-build python3-pyelftools)
    local dpdk_dir="dpdk-23.11"
    local dpdk_tarball="${dpdk_dir}.tar.xz"
    local dpdk_tarball_url="https://fast.dpdk.org/rel/${dpdk_tarball}"
    local grub_defs_file="/etc/default/grub"

    echo "Installing DPDK build prerequisites."
    sudo apt-get -q -y install "${dpdk_build_deps[@]}"

    cd $SRCDIR
    if [ ! -f "$dpdk_tarball" ]; then
        wget "$dpdk_tarball_url"
    fi
    if [ ! -d "$dpdk_dir" ]; then
        tar xf "$dpdk_tarball"
    fi

    cd $dpdk_dir
    if [ ! -d "build" ]; then
        meson setup build > "${SRCDIR}/dpdk-meson-setup.log" 2>&1
    fi
    cd build
    if [ ! -f "./lib/librte_eal.a" ]; then
        ninja -v >> "${SRCDIR}/dpdk-ninja-compile.log" 2>&1
    fi

    if [ ! -x "/usr/local/bin/dpdk-devbind.py" ]; then
        sudo meson install > "${SRCDIR}/dpdk-install.log" 2>&1
        sudo ldconfig
    fi
    cd $SRCDIR

    # GRUB cmdline: enable IOMMU + 1G hugepages
    grep -q '^GRUB_CMDLINE_LINUX=.*default_hugepagesz' $grub_defs_file || {
        echo "Modifying GRUB command line to enable IOMMU (reboot required)"
        local tmpcfg=$(mktemp -p $SRCDIR)
        awk '{ sub(/^GRUB_CMDLINE_LINUX=".*emulabcnet[^"]*/, "& intel_iommu=on iommu=pt hugepagesz=1G hugepages=2 default_hugepagesz=1G isolcpus=4-7 nohz_full=4-7 rcu_nocbs=4-7 irqaffinity=0-3"); print }' $grub_defs_file > $tmpcfg
        sudo install -T -m 0644 -o root -g root $tmpcfg $grub_defs_file
        sudo update-grub
        rm $tmpcfg
        NEED_REBOOT=1
    }

    # Hugepages mountpoint
    sudo mkdir -p /mnt/huge
    grep -q '[[:space:]]/mnt/huge[[:space:]]' /etc/fstab || {
        echo "Modifying /etc/fstab to include entry for hugepages (reboot required)"
        echo "nodev /mnt/huge hugetlbfs pagesize=1G 0 0" | sudo tee -a "/etc/fstab"
        NEED_REBOOT=1
    }
}

# Rebind a single iface to vfio-pci (no-op if already bound).
rebind_iface_dpdk() {
    local sysif=$1
    local devid=$2
    local driver
    driver=$(dpdk-devbind.py --status-dev net | grep $devid | awk '{ match($0, /drv=([-a-zA-Z0-9_]+)/, arr); print arr[1] }')
    if [ "$driver" != "vfio-pci" ]; then
        echo "Rebinding $sysif (PCI $devid) to vfio-pci"
        sudo ip link set $sysif down
        sudo dpdk-devbind.py -b vfio-pci $devid
        dpdk-devbind.py --status-dev net
    fi
}

# Rebind all of this node's OFH ifaces to vfio-pci.
rebind_my_ofh_ifaces() {
    local ifid linkid
    for ifid in "${MYIFIDS[@]}"; do
        for linkid in "${OFH_LINKS[@]}"; do
            if [ "${IFID2LINK[$ifid]}" = "$linkid" ] && has_key MYIFID2PCIDEV "$ifid"; then
                rebind_iface_dpdk "${MYIFID2SYSIF[$ifid]}" "${MYIFID2PCIDEV[$ifid]}"
            fi
        done
    done
}

##############################################################################
# Build an OFH facts dict (by-ref) for one OFH link, used by configure_stack.
# Args: <out_assoc_array> <linkid> <cnt>
# cnt is the per-link index (1, 2, ...) used to suffix MAC/VLAN macros.
make_ofh_facts() {
    local -n ofhfacts=$1
    local linkid=$2
    local cnt=$3

    ofhfacts["VLAN${cnt}"]="${LINKID2VLAN[$linkid]}"
    read -r -a members <<< "${LINKMEMBERS[$linkid]}"
    if [ "${#members[@]}" -gt 2 ]; then
        echo "Error: OFH link '${linkid}' has >2 members: ${members[@]}"
        return 1
    fi
    for ifid in "${members[@]}"; do
        IFS=":" read -r name ifname <<< "$ifid"
        if [ "$name" = "$NAME" ]; then
            local dumac="${IFID2MAC[$ifid]}"
            if has_key VMAC2PMAC $dumac; then
                dumac="${VMAC2PMAC[$dumac]}"
            fi
            ofhfacts["DU_MAC${cnt}"]=$dumac
            ofhfacts["DU_PCIDEV${cnt}"]="${MYIFID2PCIDEV[$ifid]}"
        elif in_array RUNODES $name; then
            local rumac="${IFID2MAC[$ifid]}"
            if has_key VMAC2PMAC $rumac; then
                rumac="${VMAC2PMAC[$rumac]}"
            fi
            ofhfacts["RU_MAC${cnt}"]=$rumac
	    if has_key RU2DUMAC $name; then
		ofhfacts["DU_MAC${cnt}"]="${RU2DUMAC[$name]}"
	    fi
            ofhfacts["ARFCN"]="${RU2ARFCN[$name]}"
            ofhfacts["BANDWIDTH"]="${RU2BW[$name]}"
            # NR band from the RU hardware type; band 48 nests inside
            # band 78 frequency-wise, so it can't come from the ARFCN.
            case "${NAME2TYPE[$name]}" in
                *-b48) ofhfacts["BAND"]="48" ;;
                *)     ofhfacts["BAND"]="78" ;;
            esac
            local mmode="1_2_3_4_4x2"
	    if has_key RU2MMODE $name; then
		mmode="${RU2MMODE[$name]}"
	    fi
            case $mmode in
                *4x4)
                    ofhfacts["DL_PORT_IDS"]="0, 1, 2, 3"
                    ofhfacts["UL_PORT_IDS"]="0, 1, 2, 3"
                    ofhfacts["NOF_ANTENNAS_DL"]="4"
                    ofhfacts["NOF_ANTENNAS_UL"]="4"
                    ;;
                *4x2)
                    ofhfacts["DL_PORT_IDS"]="0, 1, 2, 3"
                    ofhfacts["UL_PORT_IDS"]="0, 1"
                    ofhfacts["NOF_ANTENNAS_DL"]="4"
                    ofhfacts["NOF_ANTENNAS_UL"]="2"
                    ;;
                1_3)
                    ofhfacts["DL_PORT_IDS"]="0, 2"
                    ofhfacts["UL_PORT_IDS"]="0, 2"
                    ofhfacts["NOF_ANTENNAS_DL"]="2"
                    ofhfacts["NOF_ANTENNAS_UL"]="2"
                    ;;
		2_4)
		    ofhfacts["DL_PORT_IDS"]="1, 3"
		    ofhfacts["UL_PORT_IDS"]="1, 3"
		    ofhfacts["NOF_ANTENNAS_DL"]="2"
		    ofhfacts["NOF_ANTENNAS_UL"]="2"
		    ;;
                *)
                    echo "Error: unsupported MIMO mode for RU ${name}: $mmode"
                    return 1
                    ;;
            esac
            # PRACH eAxC port IDs are the UL port IDs offset by 4.
            local ulid prach_ids=""
            for ulid in ${ofhfacts["UL_PORT_IDS"]//,/ }; do
                prach_ids+="${prach_ids:+, }$((ulid + 4))"
            done
            ofhfacts["PRACH_PORT_IDS"]="$prach_ids"
	    ofhfacts["OFH_STATIC_COMP"]="false" # default value
	    if has_key RU2CMPMODE $name; then
		local cmpmode="${RU2CMPMODE[$name]}"
		if [ $cmpmode = "static" ]; then
		    ofhfacts["OFH_STATIC_COMP"]="true"
		elif [ $cmpmode = "dynamic" ]; then
		    ofhfacts["OFH_STATIC_COMP"]="false"
		else
		    echo "Error: Unsupported OFH compression mode for RU ${name}: $cmpmode"
		    return 1
		fi
	    fi
            # Per-cell numbered copies (ARFCN2, DL_PORT_IDS2, ...) for
            # templates whose cells differ; the unnumbered names are
            # substituted from cell 1 (first link processed wins).
            local k
            for k in ARFCN BANDWIDTH BAND DL_PORT_IDS UL_PORT_IDS \
                     PRACH_PORT_IDS NOF_ANTENNAS_DL NOF_ANTENNAS_UL OFH_STATIC_COMP; do
                ofhfacts["${k}${cnt}"]="${ofhfacts[$k]}"
            done
        else
            echo "Error: rogue (non-RU) node attached to OFH link: $name"
            return 1
        fi
    done
}

##############################################################################
# For each YAML in $CFGDIR/<stack>/, substitute %MACRO% tokens and write the
# result to $SRCDIR/etc/<stack>/. Non-YAML files are copied straight through.
# Skips destination files that already exist (idempotent).
# Configs with no macros are copied through unchanged (a no-op substitution).
configure_stack() {
    local stack=$1
    local srcdir="${CFGDIR}/${stack}"
    local dstdir="${SRCDIR}/etc/${stack}"

    echo "Configuring ${stack} (templates from ${srcdir} -> ${dstdir})"
    mkdir -p "${dstdir}"
    for fpath in ${srcdir}/*; do
        local fname=$(basename $fpath)
        if [ -e "${dstdir}/${fname}" ]; then
            continue
        fi
        if [[ "$fname" != *.yml ]]; then
            cp -a $fpath "${dstdir}/${fname}"
            continue
        fi
        set +x
        local filestr=$(cat $fpath)
        macro_subst SYSFACTS filestr
        macro_subst NETFACTS filestr
        local cnt=1
        for linkid in "${OFH_LINKS[@]}"; do
            local -A facts=()
            make_ofh_facts facts $linkid $cnt || return 1
            macro_subst facts filestr
            unset facts
            cnt=$((cnt+1))
        done
        echo "$filestr" > "${dstdir}/${fname}"
        set -x
    done
}

##############################################################################
# gNB config selection. The gNB service runs against
# $SRCDIR/etc/<stack>/gnb.yml; install_gnb_config symlinks that to a config
# chosen by RU model (manifest hardware type), unless $GNB_CONFIG (profile
# param) overrides the choice.

# Map (stack, RU hardware type) -> config filename on stdout. Empty output
# for unmapped combinations. The type is taken from the RU on this node's
# own OFH link: the experiment holds one RU per network, and each CU/DU
# serves exactly one of them.
select_gnb_config() {
    local stack=$1
    local rutype=""
    if [ ${#OFH_LINKS[@]} -gt 0 ]; then
        rutype="${NAME2TYPE[${LINK2RU[${OFH_LINKS[0]}]}]}"
    fi
    case "${stack}:${rutype}" in
        ocudu:vmpru-*)       echo "gnb_ru_mpru.yml" ;;
    esac
}

install_gnb_config() {
    local stack=$1
    local cfg="${GNB_CONFIG:-$(select_gnb_config $stack)}"
    if [ -n "$cfg" ]; then
        ln -sfn "$SRCDIR/etc/$stack/$cfg" "$SRCDIR/etc/$stack/gnb.yml"
    else
        echo "Warning: no gNB config mapping for stack '$stack'; gnb.yml not created"
    fi
}
