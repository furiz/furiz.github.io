#!/usr/bin/env bash
# Sparar Cloudflare-tunnelns token i .env och startar tunneln.
#   ./set-tunnel-token.sh eyJhIjoi...
set -euo pipefail
TOKEN="${*:-}"
[ -n "$TOKEN" ] || { echo "Användning: $0 <tunnel-token>"; exit 1; }
# Klistrade man in hela kommandot från Cloudflare? Plocka ut själva token.
TOKEN="${TOKEN##* }"   # sista ordet = själva token

cd "$(dirname "$0")/.."
if grep -q '^CLOUDFLARE_TUNNEL_TOKEN=' .env; then
  sed -i "s|^CLOUDFLARE_TUNNEL_TOKEN=.*|CLOUDFLARE_TUNNEL_TOKEN=$TOKEN|" .env
else
  echo "CLOUDFLARE_TUNNEL_TOKEN=$TOKEN" >> .env
fi
docker compose up -d
sleep 5
docker compose logs --tail 20 cloudflared
