#!/bin/bash
# enable_and_restart_rpi_cam.sh [service]
#
# Enables and starts one of the mutually-exclusive RPI camera modes.
# de_capture is the only deployment path (CA-0060, CA-0084): every mode
# maps to de_capture units; no release mode starts camera_manager_wrapper,
# v4l2loopback or ffmpeg.
#   de_camera_rpi_cam.service   -> de_capture + de_camera (frame bus, default)
#   de_camera_tracker.service   -> de_capture + de_camera + de_tracker
#   de_camera_perceive.service  -> de_capture + de_camera + de_tracker
#                                   + de_perceive (framebus/onnx)
#   de_camera_imx_ai.service    -> de_capture + de_camera + de_tracker
#                                   + de_perceive (imx500_udp; needs the
#                                   rpicam_vid backend override for the
#                                   IMX500 in de_capture.config.local and
#                                   "backend":"imx500_udp" in
#                                   de_perceive.config.local)
#
# Prefix a mode name or any other wrapper camera unit with "legacy:" to
# force the old camera_manager_wrapper unit - development and fallback
# only (rpicam-vid | ffmpeg | v4l2loopback). The ffmpeg test stream is
# reachable only that way: legacy:de_camera_teststream.service.
#
# The module configs select the frame bus (de_camera camera_list
# "source":"framebus", de_tracker camera.source:"framebus", de_perceive
# "source":"framebus" channel trk).
#
# Only one of these can safely run at a time (they all drive the same
# physical camera), so this script always disables and stops the
# conflicting camera units before enabling and starting the requested
# one. The de_capture units are always stopped - a running de_capture
# holds the physical camera. For the wrapper camera units the stop list
# depends on the path: a legacy: mode stops only the wrapper units that
# carry a full pipeline (LEGACY_MODE_UNITS), as the old script did, so
# gimbal, yolo and senxor units keep running (the legacy path loads
# v4l2loopback for them). A release mode also stops those units, because
# de_capture loads no v4l2loopback and they cannot run without it. A
# release mode then removes a leftover v4l2loopback module when nothing
# holds its /dev/video nodes (CA-0110) - the removal failure message and
# the holding processes are logged when it cannot go.
#
# Note: when a wrapper unit starts or stops, camera_manager_wrapper runs
# sh_kill_all_camera_apps.sh. Older kill-script revisions used a broad
# de_camera match that could kill this script's systemctl clients. The
# current narrow match excludes the mode unit names, but this script still
# re-execs itself with a clean argv and passes the mode name in an env var,
# so a mixed old/new script set cannot kill it through that old match.

if [ -z "$DE_CAM_CLEAN_ARGV" ]; then
    DE_CAM_CLEAN_ARGV=1 DE_CAM_MODE_ARG="${1:-}" exec bash "$0"
fi

# Color definitions for terminal output
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
NC='\033[0m' # No Color

# Camera mode names accepted on the command line (stable interface - the
# cockpit plugin passes the same names). Every release mode maps to
# de_capture units; none of them starts v4l2loopback or ffmpeg.
ALL_CAM_SERVICES=(de_camera_rpi_cam.service de_camera_imx_ai.service de_camera_tracker.service de_camera_perceive.service)

# Units that belong to the de_capture path.
CAPTURE_UNITS=(de_capture.service de_camera.service de_tracker.service de_perceive.service)

# Wrapper camera units that carry a full camera pipeline on the physical
# sensor (or feed the ffmpeg test stream). A 'legacy:' selection stops
# this list - the same units the old ALL_CAM_SERVICES list covered.
LEGACY_MODE_UNITS=(${ALL_CAM_SERVICES[@]} de_camera_teststream.service)

# Units that run the legacy camera_manager_wrapper pipeline. They are
# stopped and disabled whenever a release mode is selected - a running
# wrapper pipeline and de_capture can never own the same camera. The
# extra units (gimbal RTSP, yolo, senxor thermal) only feed or read
# v4l2loopback devices, so a 'legacy:' selection lets them keep running.
LEGACY_CAM_SERVICES=(${LEGACY_MODE_UNITS[@]} de_camera_gimbal.service de_camera_golbal_yolo.service de_pysenxor_stream.service)

# Units a mode maps to, space separated, in start order.
mode_units() {
    case "$1" in
        de_camera_rpi_cam.service)      echo "de_capture.service de_camera.service" ;;
        de_camera_tracker.service)      echo "de_capture.service de_camera.service de_tracker.service" ;;
        de_camera_perceive.service)     echo "de_capture.service de_camera.service de_tracker.service de_perceive.service" ;;
        de_camera_imx_ai.service)       echo "de_capture.service de_camera.service de_tracker.service de_perceive.service" ;;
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

TARGET_SERVICE="${DE_CAM_MODE_ARG:-de_camera_rpi_cam.service}"

# "legacy:<mode>" forces the old wrapper unit - debug and fallback only.
FORCE_LEGACY=false
if [ "${TARGET_SERVICE#legacy:}" != "$TARGET_SERVICE" ]; then
    FORCE_LEGACY=true
    TARGET_SERVICE="${TARGET_SERVICE#legacy:}"
fi

UNIT_SET=$(mode_units "$TARGET_SERVICE")
if [ "$FORCE_LEGACY" = true ]; then
    # A 'legacy:' mode runs the named wrapper unit itself. Any known
    # legacy camera unit is accepted - the old pipeline is a development
    # and fallback path, so the ffmpeg test stream and the gimbal/yolo/
    # senxor units are valid here too.
    UNIT_SET=""
    for s in "${LEGACY_CAM_SERVICES[@]}"; do
        if [ "$s" = "$TARGET_SERVICE" ]; then
            UNIT_SET="$TARGET_SERVICE"
        fi
    done
fi
if [ -z "$UNIT_SET" ]; then
    echo -e "${RED}Unknown camera service: ${TARGET_SERVICE}${NC}"
    echo -e "${YELLOW}Usage: $0 [$(IFS='|'; echo "${ALL_CAM_SERVICES[*]}")]${NC}"
    echo -e "${YELLOW}       prefix a mode or wrapper unit with 'legacy:' to run the old camera_manager_wrapper path${NC}"
    exit 1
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

# Disable and stop every conflicting camera unit first. A legacy: mode
# stops only the wrapper pipeline units (LEGACY_MODE_UNITS) plus the
# de_capture units; a release mode stops the wider LEGACY_CAM_SERVICES
# list plus the de_capture units (see the header comment for why).
if [ "$FORCE_LEGACY" = true ]; then
    STOP_LIST=("${LEGACY_MODE_UNITS[@]}" "${CAPTURE_UNITS[@]}")
else
    STOP_LIST=("${LEGACY_CAM_SERVICES[@]}" "${CAPTURE_UNITS[@]}")
fi
STOPPED_UNITS=()
for s in "${STOP_LIST[@]}"; do
    skip=false
    for u in $UNIT_SET; do
        [ "$s" = "$u" ] && skip=true
    done
    if [ "$skip" != true ]; then
        echo -e "${BLUE}Disabling and stopping ${s} (conflicting camera mode)...${NC}"
        sudo systemctl disable "$s" 2>/dev/null
        sudo systemctl stop "$s" 2>/dev/null
        STOPPED_UNITS+=("$s")
    fi
done

# Wait until the stopped units are really down before the new set opens
# the camera. When a wrapper unit stops, the kill sweep can kill the
# stop client; the systemd stop still completes, so give it a moment.
for i in 1 2 3 4 5 6 7 8 9 10; do
    STILL_UP=false
    for s in "${STOPPED_UNITS[@]}"; do
        if sudo systemctl is-active --quiet "$s" 2>/dev/null; then
            STILL_UP=true
        fi
    done
    [ "$STILL_UP" = false ] && break
    sleep 2
done

# CA-0110: a release mode needs no v4l2loopback - a legacy mode may have
# left the module loaded. Remove it now that the legacy units are down;
# when removal fails, log exactly why and which processes hold the nodes.
if [ "$USES_CAPTURE" = true ] && lsmod | grep -q "^v4l2loopback"; then
    echo -e "${BLUE}Removing v4l2loopback left over by the legacy path...${NC}"
    RMMOD_OUT=$(sudo modprobe -r v4l2loopback 2>&1)
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}v4l2loopback removed.${NC}"
    else
        echo -e "${YELLOW}v4l2loopback stays loaded: ${RMMOD_OUT}${NC}"
        if command -v fuser >/dev/null 2>&1; then
            sudo fuser -v /dev/video* 2>&1 | sed 's/^/    /'
        fi
    fi
fi

# Enable and start the requested unit set, in order (de_capture first so the
# frame-bus sockets are up before the modules connect).
FAILED=false
for u in $UNIT_SET; do
    echo -e "${BLUE}Enabling and starting ${u}...${NC}"
    if sudo systemctl unmask "$u" && sudo systemctl enable "$u" && sudo systemctl start "$u"; then
        echo -e "${GREEN}${u} enabled and started successfully.${NC}"
    else
        # The start client can be killed by camera_manager_wrapper's kill
        # sweep while the unit still comes up - probe the real state for
        # up to 20 s before calling it failed.
        PROBED=false
        for i in 1 2 3 4 5 6 7 8 9 10; do
            sleep 2
            if sudo systemctl is-active --quiet "$u" 2>/dev/null; then
                PROBED=true
                break
            fi
        done
        if [ "$PROBED" = true ]; then
            echo -e "${GREEN}${u} enabled and started successfully.${NC}"
        else
            echo -e "${RED}Failed to enable and start ${u}.${NC}"
            FAILED=true
        fi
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
