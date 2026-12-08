#!/usr/bin/env python3
"""Camera setup helper for the Cockpit Cameras page (de_plugin_cameras).

Reads the live de_capture state (or the module config when de_capture is
down) and prints one JSON object. Applies page edits by writing the
route overlay de_capture.config.cameras.json (plain JSON, temp+rename,
one .bak) and by enabling/disabling the consumer units. The commented
de_capture.config.module.json is never touched.

Usage:
  de_cameras.py get
  de_cameras.py apply '<json>' [--dry-run]

get prints:
  {"state_source": "state.json"|"config",
   "cameras":  [{"key","cam_id","name","backend","state","fps","restarts"}],
   "channels": [{"name","route","policy","consumers"}],
   "modules":  [{"name","unit","installed","enabled","active","channel","route"}],
   "legacy_active": <bool>}

apply takes the editable parts only (the get array forms are also accepted):
  {"channels": {"stream": "cam0", "trk": "follow_stream", "ir": ""},
   "modules":  {"de_camera": true, "de_tracker": false}}
A channel value is a camera key, cam_id or name (lowercased before use),
"" to clear the route, or "follow_stream" to leave the channel to its
follow_stream policy ("Same as video" on the page). A module value is
the wanted on/off state; only units that changed get enable --now or
disable --now. de_capture restarts only when a channel route changed.
When a LEGACY_CAM_SERVICES unit is active, apply refuses and changes
nothing.
"""

import json
import os
import re
import shutil
import subprocess
import sys

# Hardcoded to /home/pi because cockpit runs this via superuser (root),
# where os.path.expanduser("~") resolves to /root.
CAPTURE_CONFIG = "/home/pi/drone_engage/de_capture/de_capture.config.module.json"
CAPTURE_OVERLAY = "/home/pi/drone_engage/de_capture/de_capture.config.cameras.json"
PERCEIVE_CONFIG = "/home/pi/drone_engage/de_perceive/de_perceive.config.module.json"
CAPTURE_UNIT = "de_capture.service"
DEFAULT_SOCKET_DIR = "/tmp/de_capture"
UNIT_DIRS = ("/etc/systemd/system", "/run/systemd/system",
             "/usr/lib/systemd/system", "/lib/systemd/system")

# The de_capture consumer modules the page can switch. name -> fixed
# channel; de_perceive reads its channel from its own config instead.
MODULE_CHANNELS = {
    "de_camera": "stream",
    "de_tracker": "trk",
    "de_perceive": None,
    "de_precland": "land",
    "de_ir_camera": "ir",
}

# Same list as enable_and_restart_rpi_cam.sh - the camera_manager_wrapper
# pipeline units. A running one means a legacy mode owns the camera.
LEGACY_CAM_SERVICES = [
    "de_camera_rpi_cam.service",
    "de_camera_imx_ai.service",
    "de_camera_tracker.service",
    "de_camera_perceive.service",
    "de_camera_teststream.service",
    "de_camera_gimbal.service",
    "de_camera_golbal_yolo.service",
    "de_pysenxor_stream.service",
]

FOLLOW_STREAM = "follow_stream"


def fail(message):
    print(json.dumps({"ok": False, "error": message}))
    print(f"ERROR: {message}", file=sys.stderr)
    sys.exit(1)


def strip_comments(text):
    """Remove // and /* */ comments from JSON text (preserves strings)."""
    def replacer(match):
        s = match.group(0)
        if s.startswith("/"):
            return ""
        return s
    pattern = re.compile(
        r'//.*?$|/\*.*?\*/|\'(?:\\.|[^\\\'])*\'|"(?:\\.|[^\\"])*"',
        re.DOTALL | re.MULTILINE,
    )
    return re.sub(pattern, replacer, text)


def load_jsonc(path):
    """Parse a config file that may carry comments; {} when absent."""
    try:
        with open(path, "r") as f:
            return json.loads(strip_comments(f.read()))
    except FileNotFoundError:
        return {}
    except (OSError, json.JSONDecodeError) as e:
        fail(f"cannot parse {path}: {e}")


def load_overlay():
    """The strict-JSON route overlay. A broken file is ignored, as
    de_capture itself ignores it."""
    try:
        with open(CAPTURE_OVERLAY, "r") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return {}


def slugify(name):
    """Same rule as de_capture: lowercase alnum kept, other chars -> _."""
    return re.sub(r"_+", "_", re.sub(r"[^a-z0-9]+", "_", name.lower())).strip("_")


def systemctl(*args):
    try:
        r = subprocess.run(["systemctl"] + list(args),
                           capture_output=True, text=True, timeout=20)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, "", str(e)


def unit_installed(unit):
    return any(os.path.isfile(os.path.join(d, unit)) for d in UNIT_DIRS)


def unit_enabled(unit):
    rc, out, _ = systemctl("is-enabled", unit)
    if rc == 0:
        return out == "enabled"
    # systemctl can fail on a booted-but-unusable bus; fall back to the
    # wants/requires symlinks.
    for d in UNIT_DIRS:
        for root, _, files in os.walk(d):
            if root.endswith((".wants", ".requires")) and unit in files:
                return True
    return False


def unit_active(unit):
    rc, out, _ = systemctl("is-active", unit)
    return rc == 0 and out == "active"


def perceive_channel():
    cfg = load_jsonc(PERCEIVE_CONFIG)
    ch = cfg.get("frame_bus_channel")
    if isinstance(ch, str) and ch:
        return ch.lower()
    sock = cfg.get("frame_bus_socket")
    if isinstance(sock, str) and sock.endswith(".sock"):
        return os.path.basename(sock)[:-5].lower()
    return "trk"


def _dict(value):
    return value if isinstance(value, dict) else {}


def merged_channels(module_cfg, overlay):
    """Effective channel table: name -> {camera, policy}. The overlay's
    channels.<ch>.camera wins over the module config's."""
    channels = {}
    for block in (_dict(_dict(module_cfg.get("capture")).get("channels")),
                  _dict(_dict(overlay.get("capture")).get("channels"))):
        for name, entry in block.items():
            if not isinstance(entry, dict):
                entry = {}
            cur = channels.setdefault(name, {"camera": "", "policy": "fixed"})
            if "camera" in entry:
                cur["camera"] = entry.get("camera") or ""
            if "policy" in entry:
                cur["policy"] = entry.get("policy") or "fixed"
    return channels


def config_cameras(module_cfg):
    """Camera fallback list from the camera block (no live state)."""
    cameras = []
    cam_list = _dict(module_cfg.get("camera")).get("camera_list", [])
    for entry in cam_list:
        if not isinstance(entry, dict) or not entry.get("name"):
            continue
        key = entry.get("key") or slugify(entry["name"])
        cameras.append({
            "key": key,
            "cam_id": entry.get("cam_id") or key,
            "name": entry["name"],
            "backend": "auto",
            "state": "unknown",
            "fps": 0,
            "restarts": 0,
        })
    return cameras


def read_state(socket_dir):
    try:
        with open(os.path.join(socket_dir, "state.json"), "r") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def collect_state():
    """The merged current view used by both get and apply."""
    module_cfg = load_jsonc(CAPTURE_CONFIG)
    overlay = load_overlay()
    capture = module_cfg.get("capture")
    if not isinstance(capture, dict):
        capture = {}
    socket_dir = capture.get("socket_dir") or DEFAULT_SOCKET_DIR
    state = read_state(socket_dir)
    channels_cfg = merged_channels(module_cfg, overlay)

    if state:
        cameras = state.get("cameras", [])
        channels = state.get("channels", [])
        # live routes win; fill in channels the state file does not list
        live = {c.get("name"): c for c in channels if isinstance(c, dict)}
        for name, cfg in channels_cfg.items():
            if name not in live:
                channels.append({"name": name, "route": cfg["camera"],
                                 "policy": cfg["policy"], "consumers": 0})
        source = "state.json"
    else:
        cameras = config_cameras(module_cfg)
        channels = [{"name": name, "route": cfg["camera"],
                     "policy": cfg["policy"], "consumers": 0}
                    for name, cfg in channels_cfg.items()]
        source = "config"

    chan_by_name = {c["name"]: c for c in channels if c.get("name")}
    modules = []
    for name, fixed_ch in MODULE_CHANNELS.items():
        unit = f"{name}.service"
        ch = fixed_ch if fixed_ch is not None else perceive_channel()
        chan = chan_by_name.get(ch, {})
        route = chan.get("route", "")
        if chan.get("policy") == FOLLOW_STREAM:
            route = "same-as-video"
        modules.append({
            "name": name,
            "unit": unit,
            "installed": unit_installed(unit),
            "enabled": unit_enabled(unit),
            "active": unit_active(unit),
            "channel": ch,
            "route": route,
        })

    return {
        "state_source": source,
        "socket_dir": socket_dir,
        "cameras": cameras,
        "channels": channels,
        "channels_cfg": channels_cfg,
        "modules": modules,
        "overlay": overlay,
        "legacy_active": [u for u in LEGACY_CAM_SERVICES if unit_active(u)],
    }


def public_state(state):
    return {
        "state_source": state["state_source"],
        "cameras": state["cameras"],
        "channels": state["channels"],
        "modules": state["modules"],
        "legacy_active": bool(state["legacy_active"]),
    }


def camera_resolver(cameras):
    """Map key / cam_id / name / slugged name (any case) -> canonical key."""
    lookup = {}
    for cam in cameras:
        key = cam.get("key")
        if not key:
            continue
        for alias in (key, cam.get("cam_id"), cam.get("name")):
            if alias:
                lookup[str(alias).lower()] = key
                lookup[slugify(str(alias))] = key
    return lookup


def normalize_apply(data):
    """Accept the dict form or the get-mirror array form; -> (channels,
    modules) dicts."""
    channels = data.get("channels", {})
    if isinstance(channels, list):
        channels = {c.get("name"): c.get("route", "") for c in channels
                    if isinstance(c, dict) and c.get("name")}
    modules = data.get("modules", {})
    if isinstance(modules, list):
        modules = {m.get("name"): bool(m.get("enabled")) for m in modules
                   if isinstance(m, dict) and m.get("name")}
    if not isinstance(channels, dict) or not isinstance(modules, dict):
        fail("apply json needs 'channels' and 'modules' as objects or arrays")
    return channels, modules


def effective_routes(state):
    """Current route per channel, keyed by channel name. The live
    state.json route wins (resolved cam_id -> key); without it the
    merged config route counts."""
    resolver = camera_resolver(state["cameras"])
    routes = {name: cfg["camera"]
              for name, cfg in state["channels_cfg"].items()}
    for c in state["channels"]:
        name = c.get("name")
        if not name:
            continue
        live = (c.get("route") or "").strip()
        routes[name] = resolver.get(live.lower(), live) if live else ""
    return routes


def resolve_routes(requested, state):
    """(desired, current) route per channel. A requested channel takes
    its resolved camera key; an unrequested one keeps its current route,
    so every known channel lands in the overlay explicitly."""
    resolver = camera_resolver(state["cameras"])
    current = effective_routes(state)
    req = {str(n).lower(): v for n, v in requested.items()}

    desired = dict(current)
    for name, raw in req.items():
        if raw is None or str(raw).strip() == "":
            desired[name] = ""
            continue
        ref = str(raw).strip().lower()
        if ref == FOLLOW_STREAM:
            desired[name] = ""
            continue
        key = resolver.get(ref) or resolver.get(slugify(ref))
        if key is None:
            if state["cameras"]:
                valid = sorted({c.get("key") for c in state["cameras"]
                                if c.get("key")})
                fail(f"unknown camera '{raw}' for channel '{name}' "
                     f"(known: {', '.join(valid)})")
            key = slugify(ref)
        desired[name] = key
    return desired, current


def plan_apply(data):
    if not isinstance(data, dict):
        fail("apply argument must be a JSON object")
    req_channels, req_modules = normalize_apply(data)
    state = collect_state()

    if state["legacy_active"]:
        fail("a legacy camera unit is active "
             f"({', '.join(state['legacy_active'])}); refusing to change "
             "the camera setup")

    # desired routes: every channel pinned explicitly (no auto-route)
    desired_routes, current_routes = resolve_routes(req_channels, state)

    # overlay to write: existing content with channels.<ch>.camera updated
    overlay = json.loads(json.dumps(state["overlay"]))
    oc = _dict(overlay.get("capture"))
    overlay["capture"] = oc
    oc = _dict(oc.get("channels"))
    overlay["capture"]["channels"] = oc
    for name, route in desired_routes.items():
        entry = oc.setdefault(name, {})
        if not isinstance(entry, dict):
            entry = oc[name] = {}
        entry["camera"] = route
    write_overlay = overlay != state["overlay"]

    # a restart only when an effective route actually changes
    restart = desired_routes != current_routes

    enable, disable = [], []
    known = {m["name"]: m for m in state["modules"]}
    for raw_name, want in req_modules.items():
        name = str(raw_name).lower()
        if name.endswith(".service"):
            name = name[:-8]
        if name not in known:
            fail(f"unknown module '{raw_name}' "
                 f"(known: {', '.join(sorted(known))})")
        mod = known[name]
        if bool(want):
            if not (mod["enabled"] and mod["active"]):
                if not mod["installed"]:
                    fail(f"cannot enable {name}: unit file is not installed")
                enable.append(mod["unit"])
        elif mod["enabled"] or mod["active"]:
            disable.append(mod["unit"])

    return {
        "changed": write_overlay or restart or bool(enable) or bool(disable),
        "write_overlay": write_overlay,
        "overlay_path": CAPTURE_OVERLAY,
        "overlay": overlay,
        "restart": [CAPTURE_UNIT] if restart else [],
        "enable": enable,
        "disable": disable,
    }


def write_overlay_file(overlay):
    if os.path.isfile(CAPTURE_OVERLAY):
        shutil.copy2(CAPTURE_OVERLAY, CAPTURE_OVERLAY + ".bak")
    tmp = CAPTURE_OVERLAY + ".tmp"
    with open(tmp, "w") as f:
        json.dump(overlay, f, indent=2)
        f.write("\n")
    os.replace(tmp, CAPTURE_OVERLAY)


def do_apply(data, dry_run):
    plan = plan_apply(data)
    if dry_run:
        plan["dry_run"] = True
        print(json.dumps(plan, indent=2))
        return
    errors = []
    if plan["write_overlay"]:
        try:
            write_overlay_file(plan["overlay"])
        except OSError as e:
            errors.append(f"write {CAPTURE_OVERLAY}: {e}")
            result = {"ok": False, "changed": plan["changed"],
                      "errors": errors}
            print(json.dumps(result, indent=2))
            print("ERROR: " + "; ".join(errors), file=sys.stderr)
            sys.exit(1)
    for unit in plan["restart"]:
        rc, _, err = systemctl("restart", unit)
        if rc != 0:
            errors.append(f"restart {unit}: {err or rc}")
    for unit in plan["enable"]:
        rc, _, err = systemctl("enable", "--now", unit)
        if rc != 0:
            errors.append(f"enable {unit}: {err or rc}")
    for unit in plan["disable"]:
        rc, _, err = systemctl("disable", "--now", unit)
        if rc != 0:
            errors.append(f"disable {unit}: {err or rc}")
    result = {"ok": not errors, "changed": plan["changed"],
              "write_overlay": plan["write_overlay"],
              "restart": plan["restart"],
              "enable": plan["enable"], "disable": plan["disable"]}
    if errors:
        result["errors"] = errors
        print(json.dumps(result, indent=2))
        print("ERROR: " + "; ".join(errors), file=sys.stderr)
        sys.exit(1)
    print(json.dumps(result, indent=2))


def main():
    if len(sys.argv) < 2:
        print("Usage: de_cameras.py {get|apply '<json>' [--dry-run]}",
              file=sys.stderr)
        sys.exit(1)

    action = sys.argv[1].lower()
    if action == "get":
        print(json.dumps(public_state(collect_state()), indent=2))
    elif action == "apply":
        if len(sys.argv) < 3:
            fail("apply requires a JSON argument")
        dry_run = "--dry-run" in sys.argv[3:]
        try:
            data = json.loads(sys.argv[2])
        except json.JSONDecodeError as e:
            fail(f"apply argument is not valid JSON: {e}")
        do_apply(data, dry_run)
    else:
        fail(f"unknown action '{sys.argv[1]}'")


if __name__ == "__main__":
    main()
