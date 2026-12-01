#!/usr/bin/env bash
# join-worker.sh — Provider-agnostic Nomad+Podman worker bootstrap over Tailscale.
#
# Works identically on AWS EC2 (user_data), Hetzner, Proxmox, or ephemeral runtimes.
# Zero credentials are stored on disk: Nomad Variables inject all runtime secrets
# directly into task containers at /secrets/.
#
# Usage:
#   # Persistent host (interactive Tailscale login):
#   sudo NOMAD_SERVER="100.119.245.122" bash join-worker.sh
#
#   # Ephemeral / automated host (unattended Tailscale auth key):
#   sudo TAILSCALE_AUTHKEY="tskey-auth-..." NOMAD_SERVER="100.119.245.122" NODE_CLASS="compute" bash join-worker.sh
#
# Optional environment variables:
#   NOMAD_SERVER      Nomad server IP/hostname (default: 100.119.245.122)
#   NOMAD_VER         Nomad version (default: 2.1.1)
#   PODMAN_DRV_VER    nomad-driver-podman version (default: 0.6.6)
#   NODE_CLASS        Nomad client node_class (default: compute)
#   NODE_NAME         Nomad client & Tailscale hostname (default: $(hostname -s))
#   DATACENTER        Nomad datacenter (default: homelab)
#   TAILSCALE_AUTHKEY Optional Tailscale auth key for unattended/ephemeral join
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: join-worker.sh must be run as root." >&2
  exit 1
fi

NOMAD_SERVER="${NOMAD_SERVER:-100.119.245.122}"
NOMAD_VER="${NOMAD_VER:-2.1.1}"
PODMAN_DRV_VER="${PODMAN_DRV_VER:-0.6.6}"
NODE_CLASS="${NODE_CLASS:-compute}"
NODE_NAME="${NODE_NAME:-$(hostname -s)}"
DATACENTER="${DATACENTER:-homelab}"
TAILSCALE_AUTHKEY="${TAILSCALE_AUTHKEY:-}"

case "$(uname -m)" in
  x86_64|amd64)  ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *)
    echo "ERROR: Unsupported architecture: $(uname -m)" >&2
    exit 1
    ;;
esac

echo "[1/5] Installing Tailscale + Podman..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl unzip podman uidmap slirp4netns fuse-overlayfs >/dev/null
if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL https://tailscale.com/install.sh | sh >/dev/null
fi

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
else
  if ! pgrep -x tailscaled >/dev/null 2>&1; then
    tailscaled --tun=userspace-networking --socks5-server=localhost:1055 >/var/log/tailscaled.log 2>&1 &
    sleep 3
  fi
fi

if [ -n "$TAILSCALE_AUTHKEY" ]; then
  tailscale up --authkey="$TAILSCALE_AUTHKEY" --hostname="$NODE_NAME" --accept-routes
else
  tailscale up --hostname="$NODE_NAME" --accept-routes
fi

echo "[2/5] Installing Nomad v${NOMAD_VER} + nomad-driver-podman v${PODMAN_DRV_VER} (${ARCH})..."
mkdir -p /opt/nomad/plugins /etc/nomad.d /var/lib/nomad /home/t/.cache/yaaihh-eval/{uv,pip,cargo,npm,bun}
curl -fsSL "https://releases.hashicorp.com/nomad/${NOMAD_VER}/nomad_${NOMAD_VER}_linux_${ARCH}.zip" -o /tmp/nomad.zip
unzip -qo /tmp/nomad.zip -d /usr/local/bin
rm -f /tmp/nomad.zip
curl -fsSL "https://releases.hashicorp.com/nomad-driver-podman/${PODMAN_DRV_VER}/nomad-driver-podman_${PODMAN_DRV_VER}_linux_${ARCH}.zip" -o /tmp/podman-drv.zip
unzip -qo /tmp/podman-drv.zip -d /opt/nomad/plugins
rm -f /tmp/podman-drv.zip

echo "[3/5] Configuring insecure Zot registry (${NOMAD_SERVER}:5000), agent bundle & Podman socket..."
mkdir -p /etc/containers /run/podman /home/t/.local/opt/yaaihh-agent-bundle
if [ ! -f /home/t/.local/opt/yaaihh-agent-bundle/tb_agent_entry.py ]; then
  echo "  fetching yaaihh-agent-bundle from http://${NOMAD_SERVER}:9009/agent-bundle.tar.gz..."
  curl -fsSL "http://${NOMAD_SERVER}:9009/agent-bundle.tar.gz" | tar -xz -C /home/t/.local/opt/yaaihh-agent-bundle
  chmod -R a+rX /home/t/.local/opt/yaaihh-agent-bundle
fi
cat > /etc/containers/registries.conf <<EOF
unqualified-search-registries = ["docker.io"]
[[registry]]
location = "${NOMAD_SERVER}:5000"
insecure = true
EOF

if [ -d /run/systemd/system ] && systemctl list-unit-files podman.socket >/dev/null 2>&1; then
  systemctl enable --now podman.socket >/dev/null 2>&1 || true
fi
if [ ! -S /run/podman/podman.sock ]; then
  podman system service --time=0 unix:///run/podman/podman.sock >/var/log/podman.log 2>&1 &
  sleep 2
fi

echo "[4/5] Writing Nomad client config (node_class = ${NODE_CLASS})..."
cat > /etc/nomad.d/client.hcl <<EOF
datacenter = "${DATACENTER}"
data_dir   = "/var/lib/nomad"
plugin_dir = "/opt/nomad/plugins"
name       = "${NODE_NAME}"

client {
  enabled    = true
  node_class = "${NODE_CLASS}"
  servers    = ["${NOMAD_SERVER}:4647"]
  options = {
    "driver.allowlist" = "podman"
  }
}

plugin "nomad-driver-podman" {
  config {
    socket_path = "unix:///run/podman/podman.sock"
    volumes {
      enabled = true
    }
  }
}
EOF

echo "[5/5] Starting Nomad client — joining ${NOMAD_SERVER}:4647..."
exec nomad agent -config=/etc/nomad.d/client.hcl
