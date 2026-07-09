# Pterodactyl VPS Setup

Hardened one-shot setup script for a fresh Ubuntu VPS that will run
**Pterodactyl Wings + Minecraft servers inside Docker**.

## What it fixes

This script prevents the three issues that commonly break Pterodactyl on
budget / DDoS-protected VPSes:

1. **Docker bridge MTU mismatch** with the host NIC (Java HTTPS/TLS timeouts).
2. **UFW blocking forwarded container traffic** (containers cannot reach internet).
3. **Broken bandwidth limiters** interfering with container networking.

## Usage

```bash
# Download, review, then run as root
curl -fsSL https://raw.githubusercontent.com/AnAverageBeing/pterodactyl-vps-setup/main/setup-pterodactyl-vps.sh -o setup-pterodactyl-vps.sh
nano setup-pterodactyl-vps.sh
sudo bash setup-pterodactyl-vps.sh
```

## What it installs

- Docker CE with daemon MTU matched to host NIC
- UFW with Docker-safe forwarding rules
- Pterodactyl `pterodactyl_nw` network with correct MTU
- Pterodactyl Wings binary and systemd service
- Removes/disables misbehaving bandwidth limiters if present

## After running

1. Place Wings config from the Panel into `/etc/pterodactyl/config.yml`.
2. Start Wings: `systemctl start wings`
3. In the Panel, create a server allocation matching the port your DDoS
   provider forwards (e.g., `25565`, `25566`, or `25567`).
4. Accept the Minecraft EULA on first start.

## License

MIT
