#!/usr/bin/env bash
# Installerar Docker och Mysbion i en Debian-maskin/LXC och startar tjänsten.
# Körs automatiskt av proxmox-create-lxc.sh, men går också att köra direkt som root:
#   curl -fsSL https://raw.githubusercontent.com/furiz/furiz.github.io/refs/heads/claude/awesome-wozniak-kvudde/mysbion/deploy/install.sh | bash
set -euo pipefail

BRANCH="${BRANCH:-claude/awesome-wozniak-kvudde}"
DIR="${DIR:-/opt/mysbion}"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq git curl ca-certificates openssl >/dev/null

if ! command -v docker >/dev/null; then
  echo "==> Installerar Docker"
  curl -fsSL https://get.docker.com | sh >/dev/null
fi

if [ -d "$DIR/.git" ]; then
  echo "==> Uppdaterar koden i $DIR"
  git -C "$DIR" fetch -q origin "$BRANCH"
  git -C "$DIR" checkout -q "$BRANCH"
  git -C "$DIR" pull -q --ff-only origin "$BRANCH"
else
  echo "==> Hämtar koden till $DIR"
  git clone -q --depth 1 --branch "$BRANCH" https://github.com/furiz/furiz.github.io.git "$DIR"
fi

cd "$DIR/mysbion"
if [ ! -f .env ]; then
  cp .env.example .env
  sed -i "s/^BION_SETUP_CODE=.*/BION_SETUP_CODE=$(openssl rand -hex 12)/" .env
  chmod 600 .env
  echo "==> Skapade .env med en slumpad installationskod"
fi
chmod +x deploy/*.sh

# Starta bara PocketBase tills en tunnel-token finns.
if grep -q '^CLOUDFLARE_TUNNEL_TOKEN=.\+' .env; then
  docker compose up -d --build
else
  docker compose up -d --build mysbion
fi
docker compose ps
