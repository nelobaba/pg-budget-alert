#!/usr/bin/env bash
# Runs the SQL migrations against a throwaway local PostgreSQL with stubbed
# aws_lambda/aws_commons extensions, then executes assertions.sql.
# Needs PostgreSQL server binaries (initdb, pg_ctl) on PATH or in $PG_BIN.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# initdb needs the server binary (`postgres`) in the same directory. Homebrew's
# libpq puts a client-only initdb on PATH, so look for a full server install.
find_pg_bin() {
  local dir
  if command -v postgres >/dev/null; then dirname "$(command -v postgres)"; return; fi
  for dir in /opt/homebrew/opt/postgresql@*/bin /usr/local/opt/postgresql@*/bin \
             /usr/lib/postgresql/*/bin /Applications/Postgres.app/Contents/Versions/latest/bin; do
    [[ -x "$dir/postgres" && -x "$dir/initdb" ]] && { echo "$dir"; return; }
  done
}
PG_BIN="${PG_BIN:-$(find_pg_bin)}"
if [[ -z "$PG_BIN" || ! -x "$PG_BIN/postgres" ]]; then
  echo "No PostgreSQL server found (need postgres + initdb in one directory)." >&2
  echo "Install one (e.g. brew install postgresql@16) or set PG_BIN=/path/to/postgres/bin." >&2
  exit 1
fi
PORT="${PGTEST_PORT:-55432}"
DATA="$(mktemp -d)"
SOCK="$(mktemp -d)"
LAMBDA_ARN="arn:aws:lambda:us-east-1:111122223333:function:budget-alert-mailer"

cleanup() {
  "$PG_BIN/pg_ctl" -D "$DATA" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$DATA" "$SOCK"
}
trap cleanup EXIT

"$PG_BIN/initdb" -D "$DATA" -U postgres -A trust >/dev/null
"$PG_BIN/pg_ctl" -D "$DATA" -l "$DATA/server.log" -w \
  -o "-p $PORT -k $SOCK -c listen_addresses=''" start >/dev/null

psql_run() { PGOPTIONS='-c client_min_messages=warning' "$PG_BIN/psql" -h "$SOCK" -p "$PORT" -U postgres -d litellm -X -q -v ON_ERROR_STOP=1 "$@"; }

"$PG_BIN/createdb" -h "$SOCK" -p "$PORT" -U postgres litellm
psql_run -f "$HERE/litellm_stub.sql"
psql_run -f "$HERE/aws_stub.sql"                       # replaces sql/000_extensions.sql
psql_run -f "$ROOT/sql/001_outbox_and_trigger.sql"
psql_run -v lambda_arn="$LAMBDA_ARN" -f "$ROOT/sql/002_dispatcher.sql"
# Re-apply to prove the migrations are idempotent (apply-sql.sh is re-run after upgrades)
psql_run -f "$ROOT/sql/001_outbox_and_trigger.sql"
psql_run -v lambda_arn="$LAMBDA_ARN" -f "$ROOT/sql/002_dispatcher.sql"
psql_run -f "$HERE/assertions.sql"
