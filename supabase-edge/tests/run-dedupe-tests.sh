#!/usr/bin/env bash
# Tests the receipt duplicate check + merge (multiuser-24-receipt-dedupe.sql)
# against a LOCAL database. Never the live project.
#
#   supabase-edge/tests/run-dedupe-tests.sh
#
# By default it talks to the local Supabase DB container that `supabase start`
# creates (same one load-local.sh uses), which must already have the schema
# loaded. To use any other throwaway Postgres instead, set
#   DEDUPE_TEST_DATABASE_URL=postgres://postgres@127.0.0.1:5432/scratch
# (only localhost / 127.0.0.1 is accepted). Add DEDUPE_TEST_BOOTSTRAP=1 to
# load the Supabase shim + schema-baseline.sql into an EMPTY database first.
#
# What it does:
#   1. applies multiuser-24-receipt-dedupe.sql (idempotent, functions only)
#   2. dedupe.test.sql: every rule, in one rolled-back transaction
#   3. a real two-connection race: an SMS and the email for the same charge
#      loaded at the same moment must end up as ONE receipt
# Step 3 commits rows for two throwaway users and deletes them afterwards.
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
here="$repo/supabase-edge/tests"
migration="$repo/supabase-edge/multiuser-24-receipt-dedupe.sql"

if [ -n "${DEDUPE_TEST_DATABASE_URL:-}" ]; then
  case "$DEDUPE_TEST_DATABASE_URL" in
    *@127.0.0.1[:/]*|*@localhost[:/]*|*//127.0.0.1[:/]*|*//localhost[:/]*) ;;
    *) echo "Refusing: DEDUPE_TEST_DATABASE_URL must point at localhost / 127.0.0.1." >&2; exit 1 ;;
  esac
  command -v psql >/dev/null 2>&1 || { echo "psql not found." >&2; exit 1; }
  psql_run() { psql "$DEDUPE_TEST_DATABASE_URL" -v ON_ERROR_STOP=1 -q -X "$@"; }
else
  if ! command -v docker >/dev/null 2>&1; then
    for d in "$HOME/.docker/bin" /usr/local/bin /opt/homebrew/bin /Applications/Docker.app/Contents/Resources/bin; do
      [ -x "$d/docker" ] && { PATH="$d:$PATH"; export PATH; break; }
    done
  fi
  command -v docker >/dev/null 2>&1 || { echo "docker CLI not found. Is Docker Desktop running?" >&2; exit 1; }
  db="supabase_db_expense-manager"
  docker ps --format '{{.Names}}' | grep -qx "$db" \
    || { echo "Local Supabase isn't running ($db). Run: supabase start" >&2; exit 1; }
  psql_run() { docker exec -i "$db" psql -U "${DEDUPE_TEST_DB_USER:-postgres}" -d postgres -v ON_ERROR_STOP=1 -q -X "$@"; }
fi

if [ "${DEDUPE_TEST_BOOTSTRAP:-}" = "1" ]; then
  if [ "$(psql_run -tAc "select to_regclass('public.receipts') is not null")" = "t" ]; then
    echo "[dedupe] Database already has a schema; skipping bootstrap."
  else
    echo "[dedupe] Bootstrapping an empty database (shim + schema baseline)..."
    psql_run < "$here/supabase-shim.sql"
    grep -vE '^(ALTER DEFAULT PRIVILEGES|COMMENT ON SCHEMA public |\\restrict|\\unrestrict|SET transaction_timeout)' \
      "$repo/supabase-edge/local-test/schema-baseline.sql" | psql_run --single-transaction
  fi
fi

[ "$(psql_run -tAc "select to_regclass('public.receipts') is not null")" = "t" ] \
  || { echo "No public.receipts here. Load the schema first (supabase-edge/local-test/load-local.sh)." >&2; exit 1; }

echo "[dedupe] 1/3 Applying multiuser-24-receipt-dedupe.sql..."
psql_run < "$migration" >/dev/null

echo "[dedupe] 2/3 Rule tests (rolled back)..."
out="$(mktemp)"
trap 'rm -f "$out"' EXIT
if psql_run < "$here/dedupe.test.sql" >"$out" 2>&1; then
  grep -E '^ *[0-9]+ \| +[0-9]+' "$out" | awk -F'|' '{gsub(/ /,"",$1); gsub(/ /,"",$2); print "[dedupe]     " $1 " passed, " $2 " failed"}'
else
  grep -E '^ FAIL|ERROR' "$out" || cat "$out"
  echo "[dedupe] Rule tests FAILED." >&2
  exit 1
fi

echo "[dedupe] 3/3 Concurrency (two real connections)..."
U1=dede0000-0000-4000-8000-0000000000a1
U2=dede0000-0000-4000-8000-0000000000a2
H1=dede0000-0000-4000-8000-0000000000b1
H2=dede0000-0000-4000-8000-0000000000b2
cleanup() {
  psql_run >/dev/null 2>&1 <<SQL || true
delete from public.receipts where user_id in ('$U1', '$U2');
delete from public.household_members where household_id in ('$H1', '$H2');
delete from public.user_settings where user_id in ('$U1', '$U2');
delete from public.households where id in ('$H1', '$H2');
delete from auth.users where id in ('$U1', '$U2');
SQL
  rm -f "$out"
}
trap cleanup EXIT
cleanup
psql_run >/dev/null <<SQL
insert into auth.users (id, email) values ('$U1', 'dedupe-race-1@example.invalid'), ('$U2', 'dedupe-race-2@example.invalid');
insert into public.households (id, name, created_by) values ('$H1', 'dedupe race 1', '$U1'), ('$H2', 'dedupe race 2', '$U2');
insert into public.household_members (household_id, user_id, role) values ('$H1', '$U1', 'owner'), ('$H2', '$U2', 'owner');
insert into public.user_settings (user_id, default_currency, active_household_id) values ('$U1', 'SGD', '$H1'), ('$U2', 'SGD', '$H2');
SQL

sms() {  # sms <user> <household> <text suffix>
  printf '%s' "{\"merchant\":\"NOVOWATT EV CHARGING\",\"date\":\"2026-09-27T04:55:00.000Z\",\"total\":23.40,\"source\":\"sms\",\"user_id\":\"$1\",\"household_id\":\"$2\",\"card_last4\":\"1234\",\"visibility\":\"household\",\"raw_ocr_json\":{\"raw_text\":\"UOB: SGD 23.40 at NOVOWATT EV CHARGING 27 Sep card 1234\",\"receipt_amount\":\"23.40\",\"receipt_currency\":\"SGD\"}}"
}
email() {  # email <user> <household> <message id>
  printf '%s' "{\"merchant\":\"Novowatt\",\"date\":\"2026-09-27T05:00:00.000Z\",\"total\":23.40,\"source\":\"gmail\",\"user_id\":\"$1\",\"household_id\":\"$2\",\"gmail_message_id\":\"$3\",\"visibility\":\"household\",\"raw_ocr_json\":{\"raw_text\":\"Email Subject: Your Novowatt receipt $3\",\"receipt_amount\":\"23.40\",\"receipt_currency\":\"SGD\"}}"
}
count() { psql_run -tAc "select count(*) from public.receipts where user_id in ('$U1', '$U2') and household_id = '$1'"; }
fail() { echo "[dedupe]     FAIL: $1" >&2; exit 1; }

# (a) Session 1 loads the SMS and keeps its transaction open for 3s, as if
#     the two cron jobs overlapped. Session 2 loads the email 1s in. It must
#     wait for session 1 and then MERGE; without the lock it would not see the
#     uncommitted SMS row and would insert a second receipt.
psql_run >/dev/null <<SQL &
begin;
set local role service_role;
select public.ingest_receipt('$(sms "$U1" "$H1")'::jsonb);
select pg_sleep(3);
commit;
SQL
s1=$!
sleep 1
# (b) meanwhile another household is not held up by household 1's lock
t0=$(date +%s)
other="$(psql_run -tA <<SQL
set role service_role;
select public.ingest_receipt('$(sms "$U2" "$H2")'::jsonb)->>'action';
SQL
)"
t1=$(date +%s)
second="$(psql_run -tA <<SQL
set role service_role;
select public.ingest_receipt('$(email "$U1" "$H1" race-msg-1)'::jsonb)->>'action';
SQL
)"
wait "$s1"
[ "$other" = "inserted" ] || fail "other household: expected inserted, got '$other'"
[ $((t1 - t0)) -le 1 ] || fail "another household waited $((t1 - t0))s on household 1's lock"
[ "$second" = "merged" ] || fail "overlapping SMS + email: expected the email to be merged, got '$second'"
[ "$(count "$H1")" = "1" ] || fail "overlapping SMS + email left $(count "$H1") receipts, expected 1"
echo "[dedupe]     overlapping SMS + email -> 1 receipt (email waited, then merged)"
echo "[dedupe]     a different household was not blocked"

# (c) Stampede: the same charge arrives 12 times at once (6 phones' SMS, 6
#     scans of the email), every transaction lingering after its load.
psql_run -c "delete from public.receipts where user_id in ('$U1', '$U2')" >/dev/null
pids=""
for i in 1 2 3 4 5 6; do
  psql_run >/dev/null <<SQL &
begin; set local role service_role;
select public.ingest_receipt('$(sms "$U1" "$H1")'::jsonb);
select pg_sleep(0.3); commit;
SQL
  pids="$pids $!"
  psql_run >/dev/null <<SQL &
begin; set local role service_role;
select public.ingest_receipt('$(email "$U1" "$H1" "race-msg-$i")'::jsonb);
select pg_sleep(0.3); commit;
SQL
  pids="$pids $!"
done
for p in $pids; do wait "$p" || fail "a concurrent load errored"; done
[ "$(count "$H1")" = "1" ] || fail "12 simultaneous loads left $(count "$H1") receipts, expected 1"
echo "[dedupe]     12 simultaneous loads of one charge -> 1 receipt"

echo "[dedupe] All duplicate-check tests passed."
