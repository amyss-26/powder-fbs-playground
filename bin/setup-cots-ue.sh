#!/bin/bash
# Set up a COTS UE node (Quectel module): stock iperf3, the quectel-CM
# service for the given DNN and the udhcpc script it uses.
# Reduced from setup-cots-ue.sh in the ho-develop profile (vvdn-wrapper).
set -ex
BINDIR=`dirname $0`
source $BINDIR/common.sh

if [ $# -eq 0 ] || [ $# -gt 1 ]; then
    echo "usage: $0 [dnn]"
    exit 1
fi
DNN=$1

install_ue_deps () {
    sudo apt update && sudo apt install -y --no-install-recommends \
      iperf3
}

update_udhcpc_script () {
    sudo cp $BINDIR/default.script /etc/udhcpc/default.script
    sudo chmod +x /etc/udhcpc/default.script
}

maybe_add_quectel_cm () {
    if ! test -f /etc/systemd/system/quectel-cm.service; then
        echo "Configuring UE for DNN $DNN"
        sudo cp $SERVICESDIR/quectel-cm.service /etc/systemd/system/quectel-cm.service
        sudo sed -i "s/internet/$DNN/" /etc/systemd/system/quectel-cm.service
        update_udhcpc_script
        sudo systemctl daemon-reload
        # sudo systemctl enable quectel-cm
        # sudo systemctl restart quectel-cm
    fi
}

install_ue_deps
maybe_add_quectel_cm
