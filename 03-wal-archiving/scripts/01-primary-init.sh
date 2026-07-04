#!/bin/bash
# =============================================================================
# PRIMARY INIT SCRIPT
# =============================================================================
# WHERE IT RUNS: inside the pg-primary-arch container, automatically, on first
#   start only (when PGDATA is empty).
#
# HOW IT GETS CALLED:
#   Docker runs every script in /docker-entrypoint-initdb.d/ in alphanumeric
#   order when PGDATA is empty. After that, the volume persists data and
#   these scripts never run again — unless you `docker-compose down -v`.
#
# WHO RUNS IT: the postgres OS user (not root).
#
# ON A VM: run the SQL block manually via `sudo -u postgres psql`, and
#   add the pg_hba.conf line by hand. See README.md for full VM instructions.
# =============================================================================
set -e

echo "=== [PRIMARY INIT] Creating replication user and test table ==="

psql -v ON_ERROR_STOP=1 -U postgres -d appdb <<-SQL

    -- Dedicated replication user.
    -- REPLICATION is a special privilege — separate from superuser.
    -- Allows opening replication connections for streaming WAL.
    -- Principle of least privilege: never use the superuser for replication.
    CREATE USER replicator WITH REPLICATION PASSWORD 'replicator_pass';

    -- Test table used throughout the demo and test.sh.
    -- SERIAL = auto-incrementing integer (backed by a sequence).
    -- TIMESTAMPTZ = timestamp with timezone — good practice for audit columns.
    CREATE TABLE IF NOT EXISTS replication_test (
        id         SERIAL PRIMARY KEY,
        message    TEXT NOT NULL,
        created_at TIMESTAMPTZ DEFAULT now()
    );

    -- Seed rows inserted at init time.
    -- These should appear on standby immediately after streaming replication starts.
    INSERT INTO replication_test (message) VALUES
        ('primary init row 1 — replication should copy this to standby'),
        ('primary init row 2 — seed data for connection verification'),
        ('primary init row 3 — if all three appear on standby, base backup worked');

SQL

echo "=== [PRIMARY INIT] Adding replication entry to pg_hba.conf ==="

# pg_hba.conf = PostgreSQL Host-Based Authentication config.
# It controls WHO can connect, FROM WHERE, using WHAT authentication method.
#
# Format:
#   TYPE    DATABASE    USER        ADDRESS       METHOD
#   ─────   ─────────   ─────────   ───────────   ──────
#   host    replication replicator  0.0.0.0/0     md5
#
#   TYPE=host          → TCP/IP connection (not Unix socket)
#   DATABASE=replication → special keyword — matches replication connections only
#                          (not a real database name — no database called "replication")
#   USER=replicator    → only this user is allowed via this rule
#   ADDRESS=0.0.0.0/0  → allow from any IP. Fine for an isolated Docker network.
#                        On a VM: restrict to standby's specific IP (192.168.1.20/32)
#   METHOD=md5         → password auth using MD5 hash.
#                        In production use scram-sha-256 (stronger).

cat >> "$PGDATA/pg_hba.conf" <<-HBA

# Allow streaming replication connections from standby
# TYPE  DATABASE    USER        ADDRESS       METHOD
host    replication replicator  0.0.0.0/0     md5
HBA

# Reload pg_hba.conf so the new rule takes effect immediately.
# Changes to pg_hba.conf don't require a full restart — reload is enough.
# On a VM: `sudo systemctl reload postgresql` or `pg_ctl reload -D /path/to/data`
echo "=== [PRIMARY INIT] Reloading pg_hba.conf ==="
pg_ctl reload -D "$PGDATA"

echo "=== [PRIMARY INIT] Done. Replication user created, pg_hba updated. ==="
echo "=== [PRIMARY INIT] archive_mode and archive_command are set via postgres command flags. ==="
