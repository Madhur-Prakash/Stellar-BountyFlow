#!/usr/bin/env bash
# Keep the marketplace stocked: when seeded bounties have run out, delete the expired seeded ones and re-run the
# seed, which recreates them with deadlines counted from today.
#
# Usage (from cron, or by hand):
#   scripts/refresh-seed-bounties.sh [--force] [--dry-run]
#
# It acts only when one of these holds, so a frequent schedule is harmless:
#   - fewer than MIN_AVAILABLE seeded bounties are still open with a deadline in the future, or
#   - at least EXPIRED_PERCENT % of the seeded bounties have expired or passed their deadline.
#
# Only seeded bounties (metadata ? 'seed_key') are ever deleted, and only those with no escrow, blockchain
# transaction, payment or attestation. Bounties real users created, and anything with chain history, are never
# touched (the database also refuses: those foreign keys are ON DELETE RESTRICT).
#
# Environment (all optional; DATABASE_URL and REDIS_URL are read from the repository .env when unset):
#   MIN_AVAILABLE, EXPIRED_PERCENT, BACKUP, BACKUP_RETENTION_DAYS, PYTHON override the SETTINGS block for one run
#   LOG_FILE=<repo>/logs/refresh-seed-bounties.log
#
# Example crontab line (every 6 hours):
#   0 */6 * * * /home/madhur/stellar-bountyflow/scripts/refresh-seed-bounties.sh >/dev/null 2>&1

set -euo pipefail

# ==================================== SETTINGS — edit these ====================================
# Refresh when fewer than this many seeded bounties are still open with a future deadline.
DEFAULT_MIN_AVAILABLE=10
# ...or when at least this percentage of the seeded bounties have expired.
DEFAULT_EXPIRED_PERCENT=70
# 1 = take a database backup before deleting anything, 0 = skip it.
DEFAULT_BACKUP=1
# How many days of this script's backups to keep.
DEFAULT_BACKUP_RETENTION_DAYS=14
# Python of the backend virtualenv (run `which python` with the venv active). Empty = backend/.venv.
DEFAULT_PYTHON=""
# ================================================================================================

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FORCE=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

# The settings above, unless overridden for one run through the environment.
MIN_AVAILABLE="${MIN_AVAILABLE:-$DEFAULT_MIN_AVAILABLE}"
EXPIRED_PERCENT="${EXPIRED_PERCENT:-$DEFAULT_EXPIRED_PERCENT}"
BACKUP="${BACKUP:-$DEFAULT_BACKUP}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-$DEFAULT_BACKUP_RETENTION_DAYS}"
PYTHON="${PYTHON:-${DEFAULT_PYTHON:-$ROOT/backend/.venv/bin/python}}"
[ -x "$PYTHON" ] || { echo "Python not found at $PYTHON — set DEFAULT_PYTHON at the top of this script" >&2; exit 1; }
LOG_FILE="${LOG_FILE:-$ROOT/logs/refresh-seed-bounties.log}"
mkdir -p "$(dirname "$LOG_FILE")"

log() { echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*" | tee -a "$LOG_FILE"; }

env_value() { grep -E "^$1=" "$ROOT/.env" 2>/dev/null | tail -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }
DATABASE_URL="${DATABASE_URL:-$(env_value DATABASE_URL)}"
REDIS_URL="${REDIS_URL:-$(env_value REDIS_URL)}"
[ -n "$DATABASE_URL" ] || { log "DATABASE_URL is not set (environment or .env)"; exit 1; }
PGURL="${DATABASE_URL/+psycopg/}"

# One run at a time, even if cron fires again while the seed is still going.
exec 9>"/tmp/bountyflow-refresh-seed.lock"
flock -n 9 || { log "another run is in progress; skipping"; exit 0; }

sql() { psql "$PGURL" -v ON_ERROR_STOP=1 -tAX -c "$1"; }

# Seeded bounties that may be deleted: expired or past their deadline, with no money or chain history.
STALE="
  b.metadata ? 'seed_key'
  AND (b.status = 'EXPIRED' OR coalesce(b.application_deadline, b.completion_deadline) < now())
  AND NOT EXISTS (SELECT 1 FROM bountyflow_bounty_escrows e WHERE e.bounty_id = b.id)
  AND NOT EXISTS (SELECT 1 FROM bountyflow_blockchain_transactions t WHERE t.bounty_id = b.id)
  AND NOT EXISTS (SELECT 1 FROM bountyflow_payment_records p WHERE p.bounty_id = b.id)
  AND NOT EXISTS (SELECT 1 FROM bountyflow_completion_attestations a WHERE a.bounty_id = b.id)"

IFS='|' read -r SEEDED AVAILABLE EXPIRED DELETABLE < <(sql "
  SELECT count(*) FILTER (WHERE b.metadata ? 'seed_key'),
         count(*) FILTER (WHERE b.metadata ? 'seed_key' AND b.status = 'OPEN'
                          AND coalesce(b.application_deadline, b.completion_deadline, now() + interval '1 day') > now()),
         count(*) FILTER (WHERE b.metadata ? 'seed_key'
                          AND (b.status = 'EXPIRED' OR coalesce(b.application_deadline, b.completion_deadline) < now())),
         count(*) FILTER (WHERE $STALE)
  FROM bountyflow_bounties b;")

log "seeded=$SEEDED available=$AVAILABLE expired=$EXPIRED deletable=$DELETABLE"

NEEDED=0
if [ "$FORCE" -eq 1 ]; then
  NEEDED=1
elif [ "$AVAILABLE" -lt "$MIN_AVAILABLE" ]; then
  NEEDED=1
elif [ "$SEEDED" -gt 0 ] && [ $((EXPIRED * 100)) -ge $((SEEDED * EXPIRED_PERCENT)) ]; then
  NEEDED=1
fi

if [ "$NEEDED" -eq 0 ]; then
  log "enough bounties are available; nothing to do"
  exit 0
fi
if [ "$DRY_RUN" -eq 1 ]; then
  log "dry run: would delete $DELETABLE expired seeded bounties and re-run the seed"
  exit 0
fi

if [ "$BACKUP" = "1" ] && [ "$DELETABLE" -gt 0 ]; then
  log "backing up the database"
  "$ROOT/scripts/backup-db.sh" --database-url "$DATABASE_URL" --retention-days "$BACKUP_RETENTION_DAYS" >>"$LOG_FILE" 2>&1
fi

if [ "$DELETABLE" -gt 0 ]; then
  DELETED=$(psql "$PGURL" -v ON_ERROR_STOP=1 -tAX -c "
    WITH gone AS (DELETE FROM bountyflow_bounties b WHERE $STALE RETURNING 1) SELECT count(*) FROM gone;")
  log "deleted $DELETED expired seeded bounties"
fi

log "running the seed"
(cd "$ROOT/backend" && "$PYTHON" -m app.scripts.seed) >>"$LOG_FILE" 2>&1

# Drop cached marketplace pages and public stats so the new bounties show immediately.
if [ -n "$REDIS_URL" ] && command -v redis-cli >/dev/null 2>&1; then
  redis-cli -u "$REDIS_URL" INCR bountyflow:v1:gen:bounties >/dev/null || log "could not bump the bounty cache"
  redis-cli -u "$REDIS_URL" DEL bountyflow:v1:stats:public >/dev/null || true
fi

AVAILABLE_NOW=$(sql "SELECT count(*) FROM bountyflow_bounties b WHERE b.metadata ? 'seed_key' AND b.status = 'OPEN'
  AND coalesce(b.application_deadline, b.completion_deadline, now() + interval '1 day') > now();")
log "done: $AVAILABLE_NOW seeded bounties now open"
