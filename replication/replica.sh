#!/bin/sh
# Sprint 6 (Ayoola): starts a PostgreSQL streaming replica.
# First start: copy the whole primary with pg_basebackup. -R writes standby.signal and the
# connection settings, so PostgreSQL comes up read-only and keeps streaming changes.
# Later starts: the copy is already in the bind mount, so it just resumes from its slot.
# Needs: PRIMARY_HOST, REPLICA_NAME (also the slot name), PGPASSWORD (replication login).
set -eu

mkdir -p "$PGDATA"
chown -R postgres:postgres "$PGDATA" 2>/dev/null || true
chmod 700 "$PGDATA"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "replica $REPLICA_NAME: waiting for the primary at $PRIMARY_HOST"
  until pg_isready -q -h "$PRIMARY_HOST" -p 5432 -t 3; do sleep 2; done
  # A half-finished earlier copy would not start: clear it and copy again.
  find "$PGDATA" -mindepth 1 -delete
  echo "replica $REPLICA_NAME: copying the primary"
  until gosu postgres pg_basebackup \
      --dbname="host=$PRIMARY_HOST port=5432 user=replicator application_name=$REPLICA_NAME" \
      --pgdata="$PGDATA" --wal-method=stream --slot="$REPLICA_NAME" --write-recovery-conf \
      --checkpoint=fast --no-password; do
    echo "replica $REPLICA_NAME: copy failed, trying again in 5 seconds"
    find "$PGDATA" -mindepth 1 -delete
    sleep 5
  done
  # Name this replica on the primary (pg_stat_replication.application_name) and pin its slot.
  cat >> "$PGDATA/postgresql.auto.conf" <<CONF
primary_conninfo = 'host=$PRIMARY_HOST port=5432 user=replicator password=$PGPASSWORD application_name=$REPLICA_NAME'
primary_slot_name = '$REPLICA_NAME'
CONF
  chown postgres:postgres "$PGDATA/postgresql.auto.conf"
  echo "replica $REPLICA_NAME: copy finished"
fi

exec gosu postgres postgres -c hot_standby=on -c listen_addresses="${REPLICA_LISTEN:-*}"
