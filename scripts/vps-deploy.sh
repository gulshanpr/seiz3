#!/usr/bin/env bash
# Ship this working tree to the VPS (seiz3.xyz): copy the code, build the images there, swap the containers.
#
#   pnpm vps:deploy          # or scripts/vps-deploy.sh
#
# The old version keeps serving while the images build (a few minutes); the swap itself takes seconds.
# Builds run on the VPS: it's x86_64 and this Mac is arm64. One image at a time, to stay inside its 4 GB (+2 GB swap).
#
# What goes up: the code, .env.local (the keys) and the deployment address files. What stays on the VPS:
#   deployments/  the stack's runtime state (watch files, feed cache, bot hold, logs): only the address files are replaced
#   cloudflared/  the tunnel's credentials + config (exists only there)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
# an SSH alias from ~/.ssh/config (HostName, User, IdentityFile), so the server's address stays out of the repo:
#   Host seiz3-vps
#     HostName <vps ip>
#     User ubuntu
#     IdentityFile ~/.ssh/seiz3_vps
HOST=${VPS_HOST:-seiz3-vps}
DIR=seiz3 # on the VPS, under ~
ADDRESS_FILES=(base-sepolia.json base-sepolia-infra.json)

echo "== copying code to $HOST:~/$DIR"
# --delete removes files deleted here, but never touches excluded paths on the VPS (deployments/, cloudflared/)
rsync -az --delete -e ssh \
  --exclude node_modules --exclude .git --exclude /contracts --exclude .next --exclude dist --exclude '*.tsbuildinfo' \
  --exclude 'packages/*/.env*' --exclude /guest_ed25519 --exclude /FOR_GUEST.txt \
  --exclude /analysis --exclude /docs --exclude /mocks --exclude /research \
  --exclude /.agents --exclude /.claude --exclude /skills-lock.json \
  --exclude /deployments --exclude /cloudflared \
  "$ROOT/" "$HOST:$DIR/"
(cd "$ROOT/deployments" && rsync -az -e ssh "${ADDRESS_FILES[@]}" "$HOST:$DIR/deployments/")

ssh "$HOST" "DIR=$DIR ADDRESS_FILES='${ADDRESS_FILES[*]}' bash -s" <<'REMOTE'
set -euo pipefail
cd ~/"$DIR"
C="docker compose -f docker-compose.base.yml -f docker-compose.vps.yml"

# risk-engine's image is the one relayer/keeper/bots/api share; web has its own
for s in risk-engine web; do
  echo "== building $s"
  $C build "$s" 2>&1 | tail -20
done

echo "== restarting changed containers"
$C up -d --no-build --remove-orphans
docker image prune -f >/dev/null # the previous version's now-untagged images
$C ps --format '{{.Service}}\t{{.Status}}'
REMOTE

echo "== checking through Cloudflare"
for u in https://seiz3.xyz/ https://api.seiz3.xyz/health; do
  curl -fsS -m 20 --retry 12 --retry-delay 5 --retry-all-errors -o /dev/null -w "$u -> %{http_code}\n" "$u" \
    || echo "$u -> FAILED (logs: pnpm vps:logs)"
done
