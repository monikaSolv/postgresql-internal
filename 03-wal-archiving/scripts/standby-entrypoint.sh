#!/bin/bash
# =============================================================================
# STANDBY ENTRYPOINT — replaces the default postgres Docker entrypoint
# =============================================================================
# WHY A CUSTOM ENTRYPOINT?
#   The default Docker postgres entrypoint runs initdb to create a fresh empty
#   cluster. A streaming replication standby cannot start from a fresh cluster
#   — it must start from an exact binary copy of the primary taken via
#   pg_basebackup. A fresh cluster has a different system identifier (system ID),
#   and PostgreSQL refuses to stream from a primary with a mismatched ID.
#
# WHAT THIS SCRIPT DOES (3 steps):
#   1. Wait for primary to be fully ready (accepting connections + init done)
#   2. If PGDATA is empty: run pg_basebackup to copy primary's data directory.
#      pg_basebackup -R writes:
#        - standby.signal       (empty file → postgres starts as standby, not primary)
#        - primary_conninfo     (in postgresql.auto.conf → where to stream WAL from)
#      Then we append restore_command to postgresql.auto.conf.
#      pg_basebackup -R does NOT write restore_command — we must add it manually.
#   3. Fix file ownership and start postgres.
#      Postgres sees standby.signal → enters recovery mode → streams WAL from primary.
#
# ON RESTART (PGDATA already has data from a previous run):
#   Skip pg_basebackup entirely. Start postgres directly. It reads primary_conninfo,
#   reconnects to primary, and catches up on any WAL missed while stopped.
#   If standby missed segments that primary recycled (because wal_keep_size=0),
#   restore_command fetches them from /archive instead.
#
# WHY restore_command IS APPENDED HERE (not in postgresql.conf or command flags):
#   pg_basebackup -R writes primary_conninfo to postgresql.auto.conf.
#   postgresql.auto.conf is the file Postgres uses for ALTER SYSTEM settings —
#   it's the right place for recovery-related settings.
#   We append restore_command here because:
#     a) archive_command is set on the primary, not standby.
#     b) We can't bake it into the docker-compose command flags (those apply to
#        all starts, but PGDATA must be initialized first via pg_basebackup).
#     c) postgresql.auto.conf is already written by pg_basebackup, so appending
#        is the cleanest approach.
#
# ON A VM: this script's logic is done manually:
#   Stop postgres on standby, clear PGDATA, run pg_basebackup, append
#   restore_command to postgresql.auto.conf, start postgres.
#   See README.md for full VM instructions.
# =============================================================================
set -e

PRIMARY_HOST="${PRIMARY_HOST:-pg-primary-arch}"
PRIMARY_PORT="${PRIMARY_PORT:-5432}"
REPLICATION_USER="${REPLICATION_USER:-replicator}"
REPLICATION_PASSWORD="${REPLICATION_PASSWORD:-replicator_pass}"

# =============================================================================
# STEP 1: Wait for primary to be ready
# =============================================================================
echo "[STANDBY] Waiting for primary at ${PRIMARY_HOST}:${PRIMARY_PORT}..."

# pg_isready checks if postgres is accepting TCP connections.
# Returns 0 as soon as postgres can accept connections.
until pg_isready -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U postgres -q; do
    echo "[STANDBY]   not ready yet, retrying in 3s..."
    sleep 3
done

# pg_isready succeeds as soon as postgres starts, but the init script
# (01-primary-init.sh) may still be running — it runs after postgres starts.
# The replication user is created inside init. If we try pg_basebackup before
# init finishes, it fails with "role replicator does not exist".
# Wait until we can actually connect as the replication user.
echo "[STANDBY] Primary accepting connections. Waiting for replication user..."
until PGPASSWORD="$REPLICATION_PASSWORD" psql \
    -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" \
    -U "$REPLICATION_USER" -d postgres \
    -c "SELECT 1" -q 2>/dev/null; do
    echo "[STANDBY]   replication user not ready yet, retrying in 3s..."
    sleep 3
done
echo "[STANDBY] Primary fully ready."

# =============================================================================
# STEP 2: Initialize replica via pg_basebackup (only if PGDATA is empty)
# =============================================================================
# PG_VERSION is the first file postgres creates in PGDATA.
# If it's absent, PGDATA is empty and we need a fresh base backup.
if [ ! -f "$PGDATA/PG_VERSION" ]; then
    echo "[STANDBY] PGDATA is empty. Running pg_basebackup..."

    mkdir -p "$PGDATA"
    chmod 700 "$PGDATA"

    PGPASSWORD="$REPLICATION_PASSWORD" \
    pg_basebackup \
        -h "$PRIMARY_HOST" \
        -U "$REPLICATION_USER" \
        -p "$PRIMARY_PORT" \
        -D "$PGDATA" \
        -Xs \
        -R \
        -P \
        --checkpoint=fast
    #
    # -Xs (--wal-method=stream)
    #   Stream WAL during the backup itself. Ensures WAL generated while the
    #   backup runs is included — without this, the copy might be inconsistent.
    #
    # -R (--write-recovery-conf)
    #   After backup, write to PGDATA:
    #     1. standby.signal       → empty file, tells postgres to start as standby
    #     2. postgresql.auto.conf → primary_conninfo = "host=... user=... password=..."
    #   This is all pg_basebackup -R writes. It does NOT write restore_command.
    #   We add restore_command ourselves in the block below.
    #
    # -P (--progress)
    #   Print progress (bytes transferred / total).
    #
    # --checkpoint=fast
    #   Ask primary for an immediate checkpoint before backup starts.
    #   Flushes dirty pages to disk → backup starts from a clean state.
    #   Without this, backup waits for the next scheduled checkpoint (minutes).

    echo "[STANDBY] pg_basebackup complete."
    echo "[STANDBY] standby.signal created: $(ls $PGDATA/standby.signal)"
    echo "[STANDBY] postgresql.auto.conf after pg_basebackup:"
    cat "$PGDATA/postgresql.auto.conf"

    # -------------------------------------------------------------------------
    # Append restore_command to postgresql.auto.conf
    # -------------------------------------------------------------------------
    # WHY: restore_command tells standby where to find archived WAL segments
    # when streaming replication cannot supply them (e.g. primary already
    # recycled them because wal_keep_size=0 and there is no replication slot).
    #
    # restore_command = 'cp /archive/%f %p'
    #   %f = filename of the WAL segment needed (e.g. 000000010000000000000005)
    #   %p = destination path where postgres expects to find it
    #   PostgreSQL calls this command when it needs a WAL segment that isn't
    #   available via streaming. If the command succeeds (exit 0), postgres
    #   replays that segment and continues recovery.
    #   In production: 'aws s3 cp s3://my-bucket/wal/%f %p' or similar.
    #
    # NOTE: we do NOT set primary_slot_name here.
    # Using a replication slot would make the primary retain WAL in pg_wal
    # until the standby confirms it. That defeats the point of archiving:
    # pg_wal would grow unboundedly if standby is down for a long time.
    # Instead: primary recycles WAL freely, standby fetches from archive.
    echo "[STANDBY] Appending restore_command to postgresql.auto.conf..."
    cat >> "$PGDATA/postgresql.auto.conf" <<-CONF

# restore_command: fetch WAL segments from archive when streaming can't supply them.
# %f = WAL segment filename, %p = destination path postgres expects to read from.
# This is the fallback path: streaming is always tried first (faster).
# Appended here because pg_basebackup -R only writes primary_conninfo, not restore_command.
restore_command = 'cp /archive/%f %p'
CONF

    echo "[STANDBY] postgresql.auto.conf after appending restore_command:"
    cat "$PGDATA/postgresql.auto.conf"
else
    echo "[STANDBY] PGDATA already initialized (restart scenario). Reconnecting to primary..."
    echo "[STANDBY] Standby will stream from primary; restore_command handles any gaps."
fi

# =============================================================================
# STEP 3: Fix ownership and start PostgreSQL in standby mode
# =============================================================================
# pg_basebackup runs as root in the Docker container (default user is root).
# The postgres process must run as the postgres OS user and requires ownership
# of all files in PGDATA. Without this fix, postgres fails with
# "could not open configuration file: Permission denied".
echo "[STANDBY] Fixing PGDATA ownership before start..."
chown -R postgres:postgres "$PGDATA"
chmod 700 "$PGDATA"

echo "[STANDBY] Starting PostgreSQL standby..."
exec gosu postgres postgres -D "$PGDATA"
# gosu: cleanly switches from root to the postgres OS user.
# Using gosu (not su) ensures correct Unix signal handling — SIGTERM from
# Docker reaches the postgres process correctly for graceful shutdown.
#
# What happens after exec:
#   postgres starts, finds standby.signal in PGDATA → enters recovery mode.
#   Reads primary_conninfo → connects to pg-primary-arch → starts streaming WAL.
#   If streaming gaps exist, restore_command fetches those segments from /archive.
