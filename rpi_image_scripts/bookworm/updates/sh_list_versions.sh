#!/bin/bash

# List the versions of the DEPLOYED DroneEngage modules under ~/drone_engage.
# These are the binaries the services run, not the build staging dir.

DRONE_ENGAGE_DIR="/home/pi/drone_engage"

# dir:binary pairs of every release module
MODULES="
de_comm:de_comm
de_mavlink:de_ardupilot
de_camera:de_camera
de_capture:de_capture
de_perceive:de_perceive
de_sdr:de_sdr
de_tracking:de_tracker
de_telnet:de_telnet
de_gpio:de_rpi_gpio
"

for entry in $MODULES; do
    dir="${entry%%:*}"
    binary="${entry#*:}"
    path="$DRONE_ENGAGE_DIR/$dir/$binary"
    echo "✅ $binary Version:"
    echo "-------------------"
    if [ -x "$path" ]; then
        "$path" -v
    else
        echo "MISSING: $path"
    fi
    echo ""
done

echo "Done checking versions."
