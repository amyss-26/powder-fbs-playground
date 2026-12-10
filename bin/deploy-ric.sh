#!/usr/bin/bash
# Deploy the O-RAN SC near-RT RIC (docker compose packaging from the
# oran-sc-ric repo) and the example KPM monitor xApp service.
# Adapted from deploy-srsoscric.sh in the ocudu-osc-ric profile.
#
# Usage: deploy-ric.sh <repo_url> <commit_hash>

set -ex
REPO_URL=$1
COMMIT_HASH=$2

BINDIR=$(dirname $0)
source $BINDIR/common.sh

RIC_DIR=$SRCDIR/oran-sc-ric
E2_SCTP_PORT=36421

if [ -z "$REPO_URL" ] || [ -z "$COMMIT_HASH" ]; then
  echo "Usage: $0 <repo_url> <commit_hash>"
  exit 1
fi

if [ ! -f $SRCDIR/ric-setup-complete ]; then
  sudo DEBIAN_FRONTEND=noninteractive apt update && sudo apt install -y \
    apt-transport-https \
    ca-certificates \
    docker.io \
    docker-compose-v2 \
    gnupg \
    lsb-release \
    python3-pip \
    software-properties-common \
    curl

  sudo add-apt-repository -y ppa:wireshark-dev/stable
  echo "wireshark-common wireshark-common/install-setuid boolean false" | sudo debconf-set-selections

  sudo DEBIAN_FRONTEND=noninteractive apt update && sudo apt install -y \
      wireshark \
      tshark

  sudo systemctl enable docker
  sudo usermod -aG docker $(id -un)

  if [ ! -d "$RIC_DIR" ]; then
    git clone "$REPO_URL" "$RIC_DIR"
  fi
  cd "$RIC_DIR"
  git -c "advice.detachedHead=false" checkout "$COMMIT_HASH"

  # The gNB's E2 agent runs on another node, so the E2 termination's SCTP
  # port has to be published on this host. Upstream ships that mapping
  # commented out; add it with an override unless the checked-out compose
  # file already publishes it.
  if ! sudo docker compose config | grep -q "published: \"\?${E2_SCTP_PORT}\"\?"; then
    cat > docker-compose.override.yml <<EOF
services:
  e2term:
    ports:
      - "${E2_SCTP_PORT}:${E2_SCTP_PORT}/sctp"
EOF
  fi

  sudo docker compose build

  touch $SRCDIR/ric-setup-complete
fi

# Everything below runs on every boot.
sudo modprobe sctp || true
cd "$RIC_DIR"
sudo docker compose up -d

# Example KPM monitor xApp: waits for the gNB's E2 node, then subscribes.
sudo cp $SERVICESDIR/kpimon-xapp.service /etc/systemd/system/kpimon-xapp.service
sudo systemctl daemon-reload
sudo systemctl enable kpimon-xapp.service
sudo systemctl restart kpimon-xapp.service

exit 0
