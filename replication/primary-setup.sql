-- Sprint 6 (Ayoola): what the primary needs before a replica may connect.
-- Run by the replication-setup service on every start; every statement is safe to repeat.

-- A login that may only stream the write-ahead log. It cannot read tables through SQL.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'replicator') THEN
    CREATE ROLE replicator WITH LOGIN REPLICATION PASSWORD 'replicator';
  END IF;
END
$$;

-- One slot per replica. The primary keeps the log a replica has not read yet, so the
-- offsite replica can catch up after the VPN drops (capped by max_slot_wal_keep_size).
SELECT pg_create_physical_replication_slot(s)
FROM unnest(ARRAY['replica_intranet', 'replica_offsite']) AS s
WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = s);
