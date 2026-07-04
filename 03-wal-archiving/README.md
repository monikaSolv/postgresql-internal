# WAL Archiving with Streaming Replication

## What Is WAL Archiving?

PostgreSQL writes every change to the **Write-Ahead Log (WAL)** before applying it to data files. WAL is stored as 16MB segment files in the `pg_wal/` directory.

**WAL archiving** means PostgreSQL copies each completed WAL segment to a separate location (the "archive") by running `archive_command`. In this demo the archive is a Docker volume (`/archive`). In production it would be an S3 bucket, NFS share, or dedicated backup storage.

### Why Archive WAL?

Two distinct reasons:

**1. PITR — Point-In-Time Recovery**

A base backup + archived WAL lets you restore to any point in time after the backup was taken.

```
base backup (T0)  +  archived WAL segments  =  restore to any T0 < T < now
```

Example: "Restore to 14:32:07 yesterday, before the accidental DELETE ran."

**2. Standby catch-up without a replication slot**

When a standby falls behind, it needs WAL segments to replay. If those segments are no longer in the primary's `pg_wal/` directory, the standby is stuck. With archiving, the standby uses `restore_command` to fetch them from the archive instead of needing a replication slot to hold them.

---

## The Slot vs Archive Tradeoff

This is the most important concept in this demo.

### Replication Slot

```
Primary pg_wal/:  [seg1] [seg2] [seg3] [seg4] ...
                   ↑ slot holds these until standby confirms it consumed them
```

**PRO:** Standby is guaranteed to always find the WAL it needs in `pg_wal/`.  
**CON:** If the standby is down for hours or days, `pg_wal/` grows without bound until the primary runs out of disk — and crashes.

### WAL Archive

```
Primary pg_wal/:  [seg4] [seg5]        ← small, recycled normally
/archive:         [seg1] [seg2] [seg3] [seg4] [seg5] ... ← grows, but on dedicated storage
```

**PRO:** Primary `pg_wal/` stays bounded. Standby fetches old segments from archive.  
**CON:** Archive storage must be reliable (if archive is unavailable, standby can't catch up).

### This Demo's Choice

`wal_keep_size=0MB` + NO replication slot + `archive_mode=on`.

The primary recycles WAL segments freely. The standby's `restore_command` fetches gaps from `/archive`. This is the **production-safe pattern** when you cannot tolerate unbounded `pg_wal` growth.

---

## Key Configuration Parameters

### Primary

| Parameter | Value | Effect |
|-----------|-------|--------|
| `archive_mode` | `on` | Enable WAL archiving. Without this, `archive_command` is never called. |
| `archive_command` | `cp %p /archive/%f` | Shell command to archive each WAL segment. |
| `archive_timeout` | `60` | Force a WAL segment switch every 60s (controls RPO). |
| `wal_keep_size` | `0` | Keep no extra WAL on primary disk — rely on archive for catch-up. |

### `archive_command` placeholders

```
archive_command = 'cp %p /archive/%f'
                       ─   ────────
                       │        └── %f = filename only (e.g. 000000010000000000000001)
                       └─────────── %p = full path to the WAL file on primary's disk
```

PostgreSQL substitutes `%p` and `%f` before calling the command. The command must exit `0` on success. Any non-zero exit causes PostgreSQL to retry the archive indefinitely.

In production:
```bash
archive_command = 'aws s3 cp %p s3://my-bucket/wal/%f'
archive_command = 'gsutil cp %p gs://my-bucket/wal/%f'
```

### `archive_timeout`

Without `archive_timeout`, a quiet database (few writes) might not fill a 16MB segment for hours. The partial segment sits in `pg_wal/` and is **not archived** until it's full.

`archive_timeout = 60` forces a segment switch every 60 seconds. The partial segment is closed and archived. This means the worst-case data loss window is 60 seconds — your **RPO (Recovery Point Objective)**.

```
archive_timeout = 60     → RPO ≈ 60s
archive_timeout = 10     → RPO ≈ 10s
archive_timeout = 0      → no forced switches (RPO depends on write volume)
```

Note: small `archive_timeout` values create many small segments. Each is 16MB on disk even if partially filled. Don't set it too low on high-throughput systems.

### Standby

| Parameter | Value | Effect |
|-----------|-------|--------|
| `restore_command` | `cp /archive/%f %p` | Fetch WAL segments from archive when streaming can't supply them. |

`restore_command` placeholders are the same as `archive_command` but reversed:

```
restore_command = 'cp /archive/%f %p'
                         ────────   ─
                              │     └── %p = destination path postgres wants the segment at
                              └──────── %f = filename of the segment needed
```

PostgreSQL calls this when it needs a WAL segment that isn't available via streaming. If the command succeeds (exit 0), postgres reads and replays that segment, then tries streaming again.

---

## `pg_stat_archiver` — Monitoring Archiving

Always monitor this view in production:

```sql
SELECT * FROM pg_stat_archiver;
```

| Column | Meaning |
|--------|---------|
| `archived_count` | Total WAL segments successfully archived. |
| `last_archived_wal` | Filename of most recently archived segment. |
| `last_archived_time` | When it was archived. |
| `failed_count` | Total failed archive attempts. Should always be 0. |
| `last_failed_wal` | Filename that failed (if any). |
| `last_failed_error` | Error message from last failure. |
| `stats_reset` | When statistics were last reset. |

A non-zero `failed_count` means archiving is broken. PostgreSQL will retry indefinitely. Meanwhile, `pg_wal/` will grow because PostgreSQL cannot recycle segments it hasn't successfully archived yet.

---

## `archive_status/` Directory

Inside `$PGDATA/pg_wal/archive_status/` PostgreSQL tracks archiving state per segment:

```
pg_wal/
├── 000000010000000000000001       ← current or recent WAL segments
├── archive_status/
│   ├── 000000010000000000000001.ready   ← archive_command not yet called
│   └── 000000010000000000000002.done    ← archive_command succeeded
```

- `.ready` — segment is complete and waiting for archive_command to run
- `.done`  — archive_command ran successfully; segment can be recycled

```bash
# Check archiving state on primary
docker exec pg-primary-arch ls $PGDATA/pg_wal/archive_status/
```

---

## How to Run

### Start the demo

```bash
cd custom-scripts/postgres/03-wal-archiving
docker-compose up -d

# Watch standby finish pg_basebackup (takes ~10-15s)
docker-compose logs -f pg-standby-arch

# Run all 8 tests
bash test.sh
```

### Run PITR demo (optional)

```bash
# Take a base backup first (while primary is running)
bash scripts/02-take-base-backup.sh

# Run the PITR demo (inserts good rows, bad rows, recovers to before bad rows)
bash scripts/03-pitr-demo.sh
```

### Clean up

```bash
docker-compose down -v    # -v removes all volumes
```

---

## WAL File Lifecycle — min_wal_size, max_wal_size, and Checkpoints

Understanding exactly when WAL segments are created, archived, and deleted:

```
WAL segment opened (fresh or recycled from an old segment)
    ↓
WAL records written to it (transactions)
    ↓
Segment fills to 16MB  OR  archive_timeout fires (partial segment)
    ↓
Segment is "switched" — PostgreSQL opens a new current segment
archive_status/<segment>.ready is created
    ↓
Archiver background worker runs archive_command  ← independent of checkpoints
    ↓
On success: .ready → .done
    ↓  (independently)
Checkpoint happens (scheduled by checkpoint_timeout, or triggered by max_wal_size)
    ↓
At checkpoint: PostgreSQL evaluates which segments are no longer needed:
  - past the checkpoint LSN
  - archived (.done) if archive_mode=on  ← NOT recycled until this is true
  - not needed by any active replication slot
  - not within wal_keep_size buffer
    ↓
If total WAL < min_wal_size: RECYCLE (rename old segment to a future segment number)
If total WAL ≥ min_wal_size: DELETE
```

### `min_wal_size` — a floor, not a deletion trigger

`min_wal_size` (default: 80MB) is the **minimum** PostgreSQL keeps in `pg_wal/`.

Below `min_wal_size`: old segments are **recycled** — renamed to a future segment number
and kept on disk as pre-allocated space. They are not deleted.

Above `min_wal_size`: old segments are **deleted** outright.

This is the opposite of a deletion trigger — it is a floor that ensures PostgreSQL always
has pre-allocated WAL space and avoids frequent file creation overhead.

### `max_wal_size` — triggers an extra checkpoint, not archiving

`max_wal_size` (default: 1GB) controls how much WAL can accumulate since the last
checkpoint before PostgreSQL forces an automatic (unscheduled) checkpoint.

When WAL generated since last checkpoint exceeds `max_wal_size`:
1. PostgreSQL triggers an **automatic checkpoint** (even if `checkpoint_timeout` hasn't fired)
2. After the checkpoint, eligible segments can be recycled/deleted as normal

`max_wal_size` does **not** trigger archiving. Archiving is continuous — the archiver
background worker processes segments as they become `.ready`, independently of checkpoint
activity. The checkpoint only controls *cleanup*; archiving is already done before that.

### Archiving is independent of checkpoints

The archiver background worker runs continuously alongside the main postgres process.
The moment a segment closes (full or `archive_timeout`), a `.ready` file is created
and the archiver worker picks it up immediately.

With `archive_mode=on`, PostgreSQL enforces one rule: **a segment is never
recycled/deleted until it has a `.done` file** (archive_command succeeded).
If archiving is broken (e.g. archive storage full), `pg_wal/` will grow indefinitely
because PostgreSQL cannot recycle segments it hasn't archived.

### What actually happens to old segments in pg_wal — rename, not delete

Old WAL segments are **renamed** (recycled) to future segment numbers, not deleted and
re-created. The file stays on disk, just with a new name pointing to a future position.
This is why `pg_wal` total size stays constant (at `min_wal_size`) — the rename is
atomic and there is never a gap in file count.

You can observe this live:
- `pg_wal` always contains exactly `min_wal_size / 16MB` files (default = 5 files = 80MB)
- Segment `0B` disappears and segment `16` appears in the same checkpoint cycle
- The "future" segments (e.g. `0C`, `0D`) have older timestamps than the current segment
  because they were renamed (pre-allocated) before being written to

```bash
# pg_wal always 5 files × 16MB = 80MB regardless of how much WAL has been generated
docker exec pg-primary-arch ls -lh /var/lib/postgresql/data/pg_wal
# total 80M  ← stays constant
```

### How many segments are pre-renamed ahead of the current write position?

The answer comes directly from `min_wal_size`:

```
pre-allocated segments = (min_wal_size / wal_segment_size) - 1
                       = (80MB default / 16MB) - 1
                       = 4 pre-allocated ahead of current
```

Verify on a running instance:
```sql
SHOW min_wal_size;    -- 80MB (default)
SHOW wal_segment_size;-- 16384 kB = 16MB
```

Observing this in the live `pg_wal` output:
```
000000010000000000000B  (10:30)  ← current, being written RIGHT NOW
000000010000000000000C  (10:23)  ← pre-renamed (timestamp BEFORE B — renamed while B was current)
000000010000000000000D  (10:24)  ← pre-renamed
000000010000000000000E  (10:24)  ← pre-renamed
000000010000000000000F  (10:25)  ← pre-renamed
```

C, D, E, F have timestamps **before** B because they were renamed ahead of time while B
was still being written. Total = 1 current + 4 pre-renamed = 5 = min_wal_size / segment_size.

### The rolling pre-allocation window

```
B is current, C/D/E/F are pre-renamed
    ↓
B fills up → switch to C
    ↓
B gets archived → .done
    ↓
PostgreSQL immediately renames B to segment G (next future slot)
    ↓
Pool is now: C(current) + D/E/F/G (4 pre-renamed)  ← pool size never changes
    ↓
C fills up → switch to D → B renamed to H ... and so on
```

One consumed → one recycled. The pre-allocation pool stays exactly at
`min_wal_size / segment_size` at all times on a quiet system.

### High write load adapts the pool size

PostgreSQL tracks recent WAL generation rate. Under heavy writes, it pre-allocates
**more** than `min_wal_size` worth of segments to avoid file-creation overhead during
bursts. The upper bound is `max_wal_size` (default 1GB = 64 segments).

```
Quiet system:  5 files in pg_wal  (min_wal_size = 80MB floor)
Busy system:   up to 64 files     (max_wal_size = 1GB ceiling)
```

Note: `wal_keep_size` (set to 0 in this demo) is a **replication retention** setting —
it controls how much WAL to keep for standbys beyond what checkpointing allows. It is
completely separate from `min_wal_size` (pre-allocation pool). Do not confuse the two.

### Summary table

| What | When | Note |
|------|------|------|
| `.ready` created | Segment closes (full or archive_timeout) | Archiver picks it up immediately |
| archive_command runs | Continuously, independent of checkpoints | Archiver background worker |
| `.done` created | archive_command exits 0 | Segment now eligible for recycling |
| Recycle/delete | At checkpoint only | Only if `.done` + past checkpoint LSN + not needed by slot/wal_keep_size |
| Recycle vs delete | Based on `min_wal_size` | Below floor → recycle (rename); above floor → delete |
| Extra checkpoint | When WAL since last checkpoint > `max_wal_size` | Triggers cleanup, not archiving |

---

## How to Tell If Standby Is Reading from Archive or Streaming

There is no single view that says "this standby used restore_command." You infer it from
a combination of views and logs.

### From inside the standby

```sql
-- pg_stat_wal_receiver: only populated when connected and streaming
SELECT status, sender_host, received_lsn, last_msg_receipt_time
FROM pg_stat_wal_receiver;
```

| Result | Meaning |
|--------|---------|
| `status = 'streaming'` | Connected to primary, receiving WAL directly |
| Empty result set | Not connected to primary — reading from archive OR fully caught up and idle |

```sql
-- Compare receive vs replay LSN
SELECT
    pg_is_in_recovery()           AS in_recovery,
    pg_last_wal_receive_lsn()     AS receive_lsn,   -- NULL when reading from archive
    pg_last_wal_replay_lsn()      AS replay_lsn;    -- advances as archive segments are applied
```

When reading from archive: `receive_lsn` is NULL (no streaming connection),
but `replay_lsn` keeps advancing as archived segments are replayed.
Once caught up and streaming resumes, `receive_lsn` becomes non-null again.

### From the primary

```sql
-- On primary: standby reading from archive is NOT connected → no row here
SELECT application_name, state, sent_lsn, replay_lsn, replay_lag
FROM pg_stat_replication;
```

| Result | Meaning |
|--------|---------|
| No row | Standby is down, or reading from archive (not yet reconnected) |
| `state = 'startup'` | Standby just connected, in startup phase |
| `state = 'catchup'` | Standby connected, applying WAL to catch up to primary |
| `state = 'streaming'` | Fully caught up, streaming live WAL |

### From container logs (most definitive)

```bash
docker logs pg-standby-arch 2>&1 | grep -E "archive|restore|streaming|started"
```

Key lines:
```
# Reading from archive:
LOG:  restored log file "000000010000000000000005" from archive

# Switched back to streaming after catch-up:
LOG:  started streaming WAL from primary at 0/5000000 on timeline 1
```

The `restored log file ... from archive` lines are the definitive proof. You will see
one per segment fetched from archive, then the `started streaming` line once caught up.

---

## The Catch-Up Scenario (Test 8)

Test 8 in `test.sh` proves the archive is the catch-up mechanism:

1. Insert 1000 rows on primary + force WAL switches → segments archived.
2. **Stop standby** (`docker stop pg-standby-arch`).
3. Insert 500 more rows + force WAL switches → segments archived. Primary recycles old segments.
4. **Start standby** (`docker start pg-standby-arch`).
5. Standby reconnects to primary via streaming. For any segments it missed that primary no longer has in `pg_wal/`, it calls `restore_command` to fetch them from `/archive`.
6. Verify row counts match.

This would fail without archiving — the standby would error with "requested WAL segment has already been removed."

---

## Manual Step-by-Step Test: Archive Catch-Up

The following is what `test.sh` does automatically in Test 8, broken into manual steps
so you can observe each stage as it happens.

### Check /archive contents

The `/archive` is a Docker named volume. On Mac, Docker volumes live inside a Linux VM —
you cannot `ls` them from the host. Access them through the container:

```bash
# List all archived WAL segments
docker exec pg-primary-arch ls -lh /archive

# Count segments
docker exec pg-primary-arch ls /archive | wc -l

# Watch archive grow in real time
watch -n 5 'docker exec pg-primary-arch ls /archive | wc -l'

# See archive_status — .done = archived, .ready = queued
docker exec pg-primary-arch ls /var/lib/postgresql/data/pg_wal/archive_status/
```

WAL segment filenames look like `000000010000000000000003` — the last 8 hex digits are the
segment number, incrementing monotonically.

### Phase 1 — Establish baseline

```bash
# Standby should be streaming, lag = 0
psql -h localhost -p 5436 -U postgres -d appdb \
    -c "SELECT application_name, state, replay_lag FROM pg_stat_replication;"

# Archive should have files, failed_count = 0
psql -h localhost -p 5436 -U postgres -d appdb \
    -c "SELECT archived_count, failed_count, last_archived_wal FROM pg_stat_archiver;"

# Row counts should match
psql -h localhost -p 5436 -U postgres -d appdb -c "SELECT count(*) AS primary_rows FROM replication_test;"
psql -h localhost -p 5437 -U postgres -d appdb -c "SELECT count(*) AS standby_rows FROM replication_test;"
```

### Phase 2 — Generate WAL and force archiving

```bash
# Insert data and force WAL segment switches (each switch = new segment → archived)
for i in 1 2 3; do
    psql -h localhost -p 5436 -U postgres -d appdb \
        -c "INSERT INTO replication_test (message) SELECT 'batch-$i-' || g FROM generate_series(1,500) g;"
    psql -h localhost -p 5436 -U postgres -d appdb -c "SELECT pg_switch_wal();"
    sleep 2    # give archive_command (cp) time to complete
done

# Check archive grew
docker exec pg-primary-arch ls -lh /archive
psql -h localhost -p 5436 -U postgres -d appdb \
    -c "SELECT archived_count, last_archived_wal FROM pg_stat_archiver;"

# Force checkpoint — allows PostgreSQL to recycle segments that are already archived
psql -h localhost -p 5436 -U postgres -d appdb -c "CHECKPOINT;"
```

### Phase 3 — Stop standby and write more data (create the gap)

```bash
# Stop standby
docker stop pg-standby-arch

# Confirm gone
docker ps | grep pg-standby-arch    # should return nothing

# Write data while standby is offline
psql -h localhost -p 5436 -U postgres -d appdb \
    -c "INSERT INTO replication_test (message) SELECT 'while-down-' || g FROM generate_series(1,500) g;"

# Switch WAL — these new segments go to archive only (standby not here)
psql -h localhost -p 5436 -U postgres -d appdb -c "SELECT pg_switch_wal();"
sleep 5
psql -h localhost -p 5436 -U postgres -d appdb -c "CHECKPOINT;"

# Record primary row count
psql -h localhost -p 5436 -U postgres -d appdb -c "SELECT count(*) AS primary_rows FROM replication_test;"
```

### Phase 4 — Verify WAL is archived but recycled from pg_wal

```bash
# Old segments should be gone from pg_wal (wal_keep_size=0, no slot, already archived)
docker exec pg-primary-arch ls /var/lib/postgresql/data/pg_wal/

# But present in archive (archive_command ran before recycling)
docker exec pg-primary-arch ls -lh /archive

# archive_status shows .done for recycled segments
docker exec pg-primary-arch ls /var/lib/postgresql/data/pg_wal/archive_status/
```

### Phase 5 — Restart standby and watch recovery via archive

```bash
docker start pg-standby-arch

# Watch logs — look for "restored log file ... from archive"
docker logs -f pg-standby-arch
# Key lines:
#   LOG: restored log file "000000010000000000000007" from archive
#   LOG: started streaming WAL from primary at 0/7000000 on timeline 1
# (Ctrl+C to stop)

# Wait ~20s for full catch-up
sleep 20

# Verify counts match
psql -h localhost -p 5436 -U postgres -d appdb -c "SELECT count(*) AS primary_rows FROM replication_test;"
psql -h localhost -p 5437 -U postgres -d appdb -c "SELECT count(*) AS standby_rows FROM replication_test;"

# Confirm standby is streaming again (not reading from archive)
psql -h localhost -p 5437 -U postgres -d appdb \
    -c "SELECT status, received_lsn FROM pg_stat_wal_receiver;"
# status = 'streaming' → back to live replication
```

---

## PITR — Point-In-Time Recovery

### What It Is

PITR lets you recover a database to any specific point in time after a base backup was taken. This is the standard PostgreSQL disaster recovery approach.

### How It Works

```
1. Base backup (pg_basebackup)
   │
   ├── [INSERT good rows]   ← T_before_bad
   │
   ├── [INSERT bad rows]    ← accidental damage
   │
   └── Now

Recovery: restore base backup + replay WAL up to T_before_bad
Result: good rows present, bad rows never applied
```

### Running PITR

```bash
# Step 1: Take base backup (before or after the damage occurs — ideally before)
bash scripts/02-take-base-backup.sh

# Step 2: Run the demo
bash scripts/03-pitr-demo.sh
```

### Recovery Configuration

PostgreSQL enters PITR recovery when `PGDATA` contains a `recovery.signal` file (not `standby.signal`). The difference:

| File | Behavior |
|------|---------|
| `standby.signal` | Enter recovery, then stay as a live standby |
| `recovery.signal` | Enter recovery, then stop and promote at the target |

Recovery parameters (set in `postgresql.auto.conf` or `postgresql.conf`):

| Parameter | Description |
|-----------|-------------|
| `restore_command` | Fetch WAL segments from archive during recovery |
| `recovery_target_time` | Stop recovering at this timestamp |
| `recovery_target_lsn` | Stop recovering at this WAL position (e.g. `0/1A000000`) |
| `recovery_target_action` | What to do after reaching target: `promote`, `pause`, or `shutdown` |

`recovery_target_lsn` is more precise than `recovery_target_time` (not subject to clock skew). Use it when you know the exact LSN to stop at (e.g. from `pg_waldump` output).

---

## Ports

| Container | External Port | Notes |
|-----------|--------------|-------|
| `pg-primary-arch` | 5436 | Does not conflict with 01 (5432/5433) or 02 (5434/5435) |
| `pg-standby-arch` | 5437 | |
| `pg-pitr` | 5438 | Only active during 03-pitr-demo.sh |

---

## VM Equivalent Setup

If you were setting this up on real VMs instead of Docker:

### Primary VM

```bash
# /etc/postgresql/15/main/postgresql.conf
wal_level = replica
max_wal_senders = 5
archive_mode = on
archive_command = 'cp %p /mnt/wal-archive/%f'
archive_timeout = 60
wal_keep_size = 0

# /etc/postgresql/15/main/pg_hba.conf
host  replication  replicator  <standby-ip>/32  scram-sha-256
```

```bash
sudo systemctl reload postgresql
```

### Standby VM

```bash
# Stop postgres, clear PGDATA
sudo systemctl stop postgresql
sudo rm -rf /var/lib/postgresql/15/main/*

# Take base backup from primary
sudo -u postgres PGPASSWORD=replicator_pass pg_basebackup \
    -h <primary-ip> -U replicator -p 5432 \
    -D /var/lib/postgresql/15/main \
    -Xs -R -P --checkpoint=fast

# Append restore_command
sudo -u postgres bash -c "
    cat >> /var/lib/postgresql/15/main/postgresql.auto.conf <<EOF
restore_command = 'cp /mnt/wal-archive/%f %p'
EOF"

sudo systemctl start postgresql
```

The archive directory `/mnt/wal-archive` must be:
- Mounted on the primary (for writing via archive_command)
- Mounted on the standby (for reading via restore_command)
- NFS share, S3 bucket via s3fs/goofys, or any shared storage

---

## Archive Cleanup — PostgreSQL Never Auto-Deletes Archive Files

**PostgreSQL only writes to the archive. It never deletes from it.**

The archive grows indefinitely. Cleanup is the operator's responsibility. There are three
approaches depending on your setup.

### When is it safe to delete a segment?

A WAL segment in the archive can be safely deleted when no restore will ever need it:
- It is older than the WAL start position of your **oldest kept base backup**
- The standby has already consumed it and is past it

Deleting too aggressively means a PITR restore can fail mid-recovery if it can't find a
needed segment. Always clean based on backup retention, not time.

### The `.backup` file tells you the cutoff

When `pg_basebackup` completes, it writes a `.backup` file to the archive:
```
000000010000000000000003.00000028.backup
└──────────────────────┘ └──────┘
   WAL segment where         byte offset within the segment where the backup started
   the backup started
```

The segment number in this filename is the **minimum segment you must keep** for this
backup to be usable for PITR. Segments 01 and 02 (before segment 03) are safe to delete
after a newer base backup has been taken — they're before this backup's starting WAL position.

### Option 1: `pg_archivecleanup` (PostgreSQL built-in)

```bash
# Syntax: pg_archivecleanup <archive_dir> <oldest_segment_to_keep>
# Deletes all segments OLDER than the named segment

# Example: safe to clean up everything before your current backup's WAL start
docker exec pg-primary-arch pg_archivecleanup /archive 000000010000000000000003

# Dry run first (print what would be deleted without deleting)
docker exec pg-primary-arch pg_archivecleanup -n /archive 000000010000000000000003
```

`pg_archivecleanup` also respects `.backup` files — it will not delete a segment
referenced by a `.backup` file even if the segment number predates your cutoff.

Typically run after taking a new base backup:
```bash
# After new backup: clean up WAL older than the new backup's WAL start position
pg_archivecleanup /archive <new_backup_wal_start_segment>
```

### Option 2: pgBackRest (recommended — automatic retention)

If you use pgBackRest (which handles backup + WAL archiving together), it manages
archive cleanup automatically via its retention policy. After each backup, pgBackRest
runs its `expire` command to remove WAL segments older than the oldest retained backup.

```ini
# pgbackrest.conf
[global]
repo-retention-full=2          # keep 2 full backups
repo-retention-archive=2       # keep WAL for the 2 most recent full backups
                                # WAL older than that is automatically expired
```

pgBackRest's `archive_command` and `restore_command` both point to pgBackRest, which
handles archiving AND expiry in one integrated flow.

### Option 3: Manual deletion (use with care)

If you know exactly what you're doing:
```bash
# List segments and their ages
docker exec pg-primary-arch ls -lth /archive

# Delete a specific old segment (only after confirming no backup needs it)
docker exec pg-primary-arch rm /archive/000000010000000000000001
```

Never delete the `.backup` file unless you are also deleting the base backup it
corresponds to.

### Archive size grows because `archive_timeout` creates many segments

With `archive_timeout=60`, PostgreSQL forces a WAL segment switch every 60 seconds.
Each switch produces a new 16MB file in the archive — even if only a few bytes were
written in that 60 seconds. On a low-traffic system this adds up quickly:

```
archive_timeout=60  →  1 segment/minute  →  ~1.4 GB/day  →  ~43 GB/month
archive_timeout=300 →  1 segment/5min    →  ~290 MB/day  →  ~8.5 GB/month
```

In production, balance your RPO requirement against archive storage cost.

---

## Troubleshooting

**archive_command never runs / archived_count stays 0**
- Check `pg_stat_archiver.last_failed_error`
- Ensure the archive directory exists and is writable by the postgres user
- `docker exec pg-primary-arch ls -la /archive/`

**Standby stuck in recovery, not catching up**
- Check `docker logs pg-standby-arch`
- Verify restore_command is in `postgresql.auto.conf` on standby
- Check archive has the needed segments: `docker exec pg-primary-arch ls /archive/`
- `SELECT * FROM pg_stat_replication;` on primary — is standby even connected?

**pg_wal growing on primary despite wal_keep_size=0**
- Check `pg_stat_archiver.failed_count` — failed archives prevent WAL recycling
- PostgreSQL cannot recycle a segment it hasn't successfully archived

**PITR: pg-pitr never promotes**
- Check `docker logs pg-pitr`
- `recovery_target_time` might be before any changes (nothing to recover)
- Archive might not have all needed segments (check `ls /archive/`)
- Try `recovery_target_action = 'pause'` to inspect state before promote

**Standby row count doesn't match primary after Test 8**
- Standby may still be catching up — wait longer and re-check
- `docker exec pg-standby-arch psql -U postgres -x -c "SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn();"`
- Compare against primary: `docker exec pg-primary-arch psql -U postgres -c "SELECT pg_current_wal_lsn();"`
