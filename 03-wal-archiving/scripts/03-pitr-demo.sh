#!/bin/bash
# =============================================================================
# PITR DEMO — Point-In-Time Recovery
# =============================================================================
# PURPOSE:
#   Demonstrates restoring a database to a specific point in time using a
#   base backup + archived WAL segments.
#
# THE SCENARIO:
#   1. Take base backup (run 02-take-base-backup.sh first).
#   2. Insert "good" rows. Record timestamp T_before_bad.
#   3. Insert "bad" rows (simulate accidental damage — wrong inserts).
#   4. Force WAL archiving so both sets of changes are in the archive.
#   5. Spin up pg-pitr recovery container using pitr_backup + /archive.
#      Configure recovery_target_time = T_before_bad.
#   6. pg-pitr replays WAL from archive up to T_before_bad, then promotes.
#   7. Query pg-pitr: good rows present, bad rows absent.
#   8. Stop pg-pitr.
#
# RECOVERY MECHANISM:
#   pg-pitr starts with:
#     - PGDATA = pitr_backup volume (the base backup)
#     - recovery.signal = empty file (tells postgres to enter recovery mode)
#     - restore_command = 'cp /archive/%f %p' (fetch WAL from archive)
#     - recovery_target_time = '$T_before_bad'
#     - recovery_target_action = 'promote' (become standalone after reaching target)
#   Postgres replays WAL from archive until it hits the target time, then
#   promotes itself to a standalone primary (removes recovery.signal).
#
# PREREQUISITES:
#   1. docker-compose up -d
#   2. bash scripts/02-take-base-backup.sh
# =============================================================================
set -e

PRIMARY_PORT=5436    # external port for pg-primary-arch

echo ""
echo "==================================================================="
echo " PITR DEMO — Point-In-Time Recovery"
echo "==================================================================="

# =============================================================================
# STEP 0: Verify base backup exists
# =============================================================================
echo ""
echo "--- [PITR] Step 0: Verifying base backup in pitr_backup volume ---"

BACKUP_EXISTS=$(docker run --rm \
    -v pitr_backup:/pitr_backup \
    postgres:15-alpine \
    sh -c 'test -f /pitr_backup/PG_VERSION && echo yes || echo no')

if [ "$BACKUP_EXISTS" != "yes" ]; then
    echo ""
    echo "ERROR: pitr_backup volume is empty or has no PG_VERSION file."
    echo "Run this first: bash scripts/02-take-base-backup.sh"
    echo ""
    exit 1
fi
echo "[PITR] Base backup confirmed in pitr_backup volume."

# =============================================================================
# STEP 1: Insert "good" rows on primary
# =============================================================================
echo ""
echo "--- [PITR] Step 1: Inserting good rows on primary ---"

docker exec pg-primary-arch psql -U postgres -d appdb -c "
    INSERT INTO replication_test (message) VALUES
        ('GOOD ROW 1 — this should survive PITR'),
        ('GOOD ROW 2 — this should survive PITR'),
        ('GOOD ROW 3 — this should survive PITR');
"

# Record the timestamp AFTER inserting good rows.
# We'll recover TO this point — so good rows are included, bad rows are not.
# We add a 1-second buffer to be safe (clock precision).
sleep 1
T_BEFORE_BAD=$(docker exec pg-primary-arch psql -U postgres -d appdb -tAc "SELECT now()::TEXT;")
echo "[PITR] Timestamp captured: T_before_bad = $T_BEFORE_BAD"

# =============================================================================
# STEP 2: Insert "bad" rows (simulate accidental damage)
# =============================================================================
echo ""
echo "--- [PITR] Step 2: Inserting BAD rows (simulating accidental damage) ---"
sleep 2   # ensure bad rows have a timestamp clearly after T_before_bad

docker exec pg-primary-arch psql -U postgres -d appdb -c "
    INSERT INTO replication_test (message) VALUES
        ('BAD ROW A — accidental insert that should NOT survive PITR'),
        ('BAD ROW B — accidental insert that should NOT survive PITR'),
        ('BAD ROW C — accidental insert that should NOT survive PITR');
"

echo "[PITR] Current rows on primary (includes bad rows):"
docker exec pg-primary-arch psql -U postgres -d appdb -c "
    SELECT id, message, created_at FROM replication_test ORDER BY id;
"

# =============================================================================
# STEP 3: Force WAL switch and wait for archive
# =============================================================================
echo ""
echo "--- [PITR] Step 3: Forcing WAL switch and waiting for archive ---"
# pg_switch_wal() forces the current WAL segment to be closed and archived.
# Without this, the last partial WAL segment might not yet be in /archive.
docker exec pg-primary-arch psql -U postgres -U postgres -c "SELECT pg_switch_wal();"
echo "[PITR] Waiting 10 seconds for archive_command to complete..."
sleep 10

echo "[PITR] Archived WAL segments in /archive:"
docker exec pg-primary-arch ls /archive | head -20

# =============================================================================
# STEP 4: Spin up pg-pitr recovery container
# =============================================================================
echo ""
echo "--- [PITR] Step 4: Starting pg-pitr recovery container ---"
echo "[PITR] Target time: $T_BEFORE_BAD"
echo "[PITR] Expected: good rows present, bad rows absent after recovery."

# Stop any leftover pg-pitr from a previous run
docker stop pg-pitr 2>/dev/null || true
docker rm pg-pitr 2>/dev/null || true

docker run -d \
    --name pg-pitr \
    --network pg-archive-net \
    -v pitr_backup:/var/lib/postgresql/data \
    -v wal_archive:/archive \
    -p 5438:5432 \
    postgres:15-alpine \
    bash -c "
        # recovery.signal — empty file that tells postgres to enter recovery mode.
        # The presence of this file (not standby.signal) means:
        #   recover from WAL, then STOP and promote at the target.
        # standby.signal would mean: recover and stay as a live standby.
        touch /var/lib/postgresql/data/recovery.signal

        # Append recovery settings to postgresql.auto.conf.
        # These override anything in postgresql.conf for this recovery.
        cat >> /var/lib/postgresql/data/postgresql.auto.conf <<CONF

# PITR recovery settings — appended by 03-pitr-demo.sh
restore_command = 'cp /archive/%f %p'
# restore_command: fetch WAL segments from /archive during recovery.
# postgres replays them one by one until it reaches recovery_target_time.

recovery_target_time = '$T_BEFORE_BAD'
# recovery_target_time: stop replaying WAL at this timestamp.
# Postgres applies all transactions committed at or before this time.
# Transactions after this time (bad rows) are NOT applied.

recovery_target_action = 'promote'
# recovery_target_action: what to do after reaching the target.
# 'promote' → become a standalone primary (remove recovery.signal, accept writes).
# 'pause'   → pause (useful for inspection before promoting).
# 'shutdown'→ stop postgres (rare, for scripted automation).
CONF

        chown -R postgres:postgres /var/lib/postgresql/data
        chmod 700 /var/lib/postgresql/data
        exec gosu postgres postgres -D /var/lib/postgresql/data
    "

# =============================================================================
# STEP 5: Wait for pg-pitr to finish recovery and promote
# =============================================================================
echo ""
echo "--- [PITR] Step 5: Waiting for pg-pitr to promote (finish recovery) ---"

# Poll until pg-pitr accepts connections AND is out of recovery mode.
# pg_is_in_recovery() = false means it has promoted to standalone.
ATTEMPTS=0
MAX_ATTEMPTS=30
until docker exec pg-pitr psql -U postgres -d appdb -tAc "SELECT NOT pg_is_in_recovery();" 2>/dev/null | grep -q "t"; do
    ATTEMPTS=$((ATTEMPTS + 1))
    if [ "$ATTEMPTS" -ge "$MAX_ATTEMPTS" ]; then
        echo "[PITR] ERROR: pg-pitr did not promote within 60 seconds."
        echo "[PITR] Logs from pg-pitr:"
        docker logs pg-pitr --tail 30
        docker stop pg-pitr 2>/dev/null || true
        exit 1
    fi
    echo "[PITR]   waiting for pg-pitr to promote... (${ATTEMPTS}/${MAX_ATTEMPTS})"
    sleep 2
done
echo "[PITR] pg-pitr has promoted — recovery complete."

# =============================================================================
# STEP 6: Verify PITR result
# =============================================================================
echo ""
echo "--- [PITR] Step 6: Verifying recovery result ---"
echo "[PITR] Rows on pg-pitr (should have GOOD rows, NOT bad rows):"
docker exec pg-pitr psql -U postgres -d appdb -c "
    SELECT id, message, created_at FROM replication_test ORDER BY id;
"

GOOD_COUNT=$(docker exec pg-pitr psql -U postgres -d appdb -tAc "
    SELECT COUNT(*) FROM replication_test WHERE message LIKE 'GOOD ROW%';
")
BAD_COUNT=$(docker exec pg-pitr psql -U postgres -d appdb -tAc "
    SELECT COUNT(*) FROM replication_test WHERE message LIKE 'BAD ROW%';
")

echo ""
echo "[PITR] Good rows on pg-pitr: $GOOD_COUNT (expected 3)"
echo "[PITR] Bad rows on pg-pitr:  $BAD_COUNT (expected 0)"

if [ "$GOOD_COUNT" -eq 3 ] && [ "$BAD_COUNT" -eq 0 ]; then
    echo ""
    echo "=== PITR DEMO: SUCCESS ==="
    echo "Recovered to exactly T_before_bad = $T_BEFORE_BAD"
    echo "Good rows preserved. Bad rows (after target time) not applied."
else
    echo ""
    echo "=== PITR DEMO: UNEXPECTED RESULT ==="
    echo "Check pg-pitr logs: docker logs pg-pitr"
fi

# =============================================================================
# STEP 7: Stop pg-pitr
# =============================================================================
echo ""
echo "--- [PITR] Step 7: Stopping pg-pitr ---"
docker stop pg-pitr
docker rm pg-pitr
echo "[PITR] pg-pitr stopped and removed."
echo ""
echo "NOTE: pg-pitr was promoted (standalone primary) during recovery."
echo "This is intentional — recovery_target_action=promote means it will"
echo "accept writes after recovery. It was NOT connected to pg-primary-arch."
echo "The original pitr_backup volume is now modified (promoted state)."
echo "To run PITR again: docker volume rm pitr_backup, then re-run 02-take-base-backup.sh."
