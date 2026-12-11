#!/bin/bash
# Deploy an Open5GS core for one of the experiment's networks.
# Adapted from deploy-open5gs.sh in the ho-develop profile (vvdn-wrapper).
#
# Usage: deploy-open5gs.sh <cn_addr> <ue_pool_prefix>
#   cn_addr         this node's address on the network's LAN (NGAP + GTP-U)
#   ue_pool_prefix  first two octets of the /16 UE address pool, e.g. 10.45
#
# The configs in etc/open5gs are written for 192.168.1.1 and 10.45.0.0/16;
# both are rewritten here so each network gets its own addresses.

set -ex
CN_ADDR=$1
UE_POOL=$2
BINDIR=`dirname $0`
source $BINDIR/common.sh

if [ -z "$CN_ADDR" ] || [ -z "$UE_POOL" ]; then
    echo "Usage: $0 <cn_addr> <ue_pool_prefix>"
    exit 1
fi

sudo sysctl -w net.ipv4.ip_forward=1
NAT_RULE="POSTROUTING -s ${UE_POOL}.0.0/16 ! -o ogstun -j MASQUERADE"
sudo iptables -t nat -C $NAT_RULE 2>/dev/null || sudo iptables -t nat -A $NAT_RULE

if [ -f $SRCDIR/open5gs-setup-complete ]; then
    echo "setup already ran; not running again"
    exit 0
fi

sudo apt update
sudo apt install -y software-properties-common
sudo add-apt-repository -y ppa:open5gs/latest
sudo add-apt-repository -y ppa:wireshark-dev/stable
echo "wireshark-common wireshark-common/install-setuid boolean false" | sudo debconf-set-selections
sudo apt update
sudo apt install -y gnupg
curl -fsSL https://pgp.mongodb.com/server-6.0.asc | \
    sudo gpg -o /usr/share/keyrings/mongodb-server-6.0.gpg --dearmor
echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-6.0.gpg ] https://repo.mongodb.org/apt/ubuntu $(lsb_release -cs)/mongodb-org/6.0 multiverse" | \
    sudo tee /etc/apt/sources.list.d/mongodb-org-6.0.list
sudo apt update
sudo apt install -y \
    iperf3 \
    mongodb-org \
    mongodb-mongosh \
    nginx \
    tshark \
    wireshark

sudo systemctl start mongod
sudo systemctl enable mongod
sudo apt install -y open5gs
sudo cp $CFGDIR/open5gs/* /etc/open5gs/
# Per-network addresses: NGAP/GTP-U bind address and UE pool.
sudo sed -i "s/192\.168\.1\.1\b/${CN_ADDR}/g" /etc/open5gs/amf.yaml /etc/open5gs/upf.yaml
sudo sed -i "s/10\.45\.0\.1\/16/${UE_POOL}.0.1\/16/g" /etc/open5gs/smf.yaml /etc/open5gs/upf.yaml
# The open5gs package also gives the ogstun device its gateway address and
# pool route through systemd-networkd, for 10.45.0.0/16; move both to this
# network's pool, or UE traffic has no route back and the gateway does not
# answer.
OGSTUN_NETWORK=/etc/systemd/network/99-open5gs.network
if [ "$UE_POOL" != "10.45" ]; then
    sudo sed -i "s/10\.45\.0\./${UE_POOL}.0./g" $OGSTUN_NETWORK
    sudo networkctl reload
    sudo networkctl reconfigure ogstun
    sudo ip addr del 10.45.0.1/16 dev ogstun 2>/dev/null || true
fi

sudo systemctl restart open5gs-mmed
sudo systemctl restart open5gs-sgwcd
sudo systemctl restart open5gs-smfd
sudo systemctl restart open5gs-amfd
sudo systemctl restart open5gs-sgwud
sudo systemctl restart open5gs-upfd
sudo systemctl restart open5gs-hssd
sudo systemctl restart open5gs-pcrfd
sudo systemctl restart open5gs-nrfd
sudo systemctl restart open5gs-ausfd
sudo systemctl restart open5gs-udmd
sudo systemctl restart open5gs-pcfd
sudo systemctl restart open5gs-nssfd
sudo systemctl restart open5gs-bsfd
sudo systemctl restart open5gs-udrd

cd $SRCDIR
wget https://raw.githubusercontent.com/open5gs/open5gs/main/misc/db/open5gs-dbctl
chmod +x open5gs-dbctl
for i in 100 103 105 107 128 138 139; do
    imsi=$(printf "999990000000%03d" $i)
    if ./open5gs-dbctl showpretty $imsi 2>/dev/null | grep -q "$imsi"; then
        echo "UE $imsi already exists; skipping"
        continue
    fi
    ./open5gs-dbctl add_ue_with_slice $imsi 00112233445566778899aabbccddeeff 0ed47545168eafe2c39c075829a7b61f internet 1 000001 # IMSI,K,OPC
    ./open5gs-dbctl type $imsi 1  # APN type IPV4
    ./open5gs-dbctl static_ip $imsi ${UE_POOL}.0.$i
done
touch $SRCDIR/open5gs-setup-complete
