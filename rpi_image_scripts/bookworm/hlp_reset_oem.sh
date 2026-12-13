#!/bin/bash
#
# Reset a DroneEngage unit to the OEM state before you copy its SD card.
#
# Usage: hlp_reset_oem.sh [--dry-run] [--force]
#   --dry-run  (or DRY_RUN=1) print every action and change nothing.
#   --force    run on a host that looks like a build host (~/building_code).
#
# What it resets in ~/drone_engage:
#   - de_comm login placeholders (updateConfig: userName, accessCode, auth_ip).
#     unitID and unitDescription stay as they are.
#   - per-copy identity in every *.local file (also in the simulator
#     instances folder): module_key and party_id are
#     removed, all other keys stay. Each module makes a new module_key, and
#     de_comm a new party_id, on the first boot of each copy.
#   - the tool-written camera files de_capture.config.cameras.json and
#     de_camera.config.cameras.json: a new unit starts from the camera setup
#     in the *.config.module.json files.
#   - logs and backup copies (see below).
# Then it resets wifi to the DE_ADMIN access point and runs sh_clean_logs.sh.

DRY_RUN=${DRY_RUN:-0}
FORCE=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --force)   FORCE=1 ;;
        *) echo "unknown option: $arg"; exit 1 ;;
    esac
done

DE_DIR=${DE_DIR:-/home/pi/drone_engage}
SCRIPTS_DIR=${SCRIPTS_DIR:-/home/pi/scripts}
SIM_INST_DIR=${SIM_INST_DIR:-/home/pi/simulator/sim_de_mavlink_instances}

# run: execute the command, or only print it in dry-run mode.
run() {
    if [ "$DRY_RUN" = "1" ]; then
        echo "  [dry-run] $*"
    else
        "$@"
    fi
}

# delete_found: print and delete each path that find gives (files or dirs).
delete_found() {
    while IFS= read -r -d '' path; do
        echo "  delete $path"
        run sudo rm -rf -- "$path"
    done
}

# A build host has source trees, reflogs and keys that the cleanup deletes.
if [ -d /home/pi/building_code ] && [ "$FORCE" != "1" ]; then
    echo "ERROR: /home/pi/building_code exists - this looks like a build host, not an image host."
    echo "       Nothing changed. Use --force only if you really want to reset this host."
    exit 1
fi

echo "--- OEM reset (dry-run=$DRY_RUN) ---"

# 1. de_comm login placeholders. Only the configs that exist; the simulator
#    files are absent on a board without the simulator.
echo "1. de_comm login placeholders..."
CONFIG_TARGETS=()
for cfg in \
    "$DE_DIR/de_comm/de_comm.config.module.json" \
    /home/pi/simulator/sim_de_mavlink_instances/de_comm.1.config.module.json \
    /home/pi/simulator/sim_de_mavlink_instances/de_comm.2.config.module.json; do
    if [ -f "$cfg" ]; then
        CONFIG_TARGETS+=("$cfg")
    else
        echo "  updateConfig: skip missing target $cfg"
    fi
done
if [ "${#CONFIG_TARGETS[@]}" -gt 0 ]; then
    run "$SCRIPTS_DIR/c_helpers/updateConfig" ENTER_USERNAME ENTER_ACCESSCODE cloud.ardupilot.org "${CONFIG_TARGETS[@]}"
else
    echo "  updateConfig: no target found, nothing to update"
fi

# 2. Per-copy identity in *.local: remove module_key and party_id, keep the
#    rest (unitID, unitDescription and real overrides).
#    The simulator instances (droneA, droneB) have their own *.local files.
echo "2. Removing module_key and party_id from *.local files..."
LOCAL_DIRS=("$DE_DIR")
[ -d "$SIM_INST_DIR" ] && LOCAL_DIRS+=("$SIM_INST_DIR")
find "${LOCAL_DIRS[@]}" -type f -name "*.local" -print0 | while IFS= read -r -d '' f; do
    sudo python3 - "$f" "$DRY_RUN" <<'PY'
import json, os, sys
path, dry = sys.argv[1], sys.argv[2] == "1"
try:
    with open(path) as fh:
        data = json.load(fh)
except (OSError, ValueError) as e:
    print(f"  skip {path}: not JSON ({e})")
    sys.exit(0)
if not isinstance(data, dict):
    print(f"  skip {path}: not a JSON object")
    sys.exit(0)
removed = [k for k in ("module_key", "party_id") if k in data]
if not removed:
    print(f"  keep {path}: no identity keys")
    sys.exit(0)
for k in removed:
    del data[k]
print(f"  {path}: remove {', '.join(removed)}; keep {', '.join(data) or 'nothing'}")
if not dry:
    st = os.stat(path)
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(data, fh)
    os.chown(tmp, st.st_uid, st.st_gid)
    os.chmod(tmp, st.st_mode)
    os.replace(tmp, path)
PY
done

# 3. Tool-written camera files (Cockpit Cameras page) and their backups.
#    Without them the modules use the camera setup in *.config.module.json.
echo "3. Removing the camera files written by the Cameras page..."
find "$DE_DIR/de_capture" "$DE_DIR/de_camera" -maxdepth 1 -type f \
    \( -name "de_capture.config.cameras.json*" -o -name "de_camera.config.cameras.json*" \) \
    -print0 2>/dev/null | delete_found

# 4. Logs and run output that sit outside a logs folder.
echo "4. Removing module logs..."
find "$DE_DIR" \( -path "*/de_comm/journal/*" -type f -o -name "hailort.log" -type f \
    -o -name "gstshark_*" -type d -prune \) -print0 2>/dev/null | delete_found

# 5. Backup copies: *.bak, *.bak-*, *.bak_*, *.pre_* in ~/drone_engage and
#    *.bak* in ~/scripts. (sh_clean_logs.sh also removes *.bak.* in /home/pi,
#    which includes the copies updateConfig makes in step 1.)
echo "5. Removing backup copies..."
find "$DE_DIR" -type f \( -name "*.bak" -o -name "*.bak-*" -o -name "*.bak_*" -o -name "*.pre_*" \) \
    -print0 2>/dev/null | delete_found
find "$SCRIPTS_DIR" -maxdepth 1 -type f -name "*.bak*" -print0 2>/dev/null | delete_found

# 6. Image files in the de_camera folder.
echo "6. Removing images from de_camera..."
find "$DE_DIR/de_camera" -type f \( -iname "*.png" -o -iname "*.bmp" -o -iname "*.jpg" -o -iname "*.jpeg" \) \
    -print0 2>/dev/null | delete_found

# 7. Wifi back to the DE_ADMIN access point only.
echo "7. Wifi: DE_ADMIN access point only..."
run "$SCRIPTS_DIR/wifi_start_ap.sh"
run sudo "$SCRIPTS_DIR/wifi_clean_all_non_ap.sh"

# 8. System logs, history, caches, ssh keys, machine-id (see that script).
echo "8. System cleanup..."
if [ "$DRY_RUN" = "1" ]; then
    "$SCRIPTS_DIR/sh_clean_logs.sh" --dry-run
else
    "$SCRIPTS_DIR/sh_clean_logs.sh"
fi

echo "--- OEM reset finished ---"
