#!/bin/bash
#
# Usage: sh_clean_logs.sh [--dry-run]
#   --dry-run  (or DRY_RUN=1) print every action and change nothing.

DRY_RUN=${DRY_RUN:-0}
[ "$1" = "--dry-run" ] && DRY_RUN=1

# run: execute the command, or only print it in dry-run mode.
run() {
    if [ "$DRY_RUN" = "1" ]; then
        echo "  [dry-run] $*"
    else
        "$@"
    fi
}

# Print the old versioned kernel packages that may be removed.
# Rule: for EACH flavour (rpi-v8, rpi-2712, ...) keep the newest version.
# Never list a meta package (linux-image-rpi-v8, linux-image-rpi-2712).
# Never list the running kernel.
list_old_kernels() {
    local running="linux-image-$(uname -r)"
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'linux-image-*' 2>/dev/null \
        | awk '$1 ~ /^(ii|hi)/ {print $2}' \
        | while read -r pkg; do
            if [[ "$pkg" =~ ^linux-image-([0-9][0-9.]*(\+[a-z0-9]+)?)-(.+)$ ]]; then
                echo "${BASH_REMATCH[3]} ${BASH_REMATCH[1]} $pkg"
            fi
        done \
        | sort -k1,1 -k2,2V \
        | awk '{ flav[NR]=$1; pkg[NR]=$3 }
               END { for (i=1;i<=NR;i++) if (flav[i+1] == flav[i] && i < NR) print pkg[i] }' \
        | grep -vx "$running"
}

echo "--- Starting comprehensive RPi image cleanup ---"
date

# 1. Clear system journal logs
echo "1. Clearing system journal logs (all of them)..."
run sudo journalctl --vacuum-time=0days
run sudo journalctl --rotate # Rotate logs immediately to apply vacuum
echo "System journal logs cleared."

# 2. Clear common application logs (including rotated ones)
echo "2. Clearing all application logs..."

# Truncate active log files to keep the files in place but empty their contents.
echo "  - Truncating active log files..."
run sudo find /var/log -type f -name "*.log" -exec truncate -s 0 {} \;

# Delete all compressed, rotated log files.
echo "  - Deleting rotated and compressed log files..."
run sudo find /var/log/ -type f -name "*.gz" -delete
run sudo find /var/log/ -type f -name "*.bz2" -delete
run sudo find /var/log/ -type f -name "*.xz" -delete
run sudo find /var/log/ -type f -name "*.zip" -delete

# The above commands are enough to get most logs. However, if you want to
# be more aggressive, you can also delete the historical, uncompressed logs.
echo "  - Deleting historical, uncompressed logs (e.g., .log.1, .log.2)..."
run sudo find /var/log/ -type f -regex ".*\.log\.[0-9]+" -delete

echo "All logs cleared."

# 3. Clear command history for all users (if multiple exist)
echo "3. Clearing command history for existing users..."
for user_home in /home/*; do
    if [ -d "$user_home" ]; then # Ensure it's a directory
        username=$(basename "$user_home")
        echo "  - Clearing history for user: $username"
        run sudo rm -f "$user_home/.bash_history" "$user_home/.zsh_history" "$user_home/.fish_history"
        # Prevent future history saving for current shell session (won't persist for next boot)
        if [ "$username" == "$(whoami)" ] && [ "$DRY_RUN" != "1" ]; then
            history -c
            history -w
        fi
    fi
done
# Also clear root's history
echo "  - Clearing history for root..."
run sudo rm -f /root/.bash_history /root/.zsh_history /root/.fish_history
echo "Command history cleared."

# 4. Remove temporary files
echo "4. Removing temporary files..."
run sudo rm -rf /tmp/*
run sudo rm -rf /var/tmp/*
echo "Temporary files removed."

# 5. Clear APT package cache and remove orphaned packages
echo "5. Clearing APT package cache and removing orphaned packages..."
run sudo apt clean
run sudo apt autoremove -y
echo "APT package cache and orphaned packages cleared."

# 6. Remove old kernels (versioned packages only)
echo "6. Removing old kernels (keep the newest of each flavour and the running one)..."
echo "  - Running kernel: $(uname -r)"
KERNELS_TO_REMOVE=$(list_old_kernels | tr '\n' ' ')
if [ -n "${KERNELS_TO_REMOVE// /}" ]; then
    echo "  - Old kernel(s) to remove: $KERNELS_TO_REMOVE"
    # shellcheck disable=SC2086
    run sudo apt remove --purge -y $KERNELS_TO_REMOVE
    run sudo apt autoremove -y
else
    echo "  - No old kernels to remove."
fi
echo "Old kernels handled."

# 7. Clean user cache and configuration files (especially for 'pi' user)
echo "7. Cleaning user cache and configuration files..."
for user_home in /home/*; do
    if [ -d "$user_home" ]; then
        username=$(basename "$user_home")
        echo "  - Cleaning cache for user: $username"
        # Delete cache
        run rm -rf "$user_home/.cache/"*
        # Delete browser caches/profiles (common paths, customize if needed)
        run rm -rf "$user_home/.config/chromium/"*
        run rm -rf "$user_home/.mozilla/firefox/"*
        # Delete common config files that might contain personal info
        echo "  - Deleting sensitive config files for user: $username"
        run sudo rm -rf "$user_home/.ssh/"* # SSH keys and known_hosts - CRITICAL
        run sudo rm -f "$user_home/.gitconfig"      # Git configuration
        run sudo rm -f "$user_home/.netrc"          # Network credentials
        run sudo rm -f "$user_home/.gnupg/"* # GPG keys
        run sudo rm -f "$user_home/.aws/"* # AWS credentials
        run sudo rm -f "$user_home/.kube/"* # Kubernetes credentials
        # Consider specific app configs if you have them, e.g., for databases, web servers, etc.
    fi
done
echo "User cache and configuration files cleaned."

# 8. Check and clean /var/lib (for databases, web servers, etc.)
echo "8. Checking and cleaning /var/lib for database/web server data..."
# This is highly dependent on what you have installed. Examples:
# For MySQL:
# sudo rm -rf /var/lib/mysql/*
# For PostgreSQL:
# sudo rm -rf /var/lib/postgresql/*
# For Redis:
# sudo rm -rf /var/lib/redis/*
# For Apache/Nginx (web server logs/data - if not in /var/log/):
# sudo rm -rf /var/www/html/* # ONLY if you want to clear your web content!
echo "Review /var/lib and related service data manually if necessary!"
echo "Database and web server data (if any) should be reviewed separately."

# 9. SSH host keys and machine-id (made again on the first boot of each copy)
echo "9. Removing SSH host keys and resetting machine-id..."
run sudo rm -f /etc/ssh/ssh_host_*
# Raspberry Pi OS unit: makes new host keys on first boot, then disables itself.
run sudo systemctl enable regenerate_ssh_host_keys.service
run sudo truncate -s 0 /etc/machine-id
run sudo mkdir -p /var/lib/dbus
run sudo ln -sf /etc/machine-id /var/lib/dbus/machine-id
echo "SSH host keys and machine-id will be created on the first boot of each copy."

# 10. Clear Crontabs
echo "10. Clearing user and root crontabs..."
# Clear current user's crontab
run crontab -r >/dev/null 2>&1 || echo "No user crontab found for $(whoami)."
# Clear root's crontab
run sudo crontab -r >/dev/null 2>&1 || echo "No root crontab found."
# Remove any system-wide cron.d jobs added manually (be careful!)
# sudo rm -f /etc/cron.d/your_custom_cron_job
echo "Crontabs cleared. Review /etc/cron.* for persistent system cron jobs."

# 11. Remove specific application installations or configuration files
# This section is highly dependent on your specific setup.
# Example: If you installed custom applications outside of APT
# echo "Removing specific application traces..."
# sudo rm -rf /opt/your_custom_app
# sudo rm -f /etc/your_custom_app.conf
# 11.a delete bak files of config.
run sudo find /home/pi -type f -name "*.bak.*" -delete
run sudo find /home/pi -type d -name "terrain" -exec rm -rf {} +
run sudo find /home/pi -type d -name "logs" -exec rm -rf {} +
run sudo find /home/pi -type f -name "eeprom.bin" -delete
# Do NOT delete *.local / *.config.local files: they are the module override configs.

if [ -d /home/pi/drone_engage_backups ]; then
    run sudo rm -rf /home/pi/drone_engage_backups/
fi

if [ -d /home/pi/drone_engage_config_backups ]; then
    run sudo rm -rf /home/pi/drone_engage_config_backups/
fi

# 12. Final check of disk space
echo "--- Disk space after cleanup ---"
df -h

echo "--- Comprehensive Cleanup finished ---"
date


