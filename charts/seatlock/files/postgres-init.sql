-- One database per service (CLAUDE.md). A copy of seatlock/infra/postgres/init.sql, the source of truth: a Helm chart
-- can only read files inside itself. Runs once, when the data volume is empty (first start).
CREATE DATABASE authdb;
CREATE DATABASE catalogdb;
CREATE DATABASE bookingdb;

-- Read-only monitoring role for postgres-exporter (P15). pg_monitor reads the statistics views and settings, never
-- table data; nothing else is granted. Created WITHOUT a password: over the network PostgreSQL authenticates with
-- scram-sha-256, which a role without a password cannot pass, so a new volume is safe until
-- scripts/monitoring-secrets.sh sets the password (through stdin; it lives only in the Secret seatlock-db-monitor).
-- Idempotent, because that script runs the same statements against a database that already exists.
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'seatlock_monitor') THEN
        CREATE ROLE seatlock_monitor LOGIN;
    END IF;
END
$$;
GRANT pg_monitor TO seatlock_monitor;
GRANT CONNECT ON DATABASE authdb, catalogdb, bookingdb TO seatlock_monitor;
