#!/bin/bash
# sh_deploy_modules.sh — Deploy release tarballs to ~/drone_engage preserving configs.
# Release deploy scope: de_telnet is a deployed release module.
# This script installs files only; it does not enable or start services.
# Usage: bash sh_deploy_modules.sh <version> [module|all]
# Example: bash sh_deploy_modules.sh 20260823
#          bash sh_deploy_modules.sh 20260823 de_mavlink

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

VERSION="${1:-}"
TARGET="${2:-all}"
REL_DIR="$HOME/releases/$VERSION"
BASE="$HOME/drone_engage"
VERSION_DIR="$BASE/.versions"

if [[ -z "$VERSION" ]]; then
  echo "Usage: $0 <version> [module|all]"
  exit 1
fi

[[ -d "$REL_DIR" ]] || { echo -e "${RED}Release dir not found: $REL_DIR${NC}"; exit 1; }

# module -> deployed dir name (handles de_rpi_gpio -> de_gpio mapping)
declare -A DEPLOY_DIR=(
  [de_comm]="de_comm"
  [de_mavlink]="de_mavlink"
  [de_rpi_gpio]="de_gpio"
  [de_sdr]="de_sdr"
  [de_tracking]="de_tracking"
  [de_camera]="de_camera"
  [de_capture]="de_capture"
  [de_perceive]="de_perceive"
  [de_telnet]="de_telnet"
  [de_ir_camera]="de_ir_camera"
)

# Keep this set in step with the arm-release-build module=all set.
ALL_MODULES=(de_comm de_mavlink de_rpi_gpio de_sdr de_tracking de_camera de_capture de_perceive de_telnet)

if [[ "$TARGET" == "all" ]]; then
  MODULES="${ALL_MODULES[*]}"
else
  MODULES="$TARGET"
fi

echo -e "${BLUE}${BOLD}=== DEPLOY $VERSION → $BASE ===${NC}"
echo -e "Modules: $MODULES"
echo

failed=()
deployed=()

# Remove old release files from $1. Keeps logs/ dirs, *.log files and
# __pycache__ dirs. Returns non-zero if any other file cannot be removed.
clean_deploy_dir() {
  local dir="$1"
  [[ -d "$dir" ]] || return 0
  find "$dir" \( -name logs -o -name __pycache__ \) -prune -o \
       \( -type f -o -type l \) ! -name '*.log' -print0 | xargs -0 -r rm -f || return 1
  # drop directories left empty; directories that still hold kept files stay
  find "$dir" -mindepth 1 -depth -type d -empty -delete || return 1
  # nothing but kept runtime files may remain
  local left
  left=$(find "$dir" \( -name logs -o -name __pycache__ \) -prune -o \
         \( -type f -o -type l \) ! -name '*.log' -print | head -n 1)
  [[ -z "$left" ]] || return 1
  return 0
}

# Put saved config files back into $2. Never silent: each failed copy prints
# a warning that names the file. Tries all files, returns 1 if any failed.
restore_configs() {
  local from="$1" to="$2" quiet="${3:-}" cf rc=0
  if ! mkdir -p "$to"; then
    echo -e "${RED}RESTORE FAIL: cannot create $to - saved configs NOT restored${NC}"
    return 1
  fi
  for cf in "$from"/*; do
    [[ -f "$cf" ]] || continue
    if ! cp "$cf" "$to/"; then
      echo -e "${RED}RESTORE FAIL: cannot restore $(basename "$cf") to $to - the module may have no config${NC}"
      rc=1
      continue
    fi
    [[ -n "$quiet" ]] || echo -e "${YELLOW}Restored: $(basename "$cf")${NC}"
  done
  return $rc
}

migrate_de_perceive_config() {
  local saved_config="$1"
  local packaged_config="$2"
  local target_dir="$3"
  local migrated_config="$saved_config.migrated"

  [[ -f "$saved_config" ]] || return 0
  if [[ ! -f "$packaged_config" ]]; then
    echo -e "${YELLOW}No packaged de_perceive config found; legacy config migration skipped${NC}"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo -e "${YELLOW}python3 not found; legacy de_perceive config migration skipped${NC}"
    return 0
  fi

  rm -f "$migrated_config"
  python3 - "$saved_config" "$packaged_config" <<'PY'
import json
import re
import sys

legacy_path = sys.argv[1]
packaged_path = sys.argv[2]
out_path = legacy_path + ".migrated"


def strip_line_comments(text):
    out = []
    in_string = False
    escaped = False
    i = 0
    while i < len(text):
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "/":
            i += 2
            while i < len(text) and text[i] not in "\r\n":
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def load_config(path):
    with open(path, encoding="utf-8") as config_file:
        text = config_file.read()
    return text, json.loads(strip_line_comments(text))


def text_value(value, fallback):
    if isinstance(value, str) and value:
        return value
    return fallback


try:
    legacy_text, legacy = load_config(legacy_path)
    _, packaged = load_config(packaged_path)
except (OSError, json.JSONDecodeError) as exc:
    print(f"de_perceive config migration skipped: {exc}", file=sys.stderr)
    sys.exit(3)

if legacy.get("backend") == "imx500_udp":
    sys.exit(0)

source = legacy.get("source")
has_socket = text_value(legacy.get("frame_bus_socket"), "") != ""
has_channel = text_value(legacy.get("frame_bus_channel"), "") != ""
needs_migration = source != "framebus" or not (has_socket or has_channel)
if not needs_migration:
    sys.exit(0)

channel = text_value(
    legacy.get("frame_bus_channel"),
    text_value(packaged.get("frame_bus_channel"), "trk"),
)
socket_dir = text_value(
    legacy.get("frame_bus_socket_dir"),
    text_value(packaged.get("frame_bus_socket_dir"), "/tmp/de_capture"),
)
cam_id = text_value(
    legacy.get("cam_id"),
    text_value(packaged.get("cam_id"), "cam0"),
)

insertions = []
if not isinstance(source, str):
    insertions.append(("source", "framebus"))
if not has_socket:
    if not has_channel:
        insertions.append(("frame_bus_channel", channel))
    if not text_value(legacy.get("frame_bus_socket_dir"), ""):
        insertions.append(("frame_bus_socket_dir", socket_dir))
if not text_value(legacy.get("cam_id"), ""):
    insertions.append(("cam_id", cam_id))

lines = legacy_text.splitlines(keepends=True)

if isinstance(source, str) and source != "framebus":
    source_re = re.compile(
        r'^(?P<indent>[ \t]*)"source"\s*:\s*"(?:\\.|[^"\\])*"'
        r'(?P<comma>\s*,)?(?P<tail>[^\r\n]*)(?P<eol>\r?\n)?$'
    )
    replaced = False
    for index, line in enumerate(lines):
        if line.lstrip().startswith("//"):
            continue
        match = source_re.match(line)
        if match:
            comma = "," if match.group("comma") else ""
            lines[index] = (
                f'{match.group("indent")}"source": "framebus"{comma}'
                f'{match.group("tail")}{match.group("eol") or ""}'
            )
            replaced = True
            break
    if not replaced:
        print("de_perceive config migration failed: source line not found", file=sys.stderr)
        sys.exit(4)

if insertions:
    target_patterns = [
        re.compile(
            r'^(?P<indent>[ \t]*)"(?:source_video_device_name|source_video_device|'
            r'output_video_device_name|output_video_device)"\s*:'
        ),
        re.compile(r'^(?P<indent>[ \t]*)"model_path"\s*:'),
        re.compile(r'^(?P<indent>[ \t]*)"track"\s*:'),
        re.compile(r'^(?P<indent>[ \t]*)"backend"\s*:'),
    ]
    insert_at = None
    indent = "    "
    for target_re in target_patterns:
        for index, line in enumerate(lines):
            if line.lstrip().startswith("//"):
                continue
            match = target_re.match(line)
            if match:
                insert_at = index
                indent = match.group("indent") or indent
                break
        if insert_at is not None:
            break
    if insert_at is None:
        print("de_perceive config migration failed: no insertion point", file=sys.stderr)
        sys.exit(5)

    insertion_lines = [
        f'{indent}"{key}": {json.dumps(value)},\n' for key, value in insertions
    ]
    lines[insert_at:insert_at] = insertion_lines

migrated_text = "".join(lines)
try:
    json.loads(strip_line_comments(migrated_text))
except json.JSONDecodeError as exc:
    print(f"de_perceive config migration failed validation: {exc}", file=sys.stderr)
    sys.exit(6)

with open(out_path, "w", encoding="utf-8") as out_file:
    out_file.write(migrated_text)
PY
  local migrate_rc=$?
  if [[ $migrate_rc -ne 0 ]]; then
    echo -e "${YELLOW}de_perceive config migration skipped; keeping the saved config unchanged${NC}"
    rm -f "$migrated_config"
    return 0
  fi

  if [[ -f "$migrated_config" ]]; then
    cp "$saved_config" "$target_dir/legacy_de_perceive.config.module.json.bak"
    cp "$migrated_config" "$saved_config"
    rm -f "$migrated_config"
    echo -e "${YELLOW}Migrated: de_perceive.config.module.json legacy video input → framebus${NC}"
    echo -e "${YELLOW}Backup: legacy_de_perceive.config.module.json.bak${NC}"
  fi
}

for mod in $MODULES; do
  deploy_dir="${DEPLOY_DIR[$mod]:-}"
  if [[ -z "$deploy_dir" ]]; then
    echo -e "${RED}Unknown module: $mod${NC}"
    failed+=("$mod"); continue
  fi

  tarball="$REL_DIR/${mod}_${VERSION}.tar.gz"
  sumfile="$REL_DIR/${mod}_${VERSION}.sha256"

  echo -e "${BLUE}${BOLD}--- Deploy: $mod → $deploy_dir/ ---${NC}"

  if [[ ! -f "$tarball" || ! -f "$sumfile" ]]; then
    echo -e "${RED}Missing tarball or checksum for $mod${NC}"
    failed+=("$mod"); continue
  fi

  # 1. Verify checksum
  (cd "$REL_DIR" && sha256sum -c "$(basename "$sumfile")" >/dev/null 2>&1) || {
    echo -e "${RED}CHECKSUM FAIL: $mod${NC}"
    failed+=("$mod"); continue
  }
  echo -e "${GREEN}Checksum OK${NC}"

  # 2. Extract to temp
  TMP=$(mktemp -d)
  tar -xzf "$tarball" -C "$TMP" || {
    echo -e "${RED}EXTRACT FAIL: $mod${NC}"
    rm -rf "$TMP"; failed+=("$mod"); continue
  }

  # The tarball contains a top-level folder named $mod (e.g. de_rpi_gpio)
  src_dir="$TMP/$mod"
  if [[ ! -d "$src_dir" ]]; then
    echo -e "${RED}Tarball top-level folder '$mod' not found${NC}"
    rm -rf "$TMP"; failed+=("$mod"); continue
  fi

  # 3. Ensure deploy dir exists
  mkdir -p "$BASE/$deploy_dir"

  # 4. Save production configs (.local and .config.module*json and root.crt)
  CONF_BK=$(mktemp -d)
  for cf in "$BASE/$deploy_dir"/*.local "$BASE/$deploy_dir"/*.config.module*json "$BASE/$deploy_dir"/root.crt "$BASE/$deploy_dir"/template.json; do
    [[ -f "$cf" ]] && cp "$cf" "$CONF_BK/" 2>/dev/null
  done

  # 5. Remove old release files. Runtime files are kept on purpose:
  #    logs/ dirs, *.log files and __pycache__ dirs (services may create them
  #    as root, so pi cannot remove them). Any other failed removal is fatal.
  if ! clean_deploy_dir "$BASE/$deploy_dir"; then
    echo -e "${RED}CLEANUP FAIL: $mod - cannot remove old files in $BASE/$deploy_dir (root-owned?). Module NOT deployed.${NC}"
    if ! restore_configs "$CONF_BK" "$BASE/$deploy_dir"; then
      echo -e "${RED}CLEANUP FAIL: $mod - the saved config restore did not complete. The version file is unchanged.${NC}"
    fi
    rm -rf "$CONF_BK" "$TMP"
    failed+=("$mod"); continue
  fi

  # 6. Copy new files from tarball (includes dotfiles; failure is fatal)
  if ! cp -a "$src_dir"/. "$BASE/$deploy_dir/"; then
    echo -e "${RED}COPY FAIL: $mod - cannot write new files to $BASE/$deploy_dir. Module NOT deployed.${NC}"
    if ! restore_configs "$CONF_BK" "$BASE/$deploy_dir"; then
      echo -e "${RED}COPY FAIL: $mod - the saved config restore did not complete. The version file is unchanged.${NC}"
    fi
    rm -rf "$CONF_BK" "$TMP"
    failed+=("$mod"); continue
  fi

  # 7. Migrate a legacy de_perceive video config before restoring it
  if [[ "$mod" == "de_perceive" ]]; then
    migrate_de_perceive_config \
      "$CONF_BK/de_perceive.config.module.json" \
      "$BASE/$deploy_dir/de_perceive.config.module.json" \
      "$BASE/$deploy_dir"
  fi

  # 8. Restore production configs (overwrite tarball defaults)
  if ! restore_configs "$CONF_BK" "$BASE/$deploy_dir"; then
    echo -e "${RED}RESTORE FAIL: $mod - new files are in place, but the saved config restore did not complete. The version file is unchanged.${NC}"
    rm -rf "$CONF_BK" "$TMP"
    failed+=("$mod"); continue
  fi
  rm -rf "$CONF_BK"

  # 9. Permissions
  chown -R pi:pi "$BASE/$deploy_dir" 2>/dev/null || true
  find "$BASE/$deploy_dir" -type f -name 'de_*' -exec chmod +x {} \;
  find "$BASE/$deploy_dir" -type f \( -name '*.json' -o -name '*.crt' \) -exec chmod 644 {} \;

  # 10. Update version tracking
  mkdir -p "$VERSION_DIR"
  echo "$VERSION" > "$VERSION_DIR/${deploy_dir}.version"

  rm -rf "$TMP"
  echo -e "${GREEN}$mod deployed → $BASE/$deploy_dir/${NC}"
  deployed+=("$mod")
done

echo
echo -e "${BLUE}${BOLD}=== Summary ===${NC}"
if [[ ${#deployed[@]} -gt 0 ]]; then
  echo -e "${GREEN}Deployed: ${deployed[*]}${NC}"
fi
if [[ ${#failed[@]} -gt 0 ]]; then
  echo -e "${RED}Failed: ${failed[*]}${NC}"
  exit 1
fi
echo -e "${GREEN}${BOLD}✅ All modules deployed.${NC}"
