#!/bin/bash

# sh_camera_list_virtual_videos.sh - lists the v4l2loopback virtual
# cameras. LEGACY PATH (CA-0060): the default de_capture path loads no
# v4l2loopback module; this read-only helper stays for the legacy modes
# and the framebus_to_v4l2 debug bridge.

for syspath in /sys/devices/virtual/video4linux/video*; do
    if [ -d "$syspath" ]; then
        # Get the device node name (e.g., video1)
        dev_node=$(basename "$syspath")
        # Read the label assigned to this virtual device
        label=$(cat "$syspath/name")
        
        printf "/dev/%-8s : %s\n" "$dev_node" "$label"
    fi
done