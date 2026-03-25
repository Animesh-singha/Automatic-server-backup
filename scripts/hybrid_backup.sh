#!/bin/bash

# ==============================================================================
# HYBRID AUTOMATED BACKUP SCRIPT
# ==============================================================================
# - Per-database backups with custom format
# - Fast zstd compression
# - Atomic flock locking
# - Retry logic with verification
# - Failed backup handling
# - Dry-run mode
# - Bandwidth limiting
# ==============================================================================

# FAIL SAFETY
set -euo pipefail
umask 077

# =============================================================================
# CONFIGURATION LOADING
# =============================================================================

CONFIG_FILE="${1:-/etc/backup-system/backup.conf}"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Configuration file not found at $CONFIG_FILE"
    echo "Usage: $0 [config_file]"
    exit 1
fi

source "$CONFIG_FILE"

# =============================================================================
# DERIVED VARIABLES
# =============================================================================

DATE=$(date +"%Y-%m-%d_%H-%M-%S")
BACKUP_ROOT="$BASE_BACKUP_DIR/$DATE"
START_TIME=$(date +%s)
FAILED=false
UPLOAD_ERRORS=0

# Ensure backup directory exists and secure log file
if [[ "$DRY_RUN" == false ]]; then
    mkdir -p "$BASE_BACKUP_DIR" "$FAILED_BACKUP_DIR"
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
fi

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

log() {
    local msg="[$(date '+%F %T')] $1"
    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] $msg"
    else
        echo "$msg" | tee -a "$LOG_FILE"
    fi
}

alert() {
    local msg="$1"
    local subject="${2:-Backup Alert $(hostname)}"
    
    log "ALERT: $msg"
    
    if [[ "$DRY_RUN" == true ]]; then
        echo "[DRY-RUN] Would send email: $subject"
        return
    fi
    
    if [[ -n "$ALERT_EMAIL" ]] && command -v mail &>/dev/null; then
        echo "$msg" | mail -s "$subject" "$ALERT_EMAIL" 2>/dev/null || true
    fi
}

format_bytes() {
    local bytes=$1
    if (( bytes < 1024 )); then
        echo "${bytes}B"
    elif (( bytes < 1048576 )); then
        echo "$((bytes / 1024))KB"
    elif (( bytes < 1073741824 )); then
        echo "$((bytes / 1048576))MB"
    else
        echo "$((bytes / 1073741824))GB"
    fi
}

format_duration() {
    local seconds=$1
    local hours=$((seconds / 3600))
    local minutes=$(((seconds % 3600) / 60))
    local secs=$((seconds % 60))
    
    if (( hours > 0 )); then
        echo "${hours}h ${minutes}m ${secs}s"
    elif (( minutes > 0 )); then
        echo "${minutes}m ${secs}s"
    else
        echo "${secs}s"
    fi
}

# =============================================================================
# LOCKING (Atomic with flock)
# =============================================================================

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    alert "Backup is already running. Aborting."
    exit 1
fi

# =============================================================================
# CLEANUP ON FAILURE
# =============================================================================

cleanup_on_fail() {
    if [[ "$FAILED" == true && -d "$BACKUP_ROOT" && "$DRY_RUN" == false ]]; then
        log "Moving failed backup to $FAILED_BACKUP_DIR/"
        mkdir -p "$FAILED_BACKUP_DIR"
        mv "$BACKUP_ROOT" "$FAILED_BACKUP_DIR/" 2>/dev/null || true
        alert "Backup failed and moved to failed directory"
    fi
}

trap 'FAILED=true' ERR
trap cleanup_on_fail EXIT

# =============================================================================
# PRE-FLIGHT CHECKS
# =============================================================================

log "Starting backup process..."
log "Performing pre-flight checks..."

# A. Dependency Check
REQUIRED_TOOLS="rclone psql pg_dump pg_dumpall pg_restore pg_isready tar zstd sha256sum jq"
for cmd in $REQUIRED_TOOLS; do
    if ! command -v "$cmd" &>/dev/null; then
        alert "CRITICAL: Missing required tool: $cmd"
        exit 1
    fi
done
log "✓ All required tools available"

# B. Disk Space Check
if [[ "$DRY_RUN" == false ]]; then
    AVAILABLE_MB=$(df -m "$BASE_BACKUP_DIR" | awk 'NR==2 {print $4}')
    if (( AVAILABLE_MB < MIN_FREE_SPACE_MB )); then
        alert "CRITICAL: Insufficient disk space. Available: ${AVAILABLE_MB}MB, Required: ${MIN_FREE_SPACE_MB}MB"
        exit 1
    fi
    log "✓ Disk space available: ${AVAILABLE_MB}MB"
fi

# C. PostgreSQL Check
if ! pg_isready -q 2>/dev/null; then
    alert "CRITICAL: PostgreSQL is not running"
    exit 1
fi
log "✓ PostgreSQL is running"

# D. Rclone Connectivity Check
if [[ "$DRY_RUN" == false ]]; then
    if ! rclone lsd "$RCLONE_REMOTE:" &>/dev/null; then
        alert "CRITICAL: Cannot connect to rclone remote '$RCLONE_REMOTE'"
        exit 1
    fi
    log "✓ Cloud storage accessible"
fi

# =============================================================================
# DRY-RUN EXIT
# =============================================================================

if [[ "$DRY_RUN" == true ]]; then
    log "=== DRY-RUN MODE ==="
    log "Would create backup structure at: $BACKUP_ROOT"
    log "Would backup PostgreSQL globals to: $BACKUP_ROOT/globals/roles.sql"
    
    DATABASES=$(sudo -u postgres psql -Atc "SELECT datname FROM pg_database WHERE datistemplate=false AND datname NOT IN ('postgres');" 2>/dev/null || echo "")
    
    log "Would backup databases individually:"
    while IFS= read -r db; do
        [[ -z "$db" ]] && continue
        log "  - $db → $BACKUP_ROOT/databases/$db/"
    done <<< "$DATABASES"
    
    log "Would backup web files: $WEB_DIR → $BACKUP_ROOT/files/www.tar.zst"
    log "Would generate checksums: $BACKUP_ROOT/checksums.sha256"
    log "Would upload to: $RCLONE_REMOTE:$DEST_FOLDER/$DATE"
    log "Would verify upload integrity"
    log "Would apply retention policy (${RETENTION_DAYS} days)"
    log ""
    log "=== DRY-RUN COMPLETE (no changes made) ==="
    exit 0
fi

# =============================================================================
# PREPARE BACKUP STRUCTURE
# =============================================================================

log "Creating backup directory structure..."
mkdir -p "$BACKUP_ROOT"/{globals,databases,files,logs}

# =============================================================================
# 1. BACKUP POSTGRESQL GLOBALS
# =============================================================================

log "Backing up PostgreSQL globals (roles, users, permissions)..."

GLOBALS_FILE="$BACKUP_ROOT/globals/roles.sql"

if sudo -u postgres pg_dumpall --globals-only > "$GLOBALS_FILE" 2>>"$BACKUP_ROOT/logs/globals_error.log"; then
    GLOBALS_SIZE=$(stat -c%s "$GLOBALS_FILE")
    log "✓ Globals backup complete: $(format_bytes $GLOBALS_SIZE)"
else
    alert "ERROR: Failed to backup PostgreSQL globals"
    FAILED=true
    exit 1
fi

# =============================================================================
# 2. BACKUP DATABASES (Per-Database)
# =============================================================================

log "Discovering databases..."

DATABASES=$(sudo -u postgres psql -Atc \
    "SELECT datname FROM pg_database WHERE datistemplate=false AND datname NOT IN ('postgres');" \
    2>>"$BACKUP_ROOT/logs/db_list_error.log")

if [[ -z "$DATABASES" ]]; then
    log "WARNING: No user databases found to backup"
else
    DB_COUNT=0
    DB_TOTAL_SIZE=0
    
    while IFS= read -r db; do
        [[ -z "$db" ]] && continue
        
        log "Backing up database: $db"
        
        DB_DIR="$BACKUP_ROOT/databases/$db"
        mkdir -p "$DB_DIR"
        
        DUMP_FILE="$DB_DIR/${db}.dump"
        
        if sudo -u postgres pg_dump \
            --format=custom \
            --file="$DUMP_FILE" \
            --verbose \
            "$db" 2>>"$BACKUP_ROOT/logs/${db}_dump_error.log"; then
            
            DUMP_SIZE=$(stat -c%s "$DUMP_FILE")
            
            if (( DUMP_SIZE < MIN_DB_SIZE_BYTES )); then
                alert "ERROR: Database backup too small: $db (${DUMP_SIZE} bytes < ${MIN_DB_SIZE_BYTES} bytes)"
                FAILED=true
                exit 1
            fi
            
            if [[ "$ENABLE_DB_INTEGRITY_TEST" == true ]]; then
                log "  Testing backup integrity..."
                if pg_restore --list "$DUMP_FILE" >/dev/null 2>>"$BACKUP_ROOT/logs/${db}_verify_error.log"; then
                    log "  ✓ Integrity test passed"
                else
                    alert "ERROR: Backup integrity test failed for database: $db"
                    FAILED=true
                    exit 1
                fi
            fi
            
            jq -n \
                --arg db "$db" \
                --arg time "$(date -Iseconds)" \
                --arg server "$(hostname)" \
                --arg size "$DUMP_SIZE" \
                --arg format "custom" \
                '{
                    database: $db,
                    backup_time: $time,
                    server: $server,
                    size_bytes: ($size | tonumber),
                    format: $format,
                    pg_version: "'$(sudo -u postgres psql -Atc "SHOW server_version;" 2>/dev/null)'"
                }' > "$DB_DIR/metadata.json"
            
            log "  ✓ Database $db backed up: $(format_bytes $DUMP_SIZE)"
            ((DB_COUNT++))
            DB_TOTAL_SIZE=$((DB_TOTAL_SIZE + DUMP_SIZE))
        else
            alert "ERROR: Failed to backup database: $db"
            FAILED=true
            exit 1
        fi
    done <<< "$DATABASES"
    
    log "✓ Backed up $DB_COUNT databases, total size: $(format_bytes $DB_TOTAL_SIZE)"
fi

# =============================================================================
# 3. BACKUP WEB FILES
# =============================================================================

log "Backing up web files from $WEB_DIR..."

FILES_ARCHIVE="$BACKUP_ROOT/files/www.tar.zst"

if tar --exclude=node_modules \
       --exclude=cache \
       --exclude=.cache \
       --exclude=logs \
       --exclude=tmp \
       --exclude=.tmp \
       --exclude=vendor/cache \
       --exclude=storage/logs \
       --exclude=storage/framework/cache \
       -cf - "$WEB_DIR" 2>>"$BACKUP_ROOT/logs/tar_error.log" \
   | zstd -$ZSTD_LEVEL -o "$FILES_ARCHIVE" 2>>"$BACKUP_ROOT/logs/zstd_error.log"; then
    
    FILES_SIZE=$(stat -c%s "$FILES_ARCHIVE")
    
    if (( FILES_SIZE < MIN_FILES_SIZE_BYTES )); then
        alert "ERROR: Files backup too small (${FILES_SIZE} bytes < ${MIN_FILES_SIZE_BYTES} bytes)"
        FAILED=true
        exit 1
    fi
    
    log "Testing archive integrity..."
    if zstd -t "$FILES_ARCHIVE" 2>>"$BACKUP_ROOT/logs/zstd_verify_error.log"; then
        log "✓ Web files backup complete: $(format_bytes $FILES_SIZE)"
    else
        alert "ERROR: Archive integrity test failed"
        FAILED=true
        exit 1
    fi
else
    alert "ERROR: Failed to backup web files"
    FAILED=true
    exit 1
fi

# =============================================================================
# 4. GENERATE CHECKSUMS
# =============================================================================

log "Generating SHA256 checksums..."

cd "$BACKUP_ROOT"
if find . -type f \( -name "*.sql" -o -name "*.dump" -o -name "*.zst" -o -name "*.json" \) \
    -exec sha256sum {} \; > checksums.sha256 2>>"$BACKUP_ROOT/logs/checksum_error.log"; then
    CHECKSUM_COUNT=$(wc -l < checksums.sha256)
    log "✓ Generated checksums for $CHECKSUM_COUNT files"
else
    alert "WARNING: Failed to generate some checksums"
fi

# =============================================================================
# 5. CLOUD UPLOAD WITH RETRY
# =============================================================================

log "Uploading backup to cloud storage..."

upload_with_retry() {
    local attempts=0
    local max_attempts=$UPLOAD_RETRIES
    
    local bwlimit_flag=""
    if [[ -n "$BW_LIMIT" ]]; then
        bwlimit_flag="--bwlimit $BW_LIMIT"
        log "Using bandwidth limit: $BW_LIMIT"
    fi
    
    while (( attempts < max_attempts )); do
        ((attempts++))
        
        log "Upload attempt $attempts/$max_attempts..."
        
        if rclone copy "$BACKUP_ROOT" \
            "$RCLONE_REMOTE:$DEST_FOLDER/$DATE" \
            --transfers $RCLONE_TRANSFERS \
            --checkers $RCLONE_CHECKERS \
            --checksum \
            $bwlimit_flag \
            --log-file="$BACKUP_ROOT/logs/rclone.log" \
            --log-level INFO \
            --stats 30s \
            2>>"$BACKUP_ROOT/logs/rclone_error.log"; then
            
            log "✓ Upload completed successfully"
            return 0
        else
            log "⚠ Upload attempt $attempts failed"
            
            if (( attempts < max_attempts )); then
                log "Retrying in ${UPLOAD_RETRY_DELAY}s..."
                sleep $UPLOAD_RETRY_DELAY
            else
                alert "ERROR: Upload failed after $max_attempts attempts"
                UPLOAD_ERRORS=1
                return 1
            fi
        fi
    done
}

if ! upload_with_retry; then
    FAILED=true
fi

# =============================================================================
# 6. VERIFY UPLOAD
# =============================================================================

if [[ "$FAILED" == false && "$ENABLE_FULL_VERIFICATION" == true ]]; then
    log "Verifying upload integrity (this may take a while)..."
    
    if rclone check "$BACKUP_ROOT" \
        "$RCLONE_REMOTE:$DEST_FOLDER/$DATE" \
        --one-way \
        --log-file="$BACKUP_ROOT/logs/verify.log" \
        --log-level INFO \
        2>>"$BACKUP_ROOT/logs/verify_error.log"; then
        
        log "✓ Upload verification passed - all files match"
    else
        alert "ERROR: Upload verification failed - files do not match"
        FAILED=true
    fi
elif [[ "$FAILED" == false ]]; then
    log "Quick verification: checking if files exist on remote..."
    
    REMOTE_FILE_COUNT=$(rclone lsf "$RCLONE_REMOTE:$DEST_FOLDER/$DATE" --recursive 2>/dev/null | wc -l)
    LOCAL_FILE_COUNT=$(find "$BACKUP_ROOT" -type f | wc -l)
    
    if (( REMOTE_FILE_COUNT == LOCAL_FILE_COUNT )); then
        log "✓ Quick verification passed ($REMOTE_FILE_COUNT files uploaded)"
    else
        alert "WARNING: File count mismatch (Local: $LOCAL_FILE_COUNT, Remote: $REMOTE_FILE_COUNT)"
    fi
fi

# =============================================================================
# 7. RETENTION POLICY
# =============================================================================

log "Applying retention policies..."

# Local retention
log "Cleaning local backups older than $RETENTION_DAYS days..."
OLD_LOCAL_COUNT=$(find "$BASE_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
    -not -name "failed" \
    -mtime +$RETENTION_DAYS 2>/dev/null | wc -l)

if (( OLD_LOCAL_COUNT > 0 )); then
    find "$BASE_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
        -not -name "failed" \
        -mtime +$RETENTION_DAYS \
        -exec rm -rf {} \; 2>/dev/null || true
    log "✓ Deleted $OLD_LOCAL_COUNT old local backup(s)"
else
    log "  No old local backups to delete"
fi

# Cloud retention
log "Cleaning remote backups older than $RETENTION_DAYS days..."
OLD_REMOTE=$(rclone lsf "$RCLONE_REMOTE:$DEST_FOLDER" \
    --dirs-only \
    --min-age ${RETENTION_DAYS}d 2>/dev/null | wc -l)

if (( OLD_REMOTE > 0 )); then
    rclone lsf "$RCLONE_REMOTE:$DEST_FOLDER" \
        --dirs-only \
        --min-age ${RETENTION_DAYS}d 2>/dev/null |
    while IFS= read -r dir; do
        [[ -z "$dir" ]] && continue
        log "  Deleting remote backup: $dir"
        rclone purge "$RCLONE_REMOTE:$DEST_FOLDER/$dir" 2>/dev/null || \
            log "  WARNING: Failed to delete $dir"
    done
    log "✓ Deleted $OLD_REMOTE old remote backup(s)"
else
    log "  No old remote backups to delete"
fi

# Failed backups retention
log "Cleaning failed backups older than $FAILED_RETENTION_DAYS days..."
OLD_FAILED=$(find "$FAILED_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
    -mtime +$FAILED_RETENTION_DAYS 2>/dev/null | wc -l)

if (( OLD_FAILED > 0 )); then
    find "$FAILED_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
        -mtime +$FAILED_RETENTION_DAYS \
        -exec rm -rf {} \; 2>/dev/null || true
    log "✓ Deleted $OLD_FAILED old failed backup(s)"
else
    log "  No old failed backups to delete"
fi

# =============================================================================
# 8. FINAL STATISTICS
# =============================================================================

DURATION=$(($(date +%s) - START_TIME))

LOCAL_BACKUP_COUNT=$(find "$BASE_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
    -not -name "failed" 2>/dev/null | wc -l)

REMOTE_BACKUP_COUNT=$(rclone lsf "$RCLONE_REMOTE:$DEST_FOLDER" \
    --dirs-only 2>/dev/null | wc -l || echo "unknown")

BACKUP_SIZE=$(du -sb "$BACKUP_ROOT" 2>/dev/null | awk '{print $1}')

log "================================================================"
log "BACKUP SUMMARY"
log "================================================================"
log "Status: $([ "$FAILED" == false ] && echo "SUCCESS" || echo "FAILED")"
log "Duration: $(format_duration $DURATION)"
log "Backup location: $BACKUP_ROOT"
log "Backup size: $(format_bytes $BACKUP_SIZE)"
log "Local backups: $LOCAL_BACKUP_COUNT"
log "Remote backups: $REMOTE_BACKUP_COUNT"
log "================================================================"

# =============================================================================
# 9. NOTIFICATIONS
# =============================================================================

if [[ "$FAILED" == false ]]; then
    log "✓ Backup completed SUCCESSFULLY"
    
    touch "$BASE_BACKUP_DIR/last_success"
    echo "$DATE" > "$BASE_BACKUP_DIR/last_success"
    
    if [[ "$ENABLE_SUCCESS_EMAIL" == true && -n "$ALERT_EMAIL" ]]; then
        alert "Backup completed successfully in $(format_duration $DURATION). Size: $(format_bytes $BACKUP_SIZE)" \
              "✅ Backup SUCCESS: $(hostname)"
    fi
    
    if [[ -n "$HEARTBEAT_URL" ]]; then
        curl -fsS --retry 3 "$HEARTBEAT_URL" &>/dev/null || \
            log "WARNING: Failed to ping heartbeat URL"
    fi
    
    exit 0
else
    alert "Backup completed with ERRORS in $(format_duration $DURATION)" \
          "❌ Backup FAILED: $(hostname)"
    exit 1
fi
