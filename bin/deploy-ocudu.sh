#!/usr/bin/bash
# Deploy OCUDU (DPDK build, O-RAN fronthaul) on a CU/DU node.
# Adapted from deploy-ocudu.sh in the ho-develop profile (vvdn-wrapper).
#
# Usage: [VAR=value ...] deploy-ocudu.sh <repo_url> <commit_hash>
#
# Per-network settings come in through the environment (set by profile.py)
# and are substituted into the %MACRO% tokens of etc/ocudu/*.yml:
#   GNB_ID          gNB ID
#   PCI             physical cell ID
#   PRACH_ROOT_SEQ  PRACH root sequence index of the cell
#   AMF_ADDR        address of this network's AMF
#   GNB_ADDR        this node's address on the network's LAN (N2/N3, E2 bind)
#   RIC_ADDR        optional; address of the near-RT RIC. When set, the gNB
#                   service also loads ric.yml (E2 agent).
#   GNB_CONFIG      optional; config filename in etc/ocudu/ to run against
#                   instead of the one selected by RU model.

set -ex
REPO_URL=$1
COMMIT_HASH=$2
BINDIR=$(dirname $0)
source $BINDIR/common.sh
source $BINDIR/deploy-lib.sh

STACK=ocudu
CLONE_DIR=ocudu   # service file references /var/tmp/ocudu/build/apps/gnb/gnb

if [ -z "$REPO_URL" ] || [ -z "$COMMIT_HASH" ]; then
    echo "Usage: [VAR=value ...] $0 <repo_url> <commit_hash>"
    exit 1
fi

for var in GNB_ID PCI PRACH_ROOT_SEQ AMF_ADDR GNB_ADDR; do
    if [ -z "${!var}" ]; then
        echo "Error: $var must be set in the environment"
        exit 1
    fi
    NETFACTS[$var]="${!var}"
done
if [ -n "$RIC_ADDR" ]; then
    NETFACTS["RIC_ADDR"]="$RIC_ADDR"
fi

install_misc_deps
gather_facts
setup_dpdk

# Build OCUDU
build_ocudu() {
    local ocudu_deps=(cmake make gcc g++ iperf3 ppp pkg-config libfftw3-dev
                      libmbedtls-dev libsctp-dev libyaml-cpp-dev libgtest-dev)
    sudo apt-get install -q -y "${ocudu_deps[@]}"
    cd $SRCDIR
    if [ ! -d "$CLONE_DIR" ]; then
        git clone "$REPO_URL" "$CLONE_DIR"
    fi
    cd "$CLONE_DIR"
    git -c "advice.detachedHead=false" checkout "$COMMIT_HASH"
    if [ ! -d "build" ]; then
        mkdir build && cd build
        cmake -DENABLE_DPDK=True -DENABLE_UHD=False -DASSERT_LEVEL=MINIMAL .. >> ${SRCDIR}/ocudu-cmake.log
        make -j $(nproc) >> ${SRCDIR}/ocudu-compile.log
    fi
    cd $SRCDIR
}
build_ocudu

configure_stack "$STACK"
install_gnb_config "$STACK"

# E2: the gNB service picks up extra arguments from gnb.env. Only the
# network with a RIC loads ric.yml; elsewhere the rendered copy is removed
# so that a config with unfilled macros is not left lying around.
GNB_ENV="$SRCDIR/etc/$STACK/gnb.env"
if [ -n "$RIC_ADDR" ]; then
    echo "GNB_EXTRA_ARGS=-c $SRCDIR/etc/$STACK/ric.yml" > "$GNB_ENV"
else
    rm -f "$SRCDIR/etc/$STACK/ric.yml" "$GNB_ENV"
fi

if [ $NEED_REBOOT -eq 1 ]; then
    echo "Rebooting to apply kernel command line and/or mount changes"
    sudo reboot
    sleep 3600
fi

rebind_my_ofh_ifaces

# Install the gNB systemd service (started by hand, not enabled)
sudo cp $SERVICESDIR/ocudu-gnb.service /etc/systemd/system/ocudu-gnb.service
sudo systemctl daemon-reload

exit 0
