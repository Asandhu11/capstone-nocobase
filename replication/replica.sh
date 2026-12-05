#!/bin/sh
set -eu

: "${REPLICATION_PASSWORD:?REPLICATION_PASSWORD is required}"
: "${REPLICA_NAME:?REPLICA_NAME is required}"
: "${REPLICA_LISTEN_ADDRESSES:?REPLICA_LISTEN_ADDRESSES is required}"
export PGPASSFILE=/tmp/replication.pgpass
umask 077
# pgpass uses backslash escapes for colons and backslashes.
escaped_password=$(printf '%s' "$REPLICATION_PASSWORD" | sed 's/\\/\\\\/g; s/:/\\:/g')
printf '10.0.2.30:5432:replication:clicker_replication:%s\n' "$escaped_password" > "$PGPASSFILE"
chown postgres:postgres "$PGPASSFILE"

mkdir -p "$(dirname "$PGDATA")"
chown postgres:postgres "$(dirname "$PGDATA")"
if [ ! -e "$PGDATA" ]; then
  bootstrap=$(mktemp -d "$(dirname "$PGDATA")/bootstrap.XXXXXX")
  trap 'rm -rf "$bootstrap"' EXIT HUP INT TERM
  chown postgres:postgres "$bootstrap"
  gosu postgres pg_basebackup \
    -d "host=10.0.2.30 port=5432 user=clicker_replication application_name=$REPLICA_NAME" \
    -D "$bootstrap" -X stream -R --no-password
  mv "$bootstrap" "$PGDATA"
  trap - EXIT HUP INT TERM
fi

if [ ! -f "$PGDATA/PG_VERSION" ] || [ ! -f "$PGDATA/standby.signal" ]; then
  echo "Replica data directory is not a valid standby: $PGDATA" >&2
  exit 1
fi
exec docker-entrypoint.sh postgres -c "listen_addresses=$REPLICA_LISTEN_ADDRESSES"
