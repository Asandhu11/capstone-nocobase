#!/usr/bin/env bash
# Proves the Sprint 6 database replication:
#   primary          = the website's PostgreSQL server, on the intranet (10.0.2.30)
#   replica-intranet = a streaming replica on the intranet (10.0.2.31)
#   replica-offsite  = a streaming replica on the work-from-home computer. That computer is
#                      on the internet only, so its replication runs through the WireGuard VPN.
# Run after: docker compose up -d --wait --wait-timeout 600
# It writes rows to one small table of its own (sprint6_replication_check); Clicker data is not changed.
set -u
cd "$(dirname "$0")/.."
pass=0; fail=0
ok()  { echo "PASS  $1"; pass=$((pass+1)); }
bad() { echo "FAIL  $1"; fail=$((fail+1)); }
expect() { # expect <description> <expected regex> <actual>
  if [[ $3 =~ $2 ]]; then ok "$1  ($3)"; else bad "$1  (got '$3', want /$2/)"; fi
}
# sql <service> <query> -> one unaligned value, run inside that database's own container
sql() { docker compose exec -T "$1" psql -U nocobase -d nocobase -XAtq -c "$2" 2>&1 | tr -d '\r'; }
# wait_for <service> <query> <expected> [seconds] -> 0 once the query returns the expected value
wait_for() {
  local tries=${4:-30} i
  for ((i = 0; i < tries; i++)); do [ "$(sql "$1" "$2")" = "$3" ] && return 0; sleep 1; done
  return 1
}
marker() { echo "check-$(date +%s)-$RANDOM"; }

echo "== Primary: two replicas are streaming"
expect "primary is not a replica"                   '^f$' "$(sql postgres 'select pg_is_in_recovery()')"
expect "two streaming connections"                  '^2$' "$(sql postgres "select count(*) from pg_stat_replication where state = 'streaming'")"
expect "intranet replica is streaming"              '^streaming$' "$(sql postgres "select state from pg_stat_replication where application_name = 'replica_intranet'")"
expect "offsite replica is streaming"               '^streaming$' "$(sql postgres "select state from pg_stat_replication where application_name = 'replica_offsite'")"
expect "each replica holds its own replication slot" '^replica_intranet,replica_offsite$' "$(sql postgres "select string_agg(slot_name, ',' order by slot_name) from pg_replication_slots where active")"

echo "== Replicas: read-only copies of the primary"
expect "intranet replica is in standby mode"        '^t$' "$(sql replica-intranet 'select pg_is_in_recovery()')"
expect "offsite replica is in standby mode"         '^t$' "$(sql replica-offsite 'select pg_is_in_recovery()')"
expect "intranet replica refuses writes"            'read-only transaction' "$(sql replica-intranet 'create table sprint6_should_fail (id int)')"
expect "offsite replica refuses writes"             'read-only transaction' "$(sql replica-offsite 'create table sprint6_should_fail (id int)')"

echo "== Clicker data is the same on all three"
tables="select count(*) from information_schema.tables where table_schema = 'public'"
users="select count(*) from users"
p_tables=$(sql postgres "$tables"); p_users=$(sql postgres "$users")
expect "primary holds the Clicker tables"           '^[1-9][0-9]+$' "$p_tables"
expect "intranet replica has the same table count"  "^$p_tables$" "$(sql replica-intranet "$tables")"
expect "offsite replica has the same table count"   "^$p_tables$" "$(sql replica-offsite "$tables")"
expect "intranet replica has the same user count"   "^$p_users$" "$(sql replica-intranet "$users")"
expect "offsite replica has the same user count"    "^$p_users$" "$(sql replica-offsite "$users")"

echo "== A new row written on the primary reaches both replicas"
m=$(marker)
sql postgres "create table if not exists sprint6_replication_check (marker text primary key, written_at timestamptz default now())" >/dev/null
sql postgres "insert into sprint6_replication_check (marker) values ('$m')" >/dev/null
find_m="select count(*) from sprint6_replication_check where marker = '$m'"
if wait_for replica-intranet "$find_m" 1; then ok "row $m arrived on the intranet replica"; else bad "row $m never arrived on the intranet replica"; fi
if wait_for replica-offsite  "$find_m" 1; then ok "row $m arrived on the offsite replica";  else bad "row $m never arrived on the offsite replica"; fi

echo "== Where each replica connects from"
expect "intranet replica connects from its intranet address" '^10\.0\.2\.31$' "$(sql postgres "select host(client_addr) from pg_stat_replication where application_name = 'replica_intranet'")"
expect "offsite replica arrives through the VPN server (10.0.2.20)" '^10\.0\.2\.20$' "$(sql postgres "select host(client_addr) from pg_stat_replication where application_name = 'replica_offsite'")"
addrs=$(docker compose exec -T replica-offsite sh -c "hostname -I" 2>/dev/null | tr -d '\r')
if [[ $addrs == *10.0.1.30* && $addrs != *10.0.2.* ]]; then ok "offsite replica has no intranet address, only the internet and the tunnel  ($addrs)";
else bad "offsite replica addresses are wrong: $addrs"; fi
route=$(docker compose exec -T home ip route get 10.0.2.30 2>/dev/null)
if [[ $route == *"dev wg0"* ]]; then ok "its route to the primary leaves through the WireGuard tunnel (wg0)";
else bad "route to the primary does not use wg0: $route"; fi

echo "== The VPN is what carries the offsite replication"
docker compose exec -T home wg-quick down wg0 >/dev/null 2>&1
m2=$(marker)
sql postgres "insert into sprint6_replication_check (marker) values ('$m2')" >/dev/null
find_m2="select count(*) from sprint6_replication_check where marker = '$m2'"
if wait_for replica-intranet "$find_m2" 1; then ok "VPN off: the intranet replica still receives row $m2"; else bad "VPN off: the intranet replica did not receive row $m2"; fi
if wait_for replica-offsite "$find_m2" 1 12; then bad "VPN off: the offsite replica still received row $m2, so it is not using the VPN";
else ok "VPN off: the offsite replica does not receive row $m2"; fi
expect "VPN off: the offsite replica still answers reads from its own copy" '^1$' "$(sql replica-offsite "$find_m")"
docker compose exec -T home wg-quick up wg0 >/dev/null 2>&1
if wait_for replica-offsite "$find_m2" 1 90; then ok "VPN back on: the offsite replica catches up and receives row $m2";
else bad "VPN back on: the offsite replica never caught up"; fi
if wait_for postgres "select count(*) from pg_stat_replication where state = 'streaming'" 2 60; then ok "both replicas are streaming again";
else bad "replicas did not return to streaming"; fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
