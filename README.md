# Professional Backup System

A production-grade, hybrid automated backup solution for Linux servers using PostgreSQL and rclone.

## Features

-   **Hybrid Backup**: Backs up PostgreSQL databases (custom format) and web files.
-   **Compression**: Uses `zstd` for fast and efficient compression.
-   **Cloud Storage**: Uploads to any rclone-supported remote (S3, GDrive, OneDrive, etc.).
-   **Atomic Locking**: Prevents concurrent backups using `flock`.
-   **Verification**:
    -   Cheksums (SHA256).
    -   `pg_restore` integrity checks.
    -   Archive integrity checks.
    -   Cloud upload verification (`rclone check`).
-   **Monitoring**:
    -   Independent age monitor script to alert if backups stop running.
    -   Validation wrapper to ensure cron jobs completed successfully.
    -   Email alerts.

## Installation

1.  Clone or download this repository to your server (e.g., `/root/backup-system`).
2.  Run the installer script as root:
    ```bash
    sudo ./setup.sh
    ```
3.  The installer will:
    -   Install dependencies (`jq`, `zstd`, `rclone`, etc.).
    -   Copy scripts to `/usr/local/bin/`.
    -   Create configuration at `/etc/backup-system/backup.conf`.

## Configuration

Edit the configuration file:
```bash
sudo nano /etc/backup-system/backup.conf
```

**Key Settings:**
-   `RCLONE_REMOTE`: Name of your rclone remote.
-   `DEST_FOLDER`: Path on the remote.
-   `ALERT_EMAIL`: Email for notifications.
-   `RETENTION_DAYS`: How long to keep backups.

## Usage

### Manual Run
Run the backup manually to test:
```bash
sudo hybrid_backup
```

### Cron Setup
Add these lines to `crontab -e`:

```cron
# Run backup daily at 3:00 AM
0 3 * * * /usr/local/bin/backup_validation >> /var/log/server_backup_cron.log 2>&1

# Monitor backup freshness every hour
0 * * * * /usr/local/bin/backup_monitor >> /var/log/server_backup_monitor.log 2>&1
```

## Architecture

-   **`hybrid_backup`**: The core logic. Performs the dump, compression, and upload.
-   **`backup_validation`**: Wrapper that runs the core backup and validates the result (checks files, timestamps, and cloud presence). *This is what Cron should call.*
-   **`backup_monitor`**: Independent script that checks the "last success" timestamp. If it's too old (e.g., > 26 hours), it alerts. This catches cases where Cron fails to run entirely.

## Recovery

To restore a database:
1.  Download the backup folder from cloud or use local copy.
2.  Run:
    ```bash
    pg_restore -d [dbname] [dumpfile]
    ```
