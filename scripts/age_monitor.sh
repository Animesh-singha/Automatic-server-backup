#!/bin/bash

# ==============================================================================
# BACKUP AGE MONITOR
# ==============================================================================
# Runs independently to alert if backups are stale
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
# VARIABLES
# =============================================================================

LAST_SUCCESS_FILE="$BASE_BACKUP_DIR/last_success"

# =============================================================================
# MONITORING LOGIC
# =============================================================================

log() {
    echo "[$(date '+%F %T')] $1"
}

# Check if file exists
if [[ ! -f "$LAST_SUCCESS_FILE" ]]; then
    ERROR="No successful backup found! File missing: $LAST_SUCCESS_FILE"
    log "❌ $ERROR"
    
    if [[ -n "$ALERT_EMAIL" ]] && command -v mail &>/dev/null; then
        echo "$ERROR" | mail -s "🚨 BACKUP ALERT: No backups" "$ALERT_EMAIL"
    fi
    exit 1
fi

# Get file age
LAST_MODIFIED=$(stat -c %Y "$LAST_SUCCESS_FILE")
CURRENT_TIME=$(date +%s)
AGE_SECONDS=$((CURRENT_TIME - LAST_MODIFIED))
AGE_HOURS=$((AGE_SECONDS / 3600))
LAST_SUCCESS_DATE=$(cat "$LAST_SUCCESS_FILE")

log "Last backup: $LAST_SUCCESS_DATE ($AGE_HOURS hours ago)"

# Check age
if (( AGE_HOURS > MAX_AGE_HOURS )); then
    ALERT="Last successful backup is TOO OLD

Last backup: $LAST_SUCCESS_DATE
Age: $AGE_HOURS hours ago
Maximum allowed: $MAX_AGE_HOURS hours

Action required:
1. Check backup logs: $LOG_FILE
2. Verify cron is running: sudo crontab -l
3. Test backup manually: sudo $BACKUP_SCRIPT_PATH"

    log "❌ Backup too old!"
    
    if [[ -n "$ALERT_EMAIL" ]] && command -v mail &>/dev/null; then
        echo "$ALERT" | mail -s "🚨 BACKUP ALERT: Backup too old (${AGE_HOURS}h)" "$ALERT_EMAIL"
    fi
    exit 1
else
    log "✓ Backup age OK"
    exit 0
fi
