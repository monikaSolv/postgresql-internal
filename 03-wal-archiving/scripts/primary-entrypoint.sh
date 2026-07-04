#!/bin/bash
# =============================================================================
# PRIMARY ENTRYPOINT — wraps the official postgres entrypoint
# =============================================================================
# PURPOSE:
#   Fix permissions on the /archive volume before postgres starts.
#   Docker creates named volumes owned by root:root (mode 755).
#   PostgreSQL's archive_command runs as the postgres OS user and needs
#   write access to /archive. Without this fix, archive_command (cp) fails
#   with "Permission denied" and failed_count in pg_stat_archiver climbs.
#
# HOW IT WORKS:
#   This script runs as root (the default Docker container user).
#   It chowns /archive to postgres, then hands off to the official
#   docker-entrypoint.sh which handles initdb, init scripts, and
#   drops to the postgres user before starting the server.
#
# WHY NOT IN THE INIT SCRIPT?
#   /docker-entrypoint-initdb.d/ scripts run as the postgres OS user
#   (not root), so they cannot chown directories.
# =============================================================================
set -e

echo "[PRIMARY] Fixing /archive volume ownership (root → postgres)..."
chown postgres:postgres /archive
chmod 700 /archive
echo "[PRIMARY] /archive is now owned by postgres. archive_command will work."

# Hand off to the official postgres entrypoint, passing all arguments through.
# This runs initdb (if PGDATA is empty), runs init scripts, and starts postgres.
exec docker-entrypoint.sh "$@"
