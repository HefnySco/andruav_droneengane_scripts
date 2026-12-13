#!/bin/bash
# restart_rpi_cam.sh
#
# Restarts the full unit set of the selected RPI camera mode, without
# changing autostart settings. If no mode is selected and no camera unit
# is running, it reports that and exits.
#
# The selected mode is read from the ENABLED units:
# enable_and_restart_rpi_cam.sh enables the whole unit set of a mode, so
# the enabled units name the mode. Every unit of that set is restarted in
# start order - de_capture first, so the frame-bus sockets come up before
# the consumers look for them. A unit stopped by hand is started again,
# e.g. de_camera.service after stop_droneengage_services.sh. When nothing
# is enabled, running units select the mode (manually started setups).
#
# A camera mode is either the de_capture unit set (de_capture.service +
# de_camera.service [+ de_tracker.service] [+ de_perceive.service] - the
# only deployment path) or one of the legacy camera_manager_wrapper units
# a 'legacy:' selection or a manual start can leave enabled:
#   de_camera_rpi_cam.service, de_camera_imx_ai.service,
#   de_camera_tracker.service, de_camera_perceive.service,
#   de_camera_teststream.service.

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

# The wrapper camera mode units - detectable when a 'legacy:' selection
# or a manual enable left one of them enabled (stable interface - the
# same unit names enable_and_restart_rpi_cam.sh accepts).
ALL_CAM_SERVICES=(de_camera_rpi_cam.service de_camera_imx_ai.service de_camera_tracker.service de_camera_perceive.service de_camera_teststream.service)

unit_enabled() {
    sudo systemctl is-enabled --quiet "$1" 2>/dev/null
}

unit_active() {
    sudo systemctl is-active --quiet "$1" 2>/dev/null
}

# Prints the unit set of the selected mode in start order (de_capture
# first), or nothing when no mode is selected and no camera unit runs.
# Enabled units select the mode; running units are the fallback. The unit
# sets mirror the mode map in enable_and_restart_rpi_cam.sh.
selected_unit_set() {
    local s
    if unit_enabled de_perceive.service; then
        echo "de_capture.service de_camera.service de_tracker.service de_perceive.service"
        return 0
    fi
    if unit_enabled de_tracker.service; then
        echo "de_capture.service de_camera.service de_tracker.service"
        return 0
    fi
    if unit_enabled de_capture.service || unit_enabled de_camera.service; then
        echo "de_capture.service de_camera.service"
        return 0
    fi
    for s in "${ALL_CAM_SERVICES[@]}"; do
        if unit_enabled "$s"; then
            echo "$s"
            return 0
        fi
    done
    if unit_active de_perceive.service; then
        echo "de_capture.service de_camera.service de_tracker.service de_perceive.service"
        return 0
    fi
    if unit_active de_tracker.service; then
        echo "de_capture.service de_camera.service de_tracker.service"
        return 0
    fi
    if unit_active de_capture.service || unit_active de_camera.service; then
        echo "de_capture.service de_camera.service"
        return 0
    fi
    for s in "${ALL_CAM_SERVICES[@]}"; do
        if unit_active "$s"; then
            echo "$s"
            return 0
        fi
    done
    return 1
}

UNIT_SET=$(selected_unit_set)

if [ -z "$UNIT_SET" ]; then
    log_warn "No RPI camera mode is selected or running."
    log_warn "Use one of the Enable modes to start a camera mode first."
    exit 0
fi

log_warn "Restarting the selected RPI Camera mode (autostart unchanged)..."

FAILED=false
for s in $UNIT_SET; do
    echo -e "${BLUE}Restarting ${s}...${NC}"
    if sudo systemctl restart "$s"; then
        echo -e "${GREEN}${s} restarted successfully.${NC}"
    else
        # Under a wrapper mode the starting camera_manager_wrapper runs
        # sh_kill_all_camera_apps.sh. Older kill-script revisions could
        # kill the restart client through a broad de_camera match - the
        # systemd job still completes. The kill sweep can also kill the
        # first state probes in a mixed old/new script set, so probe again
        # for up to 20 s before calling it failed.
        PROBED=false
        for i in 1 2 3 4 5 6 7 8 9 10; do
            sleep 2
            if unit_active "$s"; then
                PROBED=true
                break
            fi
        done
        if [ "$PROBED" = true ]; then
            echo -e "${GREEN}${s} restarted successfully.${NC}"
        else
            echo -e "${RED}Failed to restart ${s}.${NC}"
            FAILED=true
        fi
    fi
done

# de_capture must never run without de_camera: if de_camera did not come
# back, de_capture has no consumer for its main stream and is stopped.
if unit_active de_capture.service && ! unit_active de_camera.service; then
    log_warn "de_capture.service is active but de_camera.service is not - stopping de_capture.service."
    sudo systemctl stop de_capture.service
fi

if [ "$FAILED" = true ]; then
    exit 1
fi

#User Info
log_warn "This script restarted the following services (autostart is NOT changed):"
for s in $UNIT_SET; do
    log_info " - ${s}"
done
log_warn "These services are related to the Drone Engine system."
