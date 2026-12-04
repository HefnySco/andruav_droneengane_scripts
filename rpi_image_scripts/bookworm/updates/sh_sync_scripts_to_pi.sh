#!/bin/bash
# sh_sync_scripts_to_pi.sh — sync the Bookworm script tree to a Pi and rebuild the wrapper there.
# Usage: sh_sync_scripts_to_pi.sh <host> [user] [--delete] [--dry-run]

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

usage() {
    echo "Usage: $0 <host> [user] [--delete] [--dry-run]"
    echo "  --delete   remove files under ~/scripts that are not in the source tree"
    echo "  --dry-run  show the sync and checks without changing the Pi"
    exit 2
}

HOST_NAME="${1:-}"
[ -n "$HOST_NAME" ] || usage
shift || true
REMOTE_USER="pi"
if [ $# -gt 0 ] && [[ "$1" != --* ]]; then REMOTE_USER="$1"; shift; fi
DELETE=0
DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --delete) DELETE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        *) usage ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOKWORM_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PASS="${PI_SSHPASS:-${SSHPASS:-$(cat "$HOME/.config/droneengage/pi_pass" 2>/dev/null || true)}}"
[ -n "$PASS" ] || { log_error "set PI_SSHPASS or create ~/.config/droneengage/pi_pass"; exit 1; }
command -v rsync >/dev/null || { log_error "rsync is required on this machine"; exit 1; }
command -v sshpass >/dev/null || { log_error "sshpass is required on this machine"; exit 1; }

export SSHPASS="$PASS"
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR -o PreferredAuthentications=password -o PubkeyAuthentication=no"
REMOTE="$REMOTE_USER@$HOST_NAME"

run_remote() {
    sshpass -e ssh $SSH_OPTS "$REMOTE" "$1"
}

run_sudo() {
    local cmd
    cmd=$(printf '%q' "$1")
    echo "$PASS" | sshpass -e ssh $SSH_OPTS "$REMOTE" "sudo -S --prompt='' bash -lc $cmd"
}

log_info "checking ssh access to $REMOTE"
run_remote "echo remote-ok; command -v rsync >/dev/null || { echo rsync-missing; exit 1; }"
RSYNC_DELETE=()
[ "$DELETE" = 1 ] && RSYNC_DELETE=(--delete)
RSYNC_DRY=()
[ "$DRY_RUN" = 1 ] && RSYNC_DRY=(--dry-run)

log_info "syncing $BOOKWORM_DIR to $REMOTE:~/scripts"
rsync -az --itemize-changes "${RSYNC_DRY[@]}" "${RSYNC_DELETE[@]}" \
    -e "sshpass -e ssh $SSH_OPTS" \
    --exclude '.git' \
    "$BOOKWORM_DIR/" "$REMOTE:scripts/" | tee /tmp/de_scripts_sync_changes.log

if [ "$DRY_RUN" = 1 ]; then
    log_warn "dry-run only; no remote build, install, or verify"
    exit 0
fi

log_info "building camera_manager_wrapper on the Pi"
run_remote "cd ~/scripts/wrapper && cp -f camera_manager_wrapper camera_manager_wrapper.pre_sync_bak 2>/dev/null || true; g++ camera_manager_wrapper.cpp -o camera_manager_wrapper.new -pthread && mv camera_manager_wrapper.new camera_manager_wrapper && chmod +x camera_manager_wrapper && ./camera_manager_wrapper -v | head -5"

log_info "installing service unit files"
run_sudo "cp /home/$REMOTE_USER/scripts/service/*.service /etc/systemd/system/ && systemctl daemon-reload"

log_info "verifying script hashes"
MANIFEST=$(mktemp)
(
    cd "$BOOKWORM_DIR"
    find . -type f \
        ! -path './wrapper/camera_manager_wrapper' \
        ! -path './wrapper/camera_manager_wrapper.pre_sync_bak' \
        ! -path './.scripts_sync_version' \
        -print0 | sort -z | xargs -0 sha256sum
) > "$MANIFEST"
scp_opts="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o PreferredAuthentications=password -o PubkeyAuthentication=no"
# shellcheck disable=SC2086
sshpass -e scp $scp_opts "$MANIFEST" "$REMOTE:/tmp/de_scripts_manifest.sha256" >/dev/null
run_remote "cd ~/scripts && sha256sum -c /tmp/de_scripts_manifest.sha256 >/tmp/de_scripts_hash_verify.log && echo script-hashes-ok || { cat /tmp/de_scripts_hash_verify.log; exit 1; }"
rm -f "$MANIFEST"

log_info "verifying installed service file hashes"
SERVICE_NAMES=$(cd "$BOOKWORM_DIR" && basename -a service/*.service | tr '\n' ' ')
LOCAL_SERVICE_SUMS=$(cd "$BOOKWORM_DIR/service" && sha256sum $SERVICE_NAMES | grep -E '^[0-9a-f]{64}  ')
REMOTE_SERVICE_SUMS=$(run_sudo "cd /etc/systemd/system && sha256sum $SERVICE_NAMES" | grep -E '^[0-9a-f]{64}  ')
if [ "$LOCAL_SERVICE_SUMS" != "$REMOTE_SERVICE_SUMS" ]; then
    log_error "service file hash mismatch"
    diff <(printf '%s\n' "$LOCAL_SERVICE_SUMS") <(printf '%s\n' "$REMOTE_SERVICE_SUMS") || true
    exit 1
fi
log_info "service hashes ok"

log_info "service states"
run_remote "for s in de_capture de_camera de_tracker de_perceive de_camera_rpi_cam de_camera_imx_ai de_camera_teststream de_camera_tracker de_camera_perceive; do printf '%s active=%s enabled=%s\n' \"\$s\" \"\$(systemctl is-active \"\$s\" 2>/dev/null || true)\" \"\$(systemctl is-enabled \"\$s\" 2>/dev/null || true)\"; done"

log_info "wrapper verification"
run_remote "cd ~/scripts/wrapper && file camera_manager_wrapper && ./camera_manager_wrapper -v | head -5"

log_info "recording the sync version"
SOURCE_COMMIT=$(git -C "$BOOKWORM_DIR" rev-parse --short HEAD 2>/dev/null || echo no-git)
SYNC_STAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
run_remote "mkdir -p ~/drone_engage/.versions; printf '%s\n' '$SOURCE_COMMIT $SYNC_STAMP' > ~/scripts/.scripts_sync_version; printf '%s\n' '$SOURCE_COMMIT' > ~/drone_engage/.versions/scripts.version; cat ~/scripts/.scripts_sync_version"
log_info "sync complete"
