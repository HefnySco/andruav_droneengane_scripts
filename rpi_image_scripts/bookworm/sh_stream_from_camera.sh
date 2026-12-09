#!/bin/bash

# sh_stream_from_camera.sh - gstreamer libcamerasrc -> v4l2loopback feed.
#
# LEGACY PATH (CA-0060): the default camera path is de_capture + the frame
# bus. This debug script opens the physical camera through libcamera, so it
# refuses to run while de_capture is active - it can never grab a camera
# that de_capture holds.

RED='\033[1;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

if systemctl is-active --quiet de_capture.service 2>/dev/null || pgrep -x de_capture >/dev/null 2>&1; then
    echo -e "${RED}de_capture owns the Raspberry Pi cameras - this legacy script must not open them.${NC}"
    echo -e "${YELLOW}Stop de_capture (stop_rpi_cam.sh) first, or read the frames through the frame bus.${NC}"
    exit 1
fi

gst-launch-1.0 -v libcamerasrc ! "video/x-raw,width=1280,height=720,framerate=30/1,format=YUY2" ! videoconvert ! v4l2sink device=/dev/video3
