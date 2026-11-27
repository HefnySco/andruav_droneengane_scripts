#!/bin/bash
# enable_and_restart_rpi_cam.sh [service]
#
# Enables and starts one of the mutually-exclusive RPI camera modes:
#   de_camera_rpi_cam.service   -> de_capture + de_camera (frame bus, default)
#   de_camera_tracker.service   -> de_capture + de_camera + de_tracker (frame bus)
#   de_camera_imx_ai.service    -> LEGACY: camera_manager_wrapper, rpicam-vid
#                                   IMX500 postprocess has no de_capture path yet
#   de_camera_teststream.service -> LEGACY: camera_manager_wrapper, ffmpeg
#                                   testsrc2 feed into v4l2loopback (debug)
#
# Default path (CA-0060): de_capture.service owns the cameras and serves
# frame-bus rings to the module units; no v4l2loopback, no ffmpeg, no
# rpicam-vid in the default modes. The module configs select the frame bus
# (de_camera camera_list "source":"framebus", de_tracker
# camera.source:"framebus"). Prefix a mode with "legacy:" to force the old
# camera_manager_wrapper unit for debug or fallback.
#
# Only one of these can safely run at a time (they all drive the same
# physical camera), so this script always disables and stops the other
# camera modes - and de_capture itself for a legacy mode - before enabling
# and starting the requested one.

# Color definitions for terminal output
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
NC='\033[0m' # No Color

# Camera mode names accepted on the command line (stable interface - the
# cockpit plugin passes the same names).
ALL_CAM_SERVICES=(de_camera_rpi_cam.service de_camera_imx_ai.service de_camera_tracker.service de_camera_teststream.service)

# Units that belong to the de_capture path.
CAPTURE_UNITS=(de_capture.service de_camera.service de_tracker.service)

# Units that run the legacy camera_manager_wrapper pipeline. They are
# stopped and disabled whenever a mode is selected - a running wrapper
# pipeline and de_capture can never own the same camera.
LEGACY_CAM_SERVICES=(${ALL_CAM_SERVICES[@]} de_camera_perceive.service de_camera_gimbal.service de_camera_golbal_yolo.service de_pysenxor_stream.service)

# Units a mode maps to, space separated, in start order.
mode_units() {
    case "$1" in
        de_camera_rpi_cam.service)      echo "de_capture.service de_camera.service" ;;
        de_camera_tracker.service)      echo "de_capture.service de_camera.service de_tracker.service" ;;
        de_camera_imx_ai.service)       echo "de_camera_imx_ai.service" ;;
        de_camera_teststream.service)   echo "de_camera_teststream.service" ;;
        *)                              echo "" ;;
    esac
}

is_capture_unit() {
    local u
    for u in "${CAPTURE_UNITS[@]}"; do
        [ "$u" = "$1" ] && return 0
    done
    return 1
}

TARGET_SERVICE="${1:-de_camera_rpi_cam.service}"

# "legacy:<mode>" forces the old wrapper unit - debug and fallback only.
FORCE_LEGACY=false
if [ "${TARGET_SERVICE#legacy:}" != "$TARGET_SERVICE" ]; then
    FORCE_LEGACY=true
    TARGET_SERVICE="${TARGET_SERVICE#legacy:}"
fi

UNIT_SET=$(mode_units "$TARGET_SERVICE")
if [ -z "$UNIT_SET" ]; then
    echo -e "${RED}Unknown camera service: ${TARGET_SERVICE}${NC}"
    echo -e "${YELLOW}Usage: $0 [$(IFS='|'; echo "${ALL_CAM_SERVICES[*]}")]${NC}"
    echo -e "${YELLOW}       prefix a mode with 'legacy:' to run the old camera_manager_wrapper path${NC}"
    exit 1
fi
if [ "$FORCE_LEGACY" = true ]; then
    UNIT_SET="$TARGET_SERVICE"
fi

USES_CAPTURE=false
for u in $UNIT_SET; do
    if is_capture_unit "$u"; then USES_CAPTURE=true; fi
done

echo -e "${YELLOW}Enabling and starting RPI Camera mode: ${TARGET_SERVICE}...${NC}"
if [ "$USES_CAPTURE" = true ]; then
    echo -e "${BLUE}de_capture path: de_capture owns the cameras, modules read the frame bus.${NC}"
else
    echo -e "${BLUE}legacy path: camera_manager_wrapper (rpicam-vid | ffmpeg | v4l2loopback).${NC}"
fi

# Disable and stop every conflicting camera unit first.
for s in "${LEGACY_CAM_SERVICES[@]}" "${CAPTURE_UNITS[@]}"; do
    skip=false
    for u in $UNIT_SET; do
        [ "$s" = "$u" ] && skip=true
    done
    if [ "$skip" != true ]; then
        echo -e "${BLUE}Disabling and stopping ${s} (conflicting camera mode)...${NC}"
        sudo systemctl disable "$s" 2>/dev/null
        sudo systemctl stop "$s" 2>/dev/null
    fi
done

# Enable and start the requested unit set, in order (de_capture first so the
# frame-bus sockets are up before the modules connect).
FAILED=false
for u in $UNIT_SET; do
    echo -e "${BLUE}Enabling and starting ${u}...${NC}"
    if sudo systemctl unmask "$u" && sudo systemctl enable "$u" && sudo systemctl start "$u"; then
        echo -e "${GREEN}${u} enabled and started successfully.${NC}"
    else
        echo -e "${RED}Failed to enable and start ${u}.${NC}"
        FAILED=true
    fi
done

if [ "$FAILED" = true ]; then
    exit 1
fi

echo -e "${GREEN}DE RPI Camera mode enabled and started.${NC}"

#User Info
echo -e "${YELLOW}This script enables and starts the following services:${NC}"
for u in $UNIT_SET; do
    echo -e "${BLUE} - ${u}${NC}"
done
echo -e "${YELLOW}These services are related to the Drone Engine system.${NC}"
