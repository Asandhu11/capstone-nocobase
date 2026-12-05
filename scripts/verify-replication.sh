#!/usr/bin/env bash
# Creates and removes a uniquely named marker table on the primary.
set -eu
cd "$(dirname "$0")/.."

primary() {
  docker compose exec -T postgres psql -X -U nocobase -d nocobase -v ON_ERROR_STOP=1 -Atc "$1"
}
replica() {
  docker compose exec -T "$1" psql -X -U nocobase -d nocobase -v ON_ERROR_STOP=1 -Atc "$2"
}

for name in office home; do
  service="postgres-${name}-replica"
  state=$(replica "$service" "SELECT pg_is_in_recovery() AND current_setting('transaction_read_only') = 'on'")
  [ "$state" = t ] || { echo "FAIL: $service is not a read-only standby" >&2; exit 1; }
  receiver=$(replica "$service" "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming' AND sender_host = '10.0.2.30'")
  [ "$receiver" = 1 ] || { echo "FAIL: $service is not streaming from the primary" >&2; exit 1; }
  sender=$(primary "SELECT count(*) FROM pg_stat_replication WHERE application_name = '${name}_replica' AND state = 'streaming'")
  [ "$sender" = 1 ] || { echo "FAIL: primary does not see ${name}_replica streaming" >&2; exit 1; }
  echo "PASS: $service is a read-only streaming standby"
done

route=$(docker compose exec -T home ip route get 10.0.2.30)
case "$route" in
  *"dev wg0"*) echo "PASS: home replica routes to PostgreSQL through wg0" ;;
  *) echo "FAIL: home replica route does not use wg0: $route" >&2; exit 1 ;;
esac

table="replication_check_$(date +%s)_$$"
created=0
cleanup() {
  if [ "$created" = 1 ]; then
    primary "DROP TABLE public.$table" >/dev/null || {
      echo "FAIL: could not remove public.$table from the primary" >&2
      exit 1
    }
  fi
}
trap cleanup EXIT
primary "CREATE TABLE public.$table (marker text NOT NULL)" >/dev/null
created=1
primary "INSERT INTO public.$table VALUES ('replicated')" >/dev/null

for name in office home; do
  service="postgres-${name}-replica"
  found=0
  for _ in $(seq 1 60); do
    exists=$(replica "$service" "SELECT to_regclass('public.$table') IS NOT NULL")
    if [ "$exists" = t ]; then
      value=$(replica "$service" "SELECT marker FROM public.$table")
      if [ "$value" = replicated ]; then found=1; break; fi
    fi
    sleep 1
  done
  [ "$found" = 1 ] || { echo "FAIL: marker did not reach $service within 60 seconds" >&2; exit 1; }
  echo "PASS: committed primary write reached $service"
done
