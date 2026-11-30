#!/bin/bash
# promote-migrations.sh — the "migrations" check of promote-install-test.sh.
#
#   promote-migrations.sh USER APP_DIR <sqlite|postgres> SECONDS
#
# As USER, in APP_DIR's Compose project, runs the installed image's own Prisma
# CLI in a one-off container (`prisma migrate status`), then prints its output
# and the migration lines of the app's log, with setup tokens masked. Exits 1
# unless the command finished within SECONDS, exited 0 and said the schema is
# up to date: a migration that failed, or one that was never applied, fails.
set -Eeuo pipefail

fail() {
  echo "::error::migrations: $*"
  exit 1
}

[ $# -eq 4 ] || fail "usage: promote-migrations.sh USER APP_DIR <sqlite|postgres> SECONDS"
RUN_AS="$1"
APP_DIR="$2"
DB="$3"
LIMIT="$4"
case "$DB" in sqlite | postgres) ;; *) fail "the database must be sqlite or postgres, not '$DB'" ;; esac

# redact: setup tokens masked on stdin.
# shellcheck source=scripts/ci/log-redact.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/log-redact.sh"

in_app() { sudo -u "$RUN_AS" -H bash -c "cd '$APP_DIR' && $1"; }

rc=0
out="$(timeout -k 20 "$LIMIT" sudo -u "$RUN_AS" -H bash -c \
  "cd '$APP_DIR' && docker compose run --rm -T blackvault node node_modules/prisma/build/index.js migrate status --schema prisma/$DB/schema.prisma" \
  2>&1)" || rc=$?
echo "$out" | redact | tail -n 30
echo "app log, migrate deploy:"
in_app "docker compose logs --no-color blackvault" 2>&1 | grep -iE 'migration|P30[0-9]{2}' | redact | tail -n 20 || true

if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
  fail "prisma migrate status did not finish within $LIMIT s (output above)"
fi
[ "$rc" -eq 0 ] || fail "prisma migrate status exited $rc (output above)"
grep -q "Database schema is up to date" <<<"$out" ||
  fail "prisma migrate status does not say the schema is up to date"
echo "migrations: every migration is applied ($DB)"
