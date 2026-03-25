#!/bin/bash

# ==============================================================================
# BACKUP SYSTEM INSTALLER
# ==============================================================================

set -e

# Colors
GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m' # No Color

echo -e "${GREEN}Starting Backup System Setup...${NC}"

# Check for root
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}This script must be run as root.${NC}"
   exit 1
fi

# Detect directory of this script
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SYSTEM_ROOT="$SCRIPT_DIR"

# --- 1. INSTALL DEPENDENCIES -------------------------------------------------
echo "Checking dependencies..."
REQUIRED_PACKAGES="jq zstd rclone postgresql-client mailutils"
MISSING_PACKAGES=""

for pkg in $REQUIRED_PACKAGES; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
        MISSING_PACKAGES="$MISSING_PACKAGES $pkg"
    fi
done

if [[ -n "$MISSING_PACKAGES" ]]; then
    echo "Installing missing dependencies: $MISSING_PACKAGES"
    apt-get update
    apt-get install -y $MISSING_PACKAGES
else
    echo -e "${GREEN}✓ All dependencies installed${NC}"
fi

# --- 2. CREATE DIRECTORIES ---------------------------------------------------
echo "Creating system directories..."

CONF_DIR="/etc/backup-system"
LOG_DIR="/var/log"
BACKUP_ROOT_DEFAULT="/var/backups/server_backups"

mkdir -p "$CONF_DIR"
mkdir -p "$BACKUP_ROOT_DEFAULT/failed"
mkdir -p "$BACKUP_ROOT_DEFAULT"

# Secure log file
touch "$LOG_DIR/server_backup.log"
chmod 600 "$LOG_DIR/server_backup.log"

# --- 3. INSTALL SCRIPTS ------------------------------------------------------
echo "Installing scripts to /usr/local/bin..."

cp "$BACKUP_SYSTEM_ROOT/scripts/hybrid_backup.sh" /usr/local/bin/hybrid_backup
cp "$BACKUP_SYSTEM_ROOT/scripts/validation_wrapper.sh" /usr/local/bin/backup_validation
cp "$BACKUP_SYSTEM_ROOT/scripts/age_monitor.sh" /usr/local/bin/backup_monitor

chmod +x /usr/local/bin/hybrid_backup
chmod +x /usr/local/bin/backup_validation
chmod +x /usr/local/bin/backup_monitor

echo -e "${GREEN}✓ Scripts installed${NC}"

# --- 4. CONFIGURE ------------------------------------------------------------
CONFIG_FILE="$CONF_DIR/backup.conf"

if [[ -f "$CONFIG_FILE" ]]; then
    echo "Configuration file already exists at $CONFIG_FILE. Skipping overwrite."
else
    echo "Creating default configuration at $CONFIG_FILE..."
    cp "$BACKUP_SYSTEM_ROOT/config/backup.conf.example" "$CONFIG_FILE"
    echo -e "${GREEN}✓ Configuration created${NC}"
    echo -e "${RED}IMPORTANT: Please edit $CONFIG_FILE with your settings!${NC}"
fi

# --- 5. CRON INSTRUCTIONS ----------------------------------------------------

echo ""
echo -e "${GREEN}====================================================${NC}"
echo -e "${GREEN}SETUP COMPLETE${NC}"
echo -e "${GREEN}====================================================${NC}"
echo ""
echo "Next steps:"
echo "1. Edit the configuration file:"
echo "   nano $CONFIG_FILE"
echo ""
echo "2. Configure rclone remote if not valid:"
echo "   rclone config"
echo ""
echo "3. Add the following to root's crontab (crontab -e):"
echo ""
echo "# Daily Backup at 3:00 AM (runs via validation wrapper)"
echo "0 3 * * * /usr/local/bin/backup_validation >> /var/log/server_backup_cron.log 2>&1"
echo ""
echo "# Backup Monitor (checks every hour)"
echo "0 * * * * /usr/local/bin/backup_monitor >> /var/log/server_backup_monitor.log 2>&1"
echo ""
