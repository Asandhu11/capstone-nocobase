#!/bin/sh
# Starts a PostgreSQL standby (a copy that follows the primary by streaming its WAL).
#
# First start: the data directory is empty, so take a base backup from the primary with
# pg_basebackup. "-R" writes standby.signal and primary_conninfo, which turns this server
# into a standby. Later starts: the data is already there, so just start and catch up.
#
# Settings come from environment variables set in compose.yml:
#   PRIMARY_HOST, PRIMARY_PORT          where to stream from
#   REPLICATION_USER, REPLICATION_PASSWORD
#   REPLICATION_SLOT                    the slot created for this standby on the primary
#   APPLICATION_NAME                    the name the primary shows in pg_stat_replication
set -eu

PGDATA="${PGDATA:-/var/lib/postgresql/data}"
: "${PRIMARY_HOST:?}" "${PRIMARY_PORT:?}" "${REPLICATION_USER:?}" "${REPLICATION_PASSWORD:?}"
: "${REPLICATION_SLOT:?}" "${APPLICATION_NAME:?}"

mkdir -p "$PGDATA"
chown postgres:postgres "$PGDATA"
chmod 700 "$PGDATA"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "[replica $APPLICATION_NAME] empty data directory: copying the primary at $PRIMARY_HOST:$PRIMARY_PORT"
  until pg_isready -q -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -t 3; do
    echo "[replica $APPLICATION_NAME] waiting for the primary..."
    sleep 3
  done
  attempt=0
  until gosu postgres pg_basebackup \
      -d "host=$PRIMARY_HOST port=$PRIMARY_PORT user=$REPLICATION_USER password=$REPLICATION_PASSWORD application_name=$APPLICATION_NAME" \
      -D "$PGDATA" -X stream -S "$REPLICATION_SLOT" -R --checkpoint=fast --progress --verbose; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 40 ]; then
      echo "[replica $APPLICATION_NAME] base backup failed 40 times, giving up" >&2
      exit 1
    fi
    echo "[replica $APPLICATION_NAME] base backup failed (try $attempt), retrying in 5 seconds"
    find "$PGDATA" -mindepth 1 -delete
    sleep 5
  done
  echo "[replica $APPLICATION_NAME] base backup done"
fi

echo "[replica $APPLICATION_NAME] starting PostgreSQL as a standby"
exec docker-entrypoint.sh "$@"
