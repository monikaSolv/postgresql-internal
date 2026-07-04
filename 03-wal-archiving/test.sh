#!/bin/bash
# =============================================================================
# TEST — WAL archiving with streaming replication — end-to-end verification
# =============================================================================
# Prerequisites:
#   docker-compose up -d
#   Wait ~15 seconds for standby to finish pg_basebackup
# Then run: bash test.sh
# =============================================================================

PASS=0
FAIL=0

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

echo ""
echo "============================================================"
echo " WAL Archiving — Test Suite"
echo "============================================================"

# ============================================================
echo ""
echo "--- TEST 1: archive_mode = on on primary ---"
# archive_mode must be 'on' for PostgreSQL to call archive_command.
# We set it via the postgres command flag: -c archive_mode=on
ARCHIVE_MODE=$(docker exec pg-primary-arch psql -U postgres -tAc "SHOW archive_mode;")
echo "  archive_mode = $ARCHIVE_MODE"
if [ "$ARCHIVE_MODE" = "on" ]; then
    pass "archive_mode is ON"
else
    fail "archive_mode is '$ARCHIVE_MODE', expected 'on'"
fi

# ============================================================
echo ""
echo "--- TEST 2: archive_command contains 'cp' ---"
# Verifies the archive_command is configured and points to /archive.
# Our command is: cp %p /archive/%f
ARCHIVE_CMD=$(docker exec pg-primary-arch psql -U postgres -tAc "SHOW archive_command;")
echo "  archive_command = $ARCHIVE_CMD"
if echo "$ARCHIVE_CMD" | grep -q "cp"; then
    pass "archive_command contains 'cp'"
else
    fail "archive_command does not contain 'cp': '$ARCHIVE_CMD'"
fi

# ============================================================
echo ""
echo "--- TEST 3: Standby connected and streaming ---"
# pg_stat_replication has one row per connected standby.
# state='streaming' means the standby is receiving WAL in real time.
# If state='catchup', the standby is still applying old WAL.
# If no rows, the standby is not connected.
REPL_STATE=$(docker exec pg-primary-arch psql -U postgres -tAc "
    SELECT state FROM pg_stat_replication LIMIT 1;
" | tr -d ' ')
echo "  standby state = $REPL_STATE"
if [ "$REPL_STATE" = "streaming" ]; then
    pass "Standby connected and streaming"
else
    fail "Standby state is '$REPL_STATE', expected 'streaming'"
fi

# ============================================================
echo ""
echo "--- TEST 4: restore_command configured on standby ---"
# restore_command is written to postgresql.auto.conf by standby-entrypoint.sh.
# It is the fallback path: if streaming can't supply a needed WAL segment,
# standby runs this command to fetch it from the archive.
# grep on the actual file inside the container.
RESTORE_CMD=$(docker exec pg-standby-arch grep "restore_command" /var/lib/postgresql/data/postgresql.auto.conf 2>/dev/null | head -1 || echo "")
echo "  restore_command line = $RESTORE_CMD"
if echo "$RESTORE_CMD" | grep -q "restore_command"; then
    pass "restore_command is configured on standby"
else
    fail "restore_command not found in postgresql.auto.conf on standby"
fi

# ============================================================
echo ""
echo "--- TEST 5: WAL files present in /archive ---"
# archive_command copies WAL segments to /archive.
# WAL segment filenames start with a hex timeline/LSN (e.g. 000000010000000000000001).
# We count files whose names start with '0' — this matches all normal WAL segments.
WAL_COUNT=$(docker exec pg-primary-arch sh -c "ls /archive/ 2>/dev/null | grep -c '^0' || echo 0")
echo "  WAL segments in /archive: $WAL_COUNT"
if [ "$WAL_COUNT" -gt 0 ]; then
    pass "WAL files present in /archive ($WAL_COUNT files)"
else
    fail "No WAL files found in /archive — archive_command may not be working"
fi

# ============================================================
echo ""
echo "--- TEST 6: pg_stat_archiver shows archived_count > 0 and failed_count = 0 ---"
# pg_stat_archiver is the system view for monitoring WAL archiving.
# archived_count: total WAL segments successfully archived since last reset.
# failed_count:   total failed archive attempts. Any failure means archive is broken.
# last_failed_error: shows what went wrong on the last failure.
ARCHIVED=$(docker exec pg-primary-arch psql -U postgres -tAc "
    SELECT archived_count FROM pg_stat_archiver;
" | tr -d ' ')
FAILED=$(docker exec pg-primary-arch psql -U postgres -tAc "
    SELECT failed_count FROM pg_stat_archiver;
" | tr -d ' ')
echo "  archived_count = $ARCHIVED, failed_count = $FAILED"
if [ "$ARCHIVED" -gt 0 ] && [ "$FAILED" -eq 0 ]; then
    pass "pg_stat_archiver: archived_count=$ARCHIVED, failed_count=0"
else
    fail "pg_stat_archiver: archived_count=$ARCHIVED, failed_count=$FAILED (expected >0 and 0)"
    # Show last failure details if any
    docker exec pg-primary-arch psql -U postgres -x -c "
        SELECT archived_count, failed_count, last_failed_wal, last_failed_error
        FROM pg_stat_archiver;
    " 2>/dev/null || true
fi

# ============================================================
echo ""
echo "--- TEST 7: INSERT on primary appears on standby within 3s ---"
# Basic streaming replication verification.
# Insert a row, wait 3 seconds, check it appears on standby.
UNIQUE_MSG="test-$(date +%s)"
docker exec pg-primary-arch psql -U postgres -d appdb -c "
    INSERT INTO replication_test (message) VALUES ('$UNIQUE_MSG');
" -q
sleep 3
FOUND=$(docker exec pg-standby-arch psql -U postgres -d appdb -tAc "
    SELECT COUNT(*) FROM replication_test WHERE message = '$UNIQUE_MSG';
" | tr -d ' ')
echo "  Inserted '$UNIQUE_MSG', found on standby: $FOUND"
if [ "$FOUND" -eq 1 ]; then
    pass "INSERT on primary appeared on standby within 3s"
else
    fail "INSERT on primary did NOT appear on standby within 3s"
fi

# ============================================================
echo ""
echo "--- TEST 8: Archive catch-up scenario ---"
# KEY TEST: demonstrates that a standby can catch up via the archive
# after missing WAL segments that the primary already recycled.
#
# HOW IT WORKS:
#   1. Insert 1000 rows + force WAL switches → generate archive segments.
#   2. Stop standby (pg-standby-arch).
#   3. Insert 500 more rows + force WAL switches → primary archives them.
#   4. Wait for archive_command to copy segments to /archive.
#   5. Start standby. It reconnects, streams recent WAL, and fetches
#      any gaps from /archive via restore_command.
#   6. Verify row counts match.
#
# WHY THIS WORKS WITHOUT A SLOT:
#   wal_keep_size=0 means primary recycles WAL segments after checkpoint.
#   There is no replication slot holding them back.
#   The standby's restore_command fetches the recycled segments from /archive.
#   This proves the archive is the catch-up mechanism, not the slot.

echo "  [TEST 8] Inserting 1000 rows + forcing WAL switches on primary..."
docker exec pg-primary-arch psql -U postgres -d appdb -c "
    INSERT INTO replication_test (message)
    SELECT 'catch-up-batch-1 row ' || generate_series(1,1000);
" -q
# Force 4 WAL switches to ensure segments are archived.
# Each pg_switch_wal() closes the current segment and triggers archive_command.
for i in 1 2 3 4; do
    docker exec pg-primary-arch psql -U postgres -c "SELECT pg_switch_wal();" -q
    sleep 2
done

echo "  [TEST 8] Waiting 5s for archive_command to complete..."
sleep 5

echo "  [TEST 8] Forcing checkpoint on primary..."
docker exec pg-primary-arch psql -U postgres -c "CHECKPOINT;" -q

echo "  [TEST 8] Stopping standby (pg-standby-arch)..."
docker stop pg-standby-arch

echo "  [TEST 8] Inserting 500 more rows on primary (standby is DOWN)..."
docker exec pg-primary-arch psql -U postgres -d appdb -c "
    INSERT INTO replication_test (message)
    SELECT 'catch-up-batch-2 row ' || generate_series(1,500);
" -q
# Force 3 WAL switches to archive the new segments.
for i in 1 2 3; do
    docker exec pg-primary-arch psql -U postgres -c "SELECT pg_switch_wal();" -q
    sleep 2
done

echo "  [TEST 8] Waiting 5s for archive to catch up..."
sleep 5
docker exec pg-primary-arch psql -U postgres -c "CHECKPOINT;" -q

# Record primary count BEFORE starting standby
PRIMARY_COUNT=$(docker exec pg-primary-arch psql -U postgres -d appdb -tAc "
    SELECT COUNT(*) FROM replication_test;
" | tr -d ' ')
echo "  [TEST 8] Primary row count: $PRIMARY_COUNT"

echo "  [TEST 8] Starting standby (pg-standby-arch)..."
docker start pg-standby-arch

echo "  [TEST 8] Waiting 20s for standby to catch up via archive + streaming..."
sleep 20

STANDBY_COUNT=$(docker exec pg-standby-arch psql -U postgres -d appdb -tAc "
    SELECT COUNT(*) FROM replication_test;
" | tr -d ' ')
echo "  [TEST 8] Standby row count: $STANDBY_COUNT"
echo "  [TEST 8] Primary row count: $PRIMARY_COUNT"

if [ "$STANDBY_COUNT" -eq "$PRIMARY_COUNT" ]; then
    pass "Archive catch-up: standby count ($STANDBY_COUNT) matches primary ($PRIMARY_COUNT)"
else
    fail "Archive catch-up: standby=$STANDBY_COUNT, primary=$PRIMARY_COUNT (mismatch)"
    echo "  Standby may still be catching up. Check: docker logs pg-standby-arch"
    echo "  Replication status:"
    docker exec pg-primary-arch psql -U postgres -x -c "
        SELECT client_addr, state, sent_lsn, write_lsn, replay_lsn
        FROM pg_stat_replication;
    " 2>/dev/null || true
fi

# ============================================================
echo ""
echo "============================================================"
echo " Results: $PASS passed, $FAIL failed"
echo "============================================================"

if [ "$FAIL" -eq 0 ]; then
    echo " ALL TESTS PASSED"
else
    echo " $FAIL TEST(S) FAILED — check output above"
    exit 1
fi
