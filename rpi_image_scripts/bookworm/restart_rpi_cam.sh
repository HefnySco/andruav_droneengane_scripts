#!/bin/bash
# restart_rpi_cam.sh
#
# Restarts the currently active RPI camera mode, without changing autostart
# settings. If none is active, it reports that and exits.
#
# A camera mode is either the de_capture unit set (de_capture.service +
# de_camera.service + de_tracker.service - the default frame-bus path) or
# one of the legacy camera_manager_wrapper units:
#   de_camera_rpi_cam.service, de_camera_imx_ai.service, de_camera_tracker.service,
#   de_camera_teststream.service (and the other wrapper camera units).

# Color definitions for terminal output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Every unit a camera mode can consist of; de_capture first so the
# frame-bus sockets come back before the consumers look for them.
MANAGED_UNITS=(de_capture.service de_camera.service de_tracker.service de_camera_rpi_cam.service de_camera_imx_ai.service de_camera_tracker.service de_camera_teststream.service de_camera_perceive.service de_camera_gimbal.service de_camera_golbal_yolo.service de_pysenxor_stream.service)

ACTIVE_UNITS=()
for s in "${MANAGED_UNITS[@]}"; do
  if sudo systemctl is-active --quiet "$s" 2>/dev/null; then
    ACTIVE_UNITS+=("$s")
  fi
done

if [ ${#ACTIVE_UNITS[@]} -eq 0 ]; then
  log_warn "No RPI camera mode service is currently running."
  log_warn "Use one of the Enable modes to start a camera mode first."
  exit 0
fi

log_warn "Restarting active RPI Camera units (autostart unchanged)..."

FAILED=false
for s in "${ACTIVE_UNITS[@]}"; do
  echo -e "${BLUE}Restarting ${s}...${NC}"
  if sudo systemctl restart "$s"; then
    echo -e "${GREEN}${s} restarted successfully.${NC}"
  else
    echo -e "${RED}Failed to restart ${s}.${NC}"
    FAILED=true
  fi
done

if [ "$FAILED" = true ]; then
  exit 1
fi

#User Info
log_warn "This script restarted the following services (autostart is NOT changed):"
for s in "${ACTIVE_UNITS[@]}"; do
  log_info " - ${s}"
done
log_warn "These services are related to the Drone Engine system."
