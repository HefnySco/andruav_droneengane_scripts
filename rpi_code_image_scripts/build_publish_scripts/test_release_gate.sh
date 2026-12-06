#!/usr/bin/env bash
#
# test_release_gate.sh — exercise the sim separation gate in
# sh_package_modules.sh without a compiler. Fake ELF files are made by
# printf of the 4 magic bytes plus payload text.
#
# Every case runs the real script with DE_RELEASE_SRC_ROOT /
# DE_RELEASE_OUT_DIR pointed at a temp tree and DE_CHECK_NO_SIM pointed
# at a real check_no_sim.sh (env override, the $HOME/de_code default,
# or a droneengage_common checkout next to this repo).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGE_SCRIPT="$SCRIPT_DIR/sh_package_modules.sh"
MIRROR_SCRIPT="$SCRIPT_DIR/../../rpi_image_scripts/building_code/sh_package_modules.sh"

# Locate a real check_no_sim.sh for the positive gate calls.
if [[ -n "${DE_CHECK_NO_SIM:-}" ]]; then
    GATE_TOOL="$DE_CHECK_NO_SIM"
elif [[ -f "$HOME/de_code/droneengage_common/tools/check_no_sim.sh" ]]; then
    GATE_TOOL="$HOME/de_code/droneengage_common/tools/check_no_sim.sh"
else
    GATE_TOOL=""
    for probe in "$SCRIPT_DIR"/../../../*/droneengage_common/tools/check_no_sim.sh; do
        if [[ -f "$probe" ]]; then
            GATE_TOOL="$(cd "$(dirname "$probe")" && pwd)/$(basename "$probe")"
            break
        fi
    done
fi
if [[ -z "$GATE_TOOL" || ! -f "$GATE_TOOL" ]]; then
    echo "FAIL: no check_no_sim.sh found (set DE_CHECK_NO_SIM)" >&2
    exit 1
fi
echo "gate tool: $GATE_TOOL"

PASS=0
FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

# fresh_tree <name> — makes TMP work dir, sets SRC and OUT
fresh_tree() {
    TMP_ROOT="$(mktemp -d)"
    SRC="$TMP_ROOT/src"
    OUT="$TMP_ROOT/out"
    mkdir -p "$SRC" "$OUT"
}

# mk_mod <name> <file> <content...> — one module dir with one file
mk_mod() {
    local mod="$1" file="$2"; shift 2
    mkdir -p "$SRC/$mod"
    printf '%s' "$*" > "$SRC/$mod/$file"
}

run_pkg() {
    env DE_RELEASE_SRC_ROOT="$SRC" DE_RELEASE_OUT_DIR="$OUT" \
        DE_CHECK_NO_SIM="$GATE_TOOL" \
        bash "$PACKAGE_SCRIPT" "$@" 2>&1
}

ELF=$'\x7fELF'
MARKER="DE_SIM_BUILD_MARKER_V1"

echo "case 1: clean module packages"
fresh_tree
mk_mod de_cam de_cam "$ELF clean binary"
mk_mod de_cam notes.txt "plain text"
if run_pkg v9.9.9 de_cam > "$TMP_ROOT/log"; then ok "exit 0"; else bad "exit $?: $(tail -1 "$TMP_ROOT/log")"; fi
[[ -f "$OUT/de_cam_v9.9.9.tar.gz" ]]  && ok "tarball"  || bad "no tarball"
[[ -f "$OUT/de_cam_v9.9.9.sha256" ]]  && ok "sha256"   || bad "no sha256"
[[ -f "$OUT/de_cam_LATEST" ]]         && ok "_LATEST"  || bad "no _LATEST"
rm -rf "$TMP_ROOT"

echo "case 2: *_sim file name refuses the whole run"
fresh_tree
mk_mod de_bad de_x_sim "$ELF sim"
mk_mod de_good de_good "$ELF clean"
run_pkg all > "$TMP_ROOT/log" 2>&1
[[ $? -ne 0 ]] && ok "non-zero exit" || bad "exited 0"
[[ ! -f "$OUT/de_bad_all.tar.gz" && ! -f "$OUT/de_good_all.tar.gz" \
   && ! -f "$OUT/de_bad_LATEST" && ! -f "$OUT/de_good_LATEST" ]] \
    && ok "no artifacts for any module" || bad "artifacts leaked: $(ls "$OUT")"
rm -rf "$TMP_ROOT"

echo "case 3: ELF file carrying the marker is refused and printed"
fresh_tree
mk_mod de_x de_x "$ELF payload $MARKER"
run_pkg all > "$TMP_ROOT/log" 2>&1
[[ $? -ne 0 ]]                       && ok "non-zero exit"   || bad "exited 0"
grep -q "de_x" "$TMP_ROOT/log"       && ok "file printed"    || bad "file not in output"
[[ -z "$(ls -A "$OUT")" ]]           && ok "no artifacts"    || bad "artifacts leaked"
rm -rf "$TMP_ROOT"

echo "case 4: .so file carrying the marker is refused"
fresh_tree
mk_mod de_lib lib.so "$ELF $MARKER"
run_pkg all > "$TMP_ROOT/log" 2>&1
[[ $? -ne 0 ]] && ok "non-zero exit" || bad "exited 0"
[[ -z "$(ls -A "$OUT")" ]] && ok "no artifacts" || bad "artifacts leaked"
rm -rf "$TMP_ROOT"

echo "case 5: missing gate tool refuses"
fresh_tree
mk_mod de_cam de_cam "$ELF clean"
env DE_RELEASE_SRC_ROOT="$SRC" DE_RELEASE_OUT_DIR="$OUT" \
    DE_CHECK_NO_SIM="$TMP_ROOT/no_such_tool.sh" \
    bash "$PACKAGE_SCRIPT" v1.0 > "$TMP_ROOT/log" 2>&1
[[ $? -ne 0 ]] && ok "non-zero exit" || bad "exited 0"
[[ -z "$(ls -A "$OUT")" ]] && ok "no tarball" || bad "artifacts leaked"
rm -rf "$TMP_ROOT"

echo "case 6: the two published copies stay identical"
diff -q "$PACKAGE_SCRIPT" "$MIRROR_SCRIPT" > /dev/null \
    && ok "copies identical" || bad "copies differ"

echo
echo "release gate test: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
