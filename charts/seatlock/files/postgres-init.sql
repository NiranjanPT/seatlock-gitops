-- One database per service (CLAUDE.md). A copy of seatlock/infra/postgres/init.sql, the source of truth: a Helm chart
-- can only read files inside itself. Runs once, when the data volume is empty (first start).
CREATE DATABASE authdb;
CREATE DATABASE catalogdb;
CREATE DATABASE bookingdb;
