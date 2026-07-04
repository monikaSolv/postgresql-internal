#!/bin/bash
# =============================================================================
# TAKE BASE BACKUP (for PITR demo)
# =============================================================================
# PURPOSE:
#   Takes a base backup of the primary and stores it in the pitr_backup volume.
#   This is the starting point for PITR recovery in 03-pitr-demo.sh.
#
# A BASE BACKUP:
#   A consistent copy of the primary's data directory at a point in time.
#   Together with the archived WAL segments, it lets you restore the database
#   to any point after the backup was taken.
#
#   Think of it like: base backup = filesystem snapshot, WAL = transaction log.
#   To restore to time T:
#     1. Restore the base backup.
#     2. Replay WAL segments from the archive up to time T.
#
# WHEN TO RUN:
#   Run this BEFORE running 03-pitr-demo.sh.
#   The base backup captures the "before" state. PITR demo then inserts good
#   rows, then bad rows, and uses archived WAL to recover to just before the
#   bad rows.
#
# HOW IT WORKS:
#   docker run --rm spins up a temporary postgres container.
#   It joins the pg-archive-net network so it can reach pg-primary-arch.
#   pg_basebackup copies primary's data directory to the pitr_backup volume.
#
# NOTE: We do NOT pass -R (--write-recovery-conf) here.
#   -R writes standby.signal + primary_conninfo, turning the backup into a
#   standby replica configuration. We don't want that — this is a restore
#   backup, not a new standby. The PITR demo adds recovery.signal and
#   postgresql.auto.conf settings separately.
#
# PREREQUISITES:
#   docker-compose up -d   (pg-primary-arch must be running)
# =============================================================================
set -e

echo "=== [BASE BACKUP] Taking base backup from pg-primary-arch into pitr_backup volume ==="
echo "=== [BASE BACKUP] This may take a moment depending on data size... ==="

docker run --rm \
    --network pg-archive-net \
    -v pitr_backup:/pitr_backup \
    -e PGPASSWORD=replicator_pass \
    postgres:15-alpine \
    pg_basebackup \
        -h pg-primary-arch \
        -U replicator \
        -p 5432 \
        -D /pitr_backup \
        -Xs \
        -P \
        --checkpoint=fast
# -Xs: stream WAL during backup (consistent backup)
# -P:  show progress
# --checkpoint=fast: immediate checkpoint on primary before backup starts
# No -R: this is a restore backup, not a new standby

echo ""
echo "=== [BASE BACKUP] Done. Base backup stored in pitr_backup volume. ==="
echo "=== [BASE BACKUP] You can now run: bash scripts/03-pitr-demo.sh ==="
