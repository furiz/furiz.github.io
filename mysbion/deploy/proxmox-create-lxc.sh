#!/usr/bin/env bash
# Skapar en Debian-LXC för Mysbion på en Proxmox-värd och installerar allt i den.
# Kör som root i Proxmox-värdens skal (Datacenter → nod → Shell):
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/furiz/furiz.github.io/refs/heads/claude/awesome-wozniak-kvudde/mysbion/deploy/proxmox-create-lxc.sh)
#
# Ändra standardvärden med miljövariabler, t.ex.:
#   CTID=150 STORAGE=local-zfs BRIDGE=vmbr1 bash proxmox-create-lxc.sh
set -euo pipefail

CTID="${CTID:-$(pvesh get /cluster/nextid)}"
HOSTNAME="${HOSTNAME_CT:-mysbion}"
STORAGE="${STORAGE:-local-lvm}"          # där containerns disk hamnar
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"
DISK_GB="${DISK_GB:-8}"
MEMORY="${MEMORY:-1024}"
CORES="${CORES:-1}"
BRANCH="${BRANCH:-claude/awesome-wozniak-kvudde}"

command -v pct >/dev/null || { echo "Kör skriptet på Proxmox-värden (pct saknas)."; exit 1; }

echo "==> Hämtar senaste Debian-mallen"
pveam update >/dev/null
# Välj mall för värdens arkitektur (amd64/arm64) – Proxmox listar båda.
ARCH="$(dpkg --print-architecture)"
TEMPLATE="$(pveam available --section system | awk '{print $2}' | grep -E "^debian-(13|12)-standard_.*_${ARCH}\.tar\.(zst|gz|xz)$" | sort -V | tail -1)"
[ -n "$TEMPLATE" ] || { echo "Hittade ingen Debian-mall för $ARCH."; exit 1; }
echo "==> Värden är $ARCH, använder $TEMPLATE"
if ! pveam list "$TEMPLATE_STORAGE" | grep -q "$TEMPLATE"; then
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi

echo "==> Skapar LXC $CTID ($HOSTNAME) med $TEMPLATE"
pct create "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE" \
  --hostname "$HOSTNAME" \
  --cores "$CORES" --memory "$MEMORY" --swap 512 \
  --rootfs "$STORAGE:$DISK_GB" \
  --net0 "name=eth0,bridge=$BRIDGE,ip=dhcp" \
  --features nesting=1,keyctl=1 \
  --unprivileged 1 \
  --onboot 1 \
  --timezone Europe/Stockholm

pct start "$CTID"
echo "==> Väntar på nätverk i containern"
for _ in $(seq 1 30); do
  pct exec "$CTID" -- getent hosts github.com >/dev/null 2>&1 && break
  sleep 2
done

echo "==> Installerar Mysbion i containern"
pct exec "$CTID" -- env LC_ALL=C.UTF-8 LANG=C.UTF-8 bash -c "apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null"
pct exec "$CTID" -- env LC_ALL=C.UTF-8 LANG=C.UTF-8 bash -c "curl -fsSL https://raw.githubusercontent.com/furiz/furiz.github.io/refs/heads/$BRANCH/mysbion/deploy/install.sh | BRANCH=$BRANCH bash"

IP="$(pct exec "$CTID" -- hostname -I | awk '{print $1}')"
echo
echo "Klart! Container $CTID kör Mysbion på http://$IP:8090"
echo "Installationskoden för första föräldrakontot:"
pct exec "$CTID" -- grep '^BION_SETUP_CODE=' /opt/mysbion/mysbion/.env
echo
echo "Nästa steg: lägg in Cloudflare-tunnelns token med"
echo "  pct exec $CTID -- /opt/mysbion/mysbion/deploy/set-tunnel-token.sh <TOKEN>"
