#!/usr/bin/env bash
# Checks that streaming replication works: primary -> intranet replica, and
# primary -> offsite replica over the WireGuard VPN.
#
#   bash scripts/verify-replication.sh              main checks (about 30 seconds)
#   bash scripts/verify-replication.sh --vpn-test   also cuts the VPN and brings it back
#
# Run it from the folder that holds compose.yml, after:
#   docker compose up -d --build --wait --wait-timeout 900
# It adds one small table ("replication_check") to the database to prove a write on the
# primary shows up on both replicas. Nothing the website uses is changed.
set -u
cd "$(dirname "$0")/.."

pass=0
fail=0
ok()  { echo "PASS  $1  ($2)"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1  ($2)"; fail=$((fail + 1)); }
expect() { # expect <description> <wanted> <got>
  if [ "$3" = "$2" ]; then ok "$1" "$3"; else bad "$1" "wanted '$2', got '$3'"; fi
}
sql() { # sql <service> <statement>
  docker compose exec -T "$1" psql -U nocobase -d nocobase -tAc "$2" 2>&1 | tr -d '\r'
}
wait_for() { # wait_for <seconds> <service> <statement> <wanted>
  local waited=0 got=""
  while [ "$waited" -lt "$1" ]; do
    got=$(sql "$2" "$3")
    [ "$got" = "$4" ] && return 0
    sleep 2
    waited=$((waited + 2))
  done
  return 1
}

echo "== Roles: one primary, two read-only standbys"
expect "primary is a normal read/write server"   "f" "$(sql postgres 'select pg_is_in_recovery()')"
expect "intranet replica is a standby"           "t" "$(sql replica-intranet 'select pg_is_in_recovery()')"
expect "offsite replica is a standby"            "t" "$(sql replica-offsite 'select pg_is_in_recovery()')"

echo "== The primary sees both standbys streaming"
streams=$(sql postgres "select string_agg(application_name || '|' || host(client_addr) || '|' || state, ',' order by application_name) from pg_stat_replication")
expect "intranet replica streams from 10.78.2.12 and offsite replica from the VPN gateway 10.78.2.20" \
  "replica_intranet|10.78.2.12|streaming,replica_offsite|10.78.2.20|streaming" "$streams"

echo "== The offsite replica really goes through the VPN"
expect "offsite replica connects to the VPN address" "10.78.9.1:5432" \
  "$(sql replica-offsite "select sender_host || ':' || sender_port from pg_stat_wal_receiver")"
handshake=$(docker compose exec -T wfh-vpn wg show wg0 latest-handshakes 2>&1 | awk '{print $2}' | head -n 1 | tr -d '\r')
if [ "${handshake:-0}" -gt 0 ] 2>/dev/null; then ok "WireGuard handshake completed" "last handshake at epoch $handshake"; else bad "WireGuard handshake completed" "got '$handshake'"; fi
if docker compose exec -T wfh-vpn nc -z -w 3 10.78.2.11 5432 >/dev/null 2>&1; then
  bad "offsite network cannot reach the primary directly" "connection to 10.78.2.11:5432 worked without the VPN"
else
  ok "offsite network cannot reach the primary directly" "10.78.2.11:5432 is not reachable from offsite"
fi

echo "== A write on the primary reaches both replicas"
marker="check-$(date +%s)"
sql postgres "create table if not exists replication_check(id serial primary key, note text, created_at timestamptz default now())" >/dev/null
sql postgres "insert into replication_check(note) values ('$marker')" >/dev/null
if wait_for 30 replica-intranet "select count(*) from replication_check where note='$marker'" 1; then ok "row appears on the intranet replica" "$marker"; else bad "row appears on the intranet replica" "not seen after 30 seconds"; fi
if wait_for 30 replica-offsite  "select count(*) from replication_check where note='$marker'" 1; then ok "row appears on the offsite replica" "$marker"; else bad "row appears on the offsite replica" "not seen after 30 seconds"; fi

echo "== The replicas are read-only"
for r in replica-intranet replica-offsite; do
  out=$(sql "$r" "insert into replication_check(note) values ('should fail')")
  case "$out" in *"read-only transaction"*) ok "$r refuses writes" "read-only transaction";; *) bad "$r refuses writes" "$out";; esac
done

echo "== Same database on all three"
primary_objects=$(sql postgres "select count(*) from pg_class where relnamespace = 'public'::regnamespace")
expect "intranet replica has the same tables as the primary" "$primary_objects" "$(sql replica-intranet "select count(*) from pg_class where relnamespace = 'public'::regnamespace")"
expect "offsite replica has the same tables as the primary"  "$primary_objects" "$(sql replica-offsite "select count(*) from pg_class where relnamespace = 'public'::regnamespace")"

if [ "${1:-}" = "--vpn-test" ]; then
  echo "== Cut the VPN: only the offsite replica should fall behind"
  docker compose stop vpn-server >/dev/null 2>&1
  if wait_for 30 postgres "select string_agg(application_name, ',') from pg_stat_replication" "replica_intranet"; then
    ok "with the VPN down, the primary streams only to the intranet replica" "replica_intranet"
  else
    bad "with the VPN down, the primary streams only to the intranet replica" "$(sql postgres 'select string_agg(application_name, chr(44)) from pg_stat_replication')"
  fi
  marker2="vpn-down-$(date +%s)"
  sql postgres "insert into replication_check(note) values ('$marker2')" >/dev/null
  if wait_for 20 replica-intranet "select count(*) from replication_check where note='$marker2'" 1; then ok "intranet replica still receives writes" "$marker2"; else bad "intranet replica still receives writes" "not seen"; fi
  expect "offsite replica has not received the write" "0" "$(sql replica-offsite "select count(*) from replication_check where note='$marker2'")"

  echo "== Bring the VPN back: the offsite replica catches up"
  docker compose start vpn-server >/dev/null 2>&1
  if wait_for 120 replica-offsite "select count(*) from replication_check where note='$marker2'" 1; then
    ok "offsite replica caught up after the VPN returned" "$marker2"
  else
    bad "offsite replica caught up after the VPN returned" "not seen after 120 seconds"
  fi
fi

echo
echo "Result: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
