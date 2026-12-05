\getenv replication_password REPLICATION_PASSWORD
SELECT 'CREATE ROLE clicker_replication WITH LOGIN REPLICATION'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'clicker_replication')
\gexec
SELECT format('ALTER ROLE clicker_replication WITH LOGIN REPLICATION PASSWORD %L', :'replication_password')
\gexec
