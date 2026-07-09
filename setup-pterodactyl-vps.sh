#!/usr/bin/env bash
#
# setup-pterodactyl-vps.sh
#
# Hardened one-shot setup for a fresh Ubuntu VPS that will run Pterodactyl
# Wings + Minecraft servers inside Docker.
#
# Fixes the three issues that commonly break Pterodactyl on low-MTU VPSes:
#   1. Docker bridge MTU mismatch with the host NIC
#   2. UFW blocking forwarded container traffic
#   3. Broken bandwidth limiters interfering with container networking
#
# Usage (as root):
#   curl -fsSL https://raw.githubusercontent.com/AnAverageBeing/pterodactyl-vps-setup/main/setup-pterodactyl-vps.sh | bash
#   # or download, review, then run:
#   bash setup-pterodactyl-vps.sh
#

set -euo pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

# Ports you expect to need. Adjust to match your DDoS provider / firewall panel.
# The example below matches a typical Minecraft + Pterodactyl + web setup.
ALLOW_TCP_PORTS=(22 80 443 2022 8080 25565 25566 25567)
ALLOW_UDP_PORTS=(25565 25566 25567 19132)

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN: $*" >&2; }

get_host_mtu() {
    # Pick the default route interface and report its MTU.
    local iface
    iface=$(ip route | awk '/^default/ {print $5; exit}')
    if [[ -z "$iface" ]]; then
        warn "Could not determine default route interface; assuming MTU 1500"
        echo 1500
        return
    fi
    local mtu
    mtu=$(ip link show "$iface" | awk '/mtu / {print $2}' | head -1)
    if [[ -z "$mtu" ]]; then
        warn "Could not read MTU for $iface; assuming MTU 1500"
        echo 1500
        return
    fi
    echo "$mtu"
}

# -----------------------------------------------------------------------------
# 0. Preflight
# -----------------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root." >&2
    exit 1
fi

if ! grep -qiE 'ubuntu|debian' /etc/os-release; then
    warn "This script is tested on Ubuntu/Debian. Continuing anyway..."
fi

HOST_MTU=$(get_host_mtu)
log "Detected host NIC MTU: $HOST_MTU"

# -----------------------------------------------------------------------------
# 1. Disable broken bandwidth limiters if present
# -----------------------------------------------------------------------------

if systemctl list-unit-files | grep -qE '^bandwidth\.service'; then
    log "Found bandwidth.service; stopping and disabling it."
    systemctl stop bandwidth || true
    systemctl disable bandwidth || true
    pkill -9 bandwidthd || true
    tc qdisc del dev ifb0 root 2>/dev/null || true
    ip link set ifb0 down 2>/dev/null || true
    ip link delete ifb0 2>/dev/null || true
fi

# -----------------------------------------------------------------------------
# 2. System packages
# -----------------------------------------------------------------------------

log "Updating package index..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y \
    apt-transport-https \
    ca-certificates \
    curl \
    gnupg \
    lsb-release \
    software-properties-common \
    jq \
    ufw \
    sqlite3 \
    unzip \
    git

# -----------------------------------------------------------------------------
# 3. Install Docker CE
# -----------------------------------------------------------------------------

if ! command -v docker &>/dev/null; then
    log "Installing Docker CE..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
      https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
    log "Docker already installed."
fi

# -----------------------------------------------------------------------------
# 4. Configure Docker MTU to match the host NIC
# -----------------------------------------------------------------------------

log "Configuring Docker daemon MTU to $HOST_MTU..."
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<EOF
{
  "mtu": ${HOST_MTU},
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF

systemctl restart docker
sleep 2

# -----------------------------------------------------------------------------
# 5. Configure UFW for Docker + Pterodactyl
# -----------------------------------------------------------------------------

log "Configuring UFW..."

# Allow forwarding/routed traffic so containers can reach the internet.
ufw default allow routed
ufw default deny incoming
ufw default allow outgoing

# Apply rules for requested ports.
for port in "${ALLOW_TCP_PORTS[@]}"; do
    ufw allow "${port}/tcp" || true
done
for port in "${ALLOW_UDP_PORTS[@]}"; do
    ufw allow "${port}/udp" || true
done

# Make UFW aware of Docker NAT. Without these rules, UFW drops forwarded
# container traffic even when DEFAULT_FORWARD_POLICY is ACCEPT.
if ! grep -q 'pterodactyl0' /etc/ufw/before.rules 2>/dev/null; then
    log "Adding Docker NAT rules to /etc/ufw/before.rules..."
    cp /etc/ufw/before.rules /etc/ufw/before.rules.bak."$(date +%s)"
    cat > /tmp/ufw_nat_rules.txt <<'NAT'
*nat
:POSTROUTING ACCEPT [0:0]
-A POSTROUTING -s 172.17.0.0/16 ! -o docker0 -j MASQUERADE
-A POSTROUTING -s 172.18.0.0/16 ! -o pterodactyl0 -j MASQUERADE
COMMIT
NAT
    sed -i '/^\*filter/e cat /tmp/ufw_nat_rules.txt' /etc/ufw/before.rules
fi

# Ensure forward policy is ACCEPT in /etc/default/ufw as well.
sed -i 's/DEFAULT_FORWARD_POLICY="DROP"/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw || true

ufw --force reload

# -----------------------------------------------------------------------------
# 6. Create Pterodactyl Docker network with correct MTU
# -----------------------------------------------------------------------------

log "Creating pterodactyl_nw (MTU $HOST_MTU)..."
docker network rm pterodactyl_nw 2>/dev/null || true
docker network create \
    --driver bridge \
    --opt "com.docker.network.bridge.name=pterodactyl0" \
    --subnet 172.18.0.0/16 \
    --opt "com.docker.network.driver.mtu=${HOST_MTU}" \
    pterodactyl_nw

# -----------------------------------------------------------------------------
# 7. Create pterodactyl system user for Wings
# -----------------------------------------------------------------------------

if ! id pterodactyl &>/dev/null; then
    log "Creating pterodactyl system user..."
    useradd -r -s /usr/sbin/nologin -m -d /var/lib/pterodactyl pterodactyl
fi
usermod -aG docker pterodactyl 2>/dev/null || true

# -----------------------------------------------------------------------------
# 8. Install Wings binary (latest stable)
# -----------------------------------------------------------------------------

log "Installing Pterodactyl Wings..."
mkdir -p /usr/local/bin /etc/pterodactyl /var/log/pterodactyl /var/lib/pterodactyl

WINGS_LATEST=$(curl -fsSL https://api.github.com/repos/pterodactyl/wings/releases/latest | jq -r '.assets[] | select(.name | test("linux_amd64")) | .browser_download_url' | head -1)
if [[ -z "$WINGS_LATEST" ]]; then
    warn "Could not determine latest Wings release URL."
else
    curl -fsSL -o /usr/local/bin/wings "$WINGS_LATEST"
    chmod +x /usr/local/bin/wings
    log "Wings installed: $(wings --version 2>/dev/null || true)"
fi

# -----------------------------------------------------------------------------
# 9. systemd service for Wings
# -----------------------------------------------------------------------------

cat > /etc/systemd/system/wings.service <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.target network-online.target
Wants=network-online.target

[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=600

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable wings

# -----------------------------------------------------------------------------
# 10. Summary
# -----------------------------------------------------------------------------

cat <<EOF

================================================================================
  VPS network/Docker baseline configured successfully.
================================================================================

Host NIC MTU detected : ${HOST_MTU}
Docker daemon MTU     : ${HOST_MTU}
pterodactyl_nw MTU    : ${HOST_MTU}
UFW routed policy     : ACCEPT
Bandwidth limiter     : disabled if previously present
Wings binary          : /usr/local/bin/wings
Wings service         : enabled (not started yet)

Next steps:
  1. Place your Wings configuration in /etc/pterodactyl/config.yml
     (copy it from the Panel's Nodes page).
  2. Run: systemctl start wings
  3. In the Panel, create a server allocation whose port matches the one
     forwarded by your DDoS provider (e.g., 25565, 25566, or 25567).
  4. Create the Minecraft server. On first start, accept the EULA either
     in the panel or by creating eula.txt with "eula=true".

If you reinstall a bandwidth limiter later, verify it does NOT set container
veth MTU above ${HOST_MTU} and does NOT drop Java TLS packets.
================================================================================
EOF
