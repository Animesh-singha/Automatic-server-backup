#!/bin/bash

# ==============================================================================
# BACKUP VALIDATION WRAPPER - PRODUCTION GRADE
# ==============================================================================
# Robust validation with comprehensive checks
# All issues fixed: cloud verification, email handling, complete script
# ==============================================================================

set -euo pipefail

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
# VARIABLES (Derived from config)
# =============================================================================

LOG_FILE="${LOG_FILE%.*}_validation.log"  # e.g., /var/log/server_backup_validation.log
BACKUP_SCRIPT="$BACKUP_SCRIPT_PATH"
LAST_SUCCESS_FILE="$BASE_BACKUP_DIR/last_success"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

log() {
    echo "[$(date '+%F %T')] $1" | tee -a "$LOG_FILE"
}

send_email() {
    local subject="$1"
    local body="$2"
    
    if [[ -z "$ALERT_EMAIL" ]]; then
        log "WARNING: ALERT_EMAIL not configured, cannot send email"
        return 1
    fi
    
    if ! command -v mail &>/dev/null; then
        log "WARNING: 'mail' command not found, cannot send email"
        log "Email subject would have been: $subject"
        return 1
    fi
    
    if echo "$body" | mail -s "$subject" "$ALERT_EMAIL" 2>/dev/null; then
        log "Email sent successfully to: $ALERT_EMAIL"
        return 0
    else
        log "ERROR: Failed to send email"
        return 1
    fi
}

# ==============================================================================
# PRE-EXECUTION CHECKS
# ==============================================================================

log "Starting backup validation wrapper..."

if [[ ! -f "$BACKUP_SCRIPT" ]]; then
    ERROR_MSG="Backup script not found: $BACKUP_SCRIPT"
    log "❌ ERROR: $ERROR_MSG"
    send_email "❌ Backup ERROR: $(hostname)" "$ERROR_MSG"
    exit 1
fi

if [[ ! -r "$BACKUP_SCRIPT" ]]; then
    ERROR_MSG="Backup script not readable: $BACKUP_SCRIPT"
    log "❌ ERROR: $ERROR_MSG"
    send_email "❌ Backup ERROR: $(hostname)" "$ERROR_MSG"
    exit 1
fi

# Check last backup age BEFORE running new backup
if [[ -f "$LAST_SUCCESS_FILE" ]]; then
    LAST_SUCCESS_DATE=$(cat "$LAST_SUCCESS_FILE" 2>/dev/null || echo "")
    
    if [[ -n "$LAST_SUCCESS_DATE" ]]; then
        LAST_MODIFIED=$(stat -c %Y "$LAST_SUCCESS_FILE" 2>/dev/null || echo 0)
        CURRENT_TIME=$(date +%s)
        AGE_SECONDS=$((CURRENT_TIME - LAST_MODIFIED))
        AGE_HOURS=$((AGE_SECONDS / 3600))
        
        log "Last successful backup: $LAST_SUCCESS_DATE ($AGE_HOURS hours ago)"
        
        if (( AGE_HOURS > MAX_AGE_HOURS )); then
            WARNING_MSG="⚠️ WARNING: Last backup is older than expected

Last successful backup: $LAST_SUCCESS_DATE
Age: $AGE_HOURS hours ago
Maximum allowed: $MAX_AGE_HOURS hours

This suggests previous backup(s) may have failed.
Proceeding with new backup attempt...

Check logs:
- Backup log: ${LOG_FILE//_validation/}
- Validation log: $LOG_FILE"
            
            log "⚠ WARNING: Last backup is $AGE_HOURS hours old (max: $MAX_AGE_HOURS)"
            send_email "⚠️ Backup AGE WARNING: $(hostname)" "$WARNING_MSG"
        fi
    fi
else
    log "WARNING: No previous successful backup found (first run or file missing)"
fi

# ==============================================================================
# EXECUTE BACKUP SCRIPT
# ==============================================================================

log "Executing backup script: $BACKUP_SCRIPT"

# Pass the config file to the backup script
if /bin/bash "$BACKUP_SCRIPT" "$CONFIG_FILE"; then
    BACKUP_EXIT_CODE=0
    log "✓ Backup script completed successfully (exit code: 0)"
else
    BACKUP_EXIT_CODE=$?
    log "❌ Backup script failed (exit code: $BACKUP_EXIT_CODE)"
fi

# ==============================================================================
# VALIDATE BACKUP RESULTS
# ==============================================================================

if [[ $BACKUP_EXIT_CODE -eq 0 ]]; then
    log "Validating backup results..."
    
    VALIDATION_FAILED=false
    VALIDATION_WARNINGS=""
    
    # --- Validation 1: Check if backup directory was created ---
    LATEST_BACKUP=$(find "$BASE_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d \
        -not -name "failed" 2>/dev/null | sort | tail -1)
    
    if [[ -z "$LATEST_BACKUP" ]]; then
        log "❌ Validation 1/5 failed: No backup directory found"
        VALIDATION_FAILED=true
    elif [[ ! -d "$LATEST_BACKUP" ]]; then
        log "❌ Validation 1/5 failed: Latest backup is not a directory"
        VALIDATION_FAILED=true
    else
        BACKUP_NAME=$(basename "$LATEST_BACKUP")
        BACKUP_SIZE=$(du -sh "$LATEST_BACKUP" 2>/dev/null | cut -f1 || echo "unknown")
        FILE_COUNT=$(find "$LATEST_BACKUP" -type f 2>/dev/null | wc -l || echo 0)
        
        log "✓ Validation 1/5: Backup directory exists ($BACKUP_SIZE, $FILE_COUNT files)"
        
        if [[ $FILE_COUNT -eq 0 ]]; then
            log "❌ Validation 1/5 failed: Backup directory is empty"
            VALIDATION_FAILED=true
        fi
        
        # --- Validation 2: Check critical files exist ---
        log "Checking critical files..."
        MISSING_FILES=""
        
        if [[ ! -f "$LATEST_BACKUP/globals/roles.sql" ]]; then
            MISSING_FILES+="- globals/roles.sql\n"
        fi
        
        if [[ ! -d "$LATEST_BACKUP/databases" ]] || \
           [[ -z "$(find "$LATEST_BACKUP/databases" -name "*.dump" 2>/dev/null)" ]]; then
            MISSING_FILES+="- databases/*.dump\n"
        fi
        
        if [[ ! -f "$LATEST_BACKUP/files/www.tar.zst" ]]; then
            MISSING_FILES+="- files/www.tar.zst\n"
        fi
        
        if [[ ! -f "$LATEST_BACKUP/checksums.sha256" ]]; then
            MISSING_FILES+="- checksums.sha256\n"
        fi
        
        if [[ -n "$MISSING_FILES" ]]; then
            log "⚠ WARNING: Missing critical files:"
            echo -e "$MISSING_FILES" | tee -a "$LOG_FILE"
            VALIDATION_WARNINGS+="Missing files:\n$MISSING_FILES"
        else
            log "✓ Validation 2/5: All critical files present"
        fi
        
        # --- Validation 3: Verify last_success file was updated ---
        if [[ -f "$LAST_SUCCESS_FILE" ]]; then
            CURRENT_SUCCESS_DATE=$(cat "$LAST_SUCCESS_FILE" 2>/dev/null || echo "unknown")
            LAST_MODIFIED=$(stat -c %Y "$LAST_SUCCESS_FILE" 2>/dev/null || echo 0)
            CURRENT_TIME=$(date +%s)
            AGE_SECONDS=$((CURRENT_TIME - LAST_MODIFIED))
            AGE_MINUTES=$((AGE_SECONDS / 60))
            
            if (( AGE_MINUTES < 10 )); then
                log "✓ Validation 3/5: last_success file updated recently ($AGE_MINUTES minutes ago)"
                log "  Current success date: $CURRENT_SUCCESS_DATE"
            else
                log "⚠ WARNING: last_success file not recently updated ($AGE_MINUTES minutes old)"
                VALIDATION_WARNINGS+="- last_success file is $AGE_MINUTES minutes old (expected < 10 minutes)\n"
            fi
        else
            log "❌ Validation 3/5 failed: last_success file not found"
            VALIDATION_FAILED=true
        fi
        
        # --- Validation 4: Check backup date matches ---
        if [[ -f "$LAST_SUCCESS_FILE" ]]; then
            NEW_BACKUP_DATE=$(cat "$LAST_SUCCESS_FILE" 2>/dev/null || echo "")
            
            if [[ "$NEW_BACKUP_DATE" == "$BACKUP_NAME" ]] || \
               [[ "$NEW_BACKUP_DATE" =~ $BACKUP_NAME ]]; then
                log "✓ Validation 4/5: last_success file matches current backup"
            else
                log "⚠ WARNING: last_success date doesn't match backup directory"
                log "  last_success: $NEW_BACKUP_DATE"
                log "  backup dir: $BACKUP_NAME"
                VALIDATION_WARNINGS+="- last_success content doesn't match backup directory\n"
            fi
        fi
        
        # --- Validation 5: ROBUST Cloud Upload Check ---
        log "Checking cloud upload (robust verification)..."
        
        if ! command -v rclone &>/dev/null; then
            log "⚠ WARNING: rclone not found, cannot verify cloud upload"
            VALIDATION_WARNINGS+="- Cannot verify cloud upload (rclone not available)\n"
        else
            log "  Verifying files exist on cloud..."
            
            REMOTE_FILES=$(rclone lsf "$RCLONE_REMOTE:$DEST_FOLDER/$BACKUP_NAME" \
                --recursive \
                --files-only 2>/dev/null || echo "")
            
            if [[ -z "$REMOTE_FILES" ]]; then
                log "❌ Validation 5/5 failed: No files found on cloud (directory may be empty or missing)"
                VALIDATION_FAILED=true
            else
                REMOTE_FILE_COUNT=$(echo "$REMOTE_FILES" | wc -l)
                log "  Found $REMOTE_FILE_COUNT files on cloud"
                
                MISSING_REMOTE=""
                
                if ! echo "$REMOTE_FILES" | grep -q "globals/roles.sql"; then
                    MISSING_REMOTE+="- globals/roles.sql\n"
                fi
                
                if ! echo "$REMOTE_FILES" | grep -q "\.dump$"; then
                    MISSING_REMOTE+="- databases/*.dump\n"
                fi
                
                if ! echo "$REMOTE_FILES" | grep -q "files/www.tar.zst"; then
                    MISSING_REMOTE+="- files/www.tar.zst\n"
                fi
                
                if ! echo "$REMOTE_FILES" | grep -q "checksums.sha256"; then
                    MISSING_REMOTE+="- checksums.sha256\n"
                fi
                
                if [[ -n "$MISSING_REMOTE" ]]; then
                    log "❌ Validation 5/5 failed: Critical files missing on cloud:"
                    echo -e "$MISSING_REMOTE" | tee -a "$LOG_FILE"
                    VALIDATION_FAILED=true
                else
                    log "✓ Validation 5/5: All critical files exist on cloud"
                    
                    if [[ $REMOTE_FILE_COUNT -eq $FILE_COUNT ]]; then
                        log "✓ File count matches (Local: $FILE_COUNT, Remote: $REMOTE_FILE_COUNT)"
                    else
                        log "⚠ WARNING: File count mismatch (Local: $FILE_COUNT, Remote: $REMOTE_FILE_COUNT)"
                        VALIDATION_WARNINGS+="- File count mismatch: Local=$FILE_COUNT, Remote=$REMOTE_FILE_COUNT\n"
                    fi
                fi
            fi
        fi
    fi
    
    # --- Final Verdict ---
    if [[ "$VALIDATION_FAILED" == true ]]; then
        ERROR_MSG="Backup validation FAILED

Backup script reported success but critical validation checks failed.

Details:
- Script exit code: 0 (success)
- Validation: FAILED
- Backup directory: ${LATEST_BACKUP:-none}
- Backup size: ${BACKUP_SIZE:-unknown}

Check logs for details:
- Backup log: ${LOG_FILE//_validation/}
- Validation log: $LOG_FILE

Action required: Investigate backup issues immediately."
        
        log "❌ VALIDATION FAILED"
        send_email "❌ Backup VALIDATION FAILED: $(hostname)" "$ERROR_MSG"
        exit 1
        
    elif [[ -n "$VALIDATION_WARNINGS" ]]; then
        WARNING_MSG="Backup completed with WARNINGS

Backup was created successfully but some validation checks raised warnings.

Warnings:
$(echo -e "$VALIDATION_WARNINGS")

Details:
- Backup location: $LATEST_BACKUP
- Backup size: $BACKUP_SIZE
- Local files: $FILE_COUNT
- Remote files: ${REMOTE_FILE_COUNT:-unknown}
- Last success: $(cat "$LAST_SUCCESS_FILE" 2>/dev/null || echo "unknown")

Logs:
- Backup log: ${LOG_FILE//_validation/}
- Validation log: $LOG_FILE

Action recommended: Review warnings and verify backup integrity."
        
        log "⚠ VALIDATION COMPLETED WITH WARNINGS"
        send_email "⚠️ Backup WARNING: $(hostname)" "$WARNING_MSG"
        exit 0
        
    else
        NEW_SUCCESS_DATE=$(cat "$LAST_SUCCESS_FILE" 2>/dev/null || echo "unknown")
        
        SUCCESS_MSG="Backup completed and validated successfully ✓

All validation checks passed.

Details:
- Backup location: $LATEST_BACKUP
- Backup size: $BACKUP_SIZE
- Local files: $FILE_COUNT
- Remote files: $REMOTE_FILE_COUNT
- Cloud location: $RCLONE_REMOTE:$DEST_FOLDER/$BACKUP_NAME
- Backup date: $NEW_SUCCESS_DATE

Logs:
- Backup log: ${LOG_FILE//_validation/}
- Validation log: $LOG_FILE"
        
        log "✓ ALL VALIDATIONS PASSED"
        send_email "✅ Backup SUCCESS: $(hostname)" "$SUCCESS_MSG"
        exit 0
    fi
    
else
    LAST_SUCCESS=$(cat "$LAST_SUCCESS_FILE" 2>/dev/null || echo "Never")
    
    ERROR_MSG="Backup script FAILED

The backup script exited with an error.

Details:
- Exit code: $BACKUP_EXIT_CODE
- Script: $BACKUP_SCRIPT
- Last successful backup: $LAST_SUCCESS

Check logs:
- Backup log: ${LOG_FILE//_validation/}
- Validation log: $LOG_FILE

Action required: Investigate backup failure immediately."
    
    log "❌ BACKUP SCRIPT FAILED"
    send_email "❌ Backup FAILED: $(hostname)" "$ERROR_MSG"
    exit 1
fi
