-- Sprint 6: what the primary needs before standby servers can stream from it.
-- Safe to run on every start: it only creates what is missing.

-- A login for replication. postgres/pg_hba.conf decides who may use it and from where.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'replicator') THEN
    CREATE ROLE replicator WITH LOGIN REPLICATION PASSWORD 'replicator';
  END IF;
END
$$;
ALTER ROLE replicator WITH LOGIN REPLICATION PASSWORD 'replicator';

-- One physical replication slot per standby. A slot makes the primary keep the WAL
-- a standby has not received yet, so a standby that is offline for a while (for
-- example while the VPN is down) can catch up instead of needing a new base backup.
SELECT pg_create_physical_replication_slot('replica_intranet')
 WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = 'replica_intranet');
SELECT pg_create_physical_replication_slot('replica_offsite')
 WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = 'replica_offsite');
