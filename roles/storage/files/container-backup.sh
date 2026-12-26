#!/usr/bin/env bash
set -euo pipefail

# Read configuration from systemd Environment= or fall back to standard defaults
STORAGE_PATH="${STORAGE_PATH:-/mnt/storage}"
BACKUP_DIR="${BACKUP_DIR:-${STORAGE_PATH}/backup}"
KEEP_COUNT="${KEEP_COUNT:-10}"
KEEP_COUNT_BTRFS_SNAPSHOTS="${KEEP_COUNT_BTRFS_SNAPSHOTS:-21}"
CONTAINERS_TO_STOP="${CONTAINERS_TO_STOP:-}"

SNAPSHOT_DIR="${BACKUP_DIR}/snapshots"
MIRROR_DIR="${BACKUP_DIR}/latest_mirror"
TIMESTAMP=$(/usr/bin/date +%Y%m%d-%H%M%S)
FINAL_FILENAME="${TIMESTAMP}_storage.tar.gz"

# Ensure target directories exist inside @backup
echo "Ensuring backup, snapshot, and mirror directories exist..."
/usr/bin/mkdir -p "${BACKUP_DIR}" "${SNAPSHOT_DIR}" "${MIRROR_DIR}"

# Guarantee containers restart even if an error occurs mid-snapshot
restart_containers() {
    if [ -n "${CONTAINERS_TO_STOP}" ]; then
        echo "Restoring container services: Starting ${CONTAINERS_TO_STOP}..."
        /usr/bin/systemctl start ${CONTAINERS_TO_STOP} || true
    fi
}

# ==============================================================================
# STEP 1: ATOMIC POINT-IN-TIME BTRFS SNAPSHOT
# ==============================================================================
echo "Starting backup process at $(/usr/bin/date +%Y-%m-%d\ %H:%M:%S)..."

if [ -n "${CONTAINERS_TO_STOP}" ]; then
    trap restart_containers EXIT
    echo "Stopping container services for consistent snapshot: ${CONTAINERS_TO_STOP}..."
    /usr/bin/systemctl stop ${CONTAINERS_TO_STOP}
fi

echo "Creating read-only Btrfs snapshot: ${SNAPSHOT_DIR}/storage-${TIMESTAMP}"
/usr/bin/btrfs subvolume snapshot -r "${STORAGE_PATH}" "${SNAPSHOT_DIR}/storage-${TIMESTAMP}"

# Restart containers immediately after snapshot completes (clear EXIT trap)
if [ -n "${CONTAINERS_TO_STOP}" ]; then
    trap - EXIT
    restart_containers
fi
echo "Btrfs snapshot storage-${TIMESTAMP} completed successfully."

# ==============================================================================
# STEP 2: LIVE DIRECTORY MIRROR (rsync) & COMPRESSED ARCHIVE (tar.gz)
# ==============================================================================
TARGETS=()
[ -d "${SNAPSHOT_DIR}/storage-${TIMESTAMP}/app-data" ] && TARGETS+=("app-data")
[ -d "${SNAPSHOT_DIR}/storage-${TIMESTAMP}/gitops" ] && TARGETS+=("gitops")

if [ ${#TARGETS[@]} -gt 0 ]; then
    echo "Syncing ${TARGETS[*]} to ${MIRROR_DIR}..."
    for dir in "${TARGETS[@]}"; do
        /usr/bin/mkdir -p "${MIRROR_DIR}/${dir}"
        /usr/bin/rsync -aHAX --delete "${SNAPSHOT_DIR}/storage-${TIMESTAMP}/${dir}/" "${MIRROR_DIR}/${dir}/"
    done

    echo "Creating compressed archive ${FINAL_FILENAME}..."
    /usr/bin/tar --acls --xattrs -czf "${BACKUP_DIR}/TMP_storage.tar.gz" -C "${SNAPSHOT_DIR}/storage-${TIMESTAMP}" "${TARGETS[@]}"
    /usr/bin/mv "${BACKUP_DIR}/TMP_storage.tar.gz" "${BACKUP_DIR}/${FINAL_FILENAME}"

    cd "${BACKUP_DIR}"
    /usr/bin/ln -sfn "${FINAL_FILENAME}" "latest_storage.tar.gz"
    echo "Created archive ${FINAL_FILENAME} and updated latest_storage.tar.gz symlink."
else
    echo "No app-data or gitops directories found in snapshot; skipping rsync and tar."
fi

# ==============================================================================
# STEP 3: CLEANUP & RETENTION
# ==============================================================================
echo "Cleaning up old archives and Btrfs snapshots..."
/usr/bin/rm -f "${BACKUP_DIR}/TMP_storage.tar.gz"

# Rotate compressed archives (keep newest KEEP_COUNT)
/usr/bin/find "${BACKUP_DIR}" -maxdepth 1 -name "*_storage.tar.gz" -print0 \
    | /usr/bin/xargs -0 -r /usr/bin/ls -1tr \
    | /usr/bin/head -n -"${KEEP_COUNT}" \
    | /usr/bin/xargs -r /usr/bin/rm -f

# Rotate Btrfs snapshots inside @backup (keep newest KEEP_COUNT_BTRFS_SNAPSHOTS)
/usr/bin/find "${SNAPSHOT_DIR}" -maxdepth 1 -mindepth 1 -name "storage-*" \
    | /usr/bin/sort \
    | /usr/bin/head -n -"${KEEP_COUNT_BTRFS_SNAPSHOTS}" \
    | /usr/bin/xargs -r -n 1 /usr/bin/btrfs subvolume delete

echo "Backup completed successfully at $(/usr/bin/date +%Y-%m-%d\ %H:%M:%S)."
