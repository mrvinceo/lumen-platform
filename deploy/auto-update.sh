#!/usr/bin/env bash
# Redeploys Lumen when GitHub's main branch has new commits. Run it from cron every few minutes (see docs/deploy.md):
#   */5 * * * * /home/lumen/lumen-platform/deploy/auto-update.sh >> /home/lumen/auto-update.log 2>&1
#
# Each run: fetch main; if it moved, back up, fast-forward, build the images one at a time, restart, health-check.
# A failed build leaves the running version untouched, and that commit isn't retried until a newer one arrives
# (or you delete .auto-update-failed).
# Pause it with:  touch ~/lumen-platform/.no-auto-update
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BRANCH="${LUMEN_BRANCH:-main}"
FAILED_MARK="$ROOT/.auto-update-failed"
# The commit that is actually running. Compared instead of HEAD, so a run that stopped half-way can't leave the
# checkout ahead of what's deployed and make later runs think there's nothing to do.
DEPLOYED="$ROOT/.deployed-commit"
export COMPOSE_FILE="${COMPOSE_FILE:-deploy/docker-compose.prod.yml}"
compose=(docker compose --env-file deploy/.env.production)

log() { echo "$(date '+%F %T') $*"; }

[ -e "$ROOT/.no-auto-update" ] && exit 0

# One run at a time: a build can take longer than the cron interval.
exec 9> "${TMPDIR:-/tmp}/lumen-auto-update.lock"
flock -n 9 || exit 0

git fetch --quiet origin "$BRANCH"
new="$(git rev-parse "origin/$BRANCH")"
if [ -s "$DEPLOYED" ]; then old="$(cat "$DEPLOYED")"; else old="$(git rev-parse HEAD)"; fi
[ "$old" = "$new" ] && exit 0

# Don't rebuild a commit that already failed; wait for the next one.
if [ -f "$FAILED_MARK" ] && [ "$(cat "$FAILED_MARK")" = "$new" ]; then exit 0; fi

subject="$(git log -1 --format=%s "$new")"
log "update found: ${old:0:7} -> ${new:0:7} ($subject)"

if ! git merge-base --is-ancestor HEAD "$new"; then
  log "can't fast-forward (local commits or edited files on the server?); not updating. Check 'git status'."
  echo "$new" > "$FAILED_MARK"
  exit 1
fi

# Migrations may change the database, so take a backup first.
if ! "$ROOT/deploy/backup.sh"; then
  log "backup failed; not updating"
  exit 1
fi

git merge --quiet --ff-only "$new"

# One image at a time keeps memory use low enough for a 2 GB Droplet.
for service in api worker; do
  if ! "${compose[@]}" build --quiet "$service"; then
    log "build of $service failed for ${new:0:7}; the previous version is still running"
    echo "$new" > "$FAILED_MARK"
    git reset --quiet --hard "$old" || true
    exit 1
  fi
done

# Runs the migrate service first, then restarts api and worker on the new images.
"${compose[@]}" up -d --quiet-pull
echo "$new" > "$DEPLOYED"
rm -f "$FAILED_MARK"

healthy=no
for _ in $(seq 1 30); do
  if "${compose[@]}" exec -T api node -e \
    "fetch('http://localhost:3000/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
    healthy=yes
    break
  fi
  sleep 2
done

if [ "$healthy" = yes ]; then
  log "deployed ${new:0:7}: $subject"
else
  log "deployed ${new:0:7} but the health check failed; see: docker compose logs --tail 100 api"
fi

# Old images and build cache would otherwise fill the disk over time.
docker image prune -f > /dev/null
docker builder prune -f --filter until=168h > /dev/null
[ "$healthy" = yes ]
