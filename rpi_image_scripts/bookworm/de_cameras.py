#!/usr/bin/env python3
"""Camera setup helper for the Cockpit Cameras page (de_plugin_cameras).

Reads the live de_capture state (or the module config when de_capture is
down) and prints one JSON object. Applies page edits by writing the
de_capture route overlay and the de_camera camera-list overlay (plain
JSON, temp+rename, one .bak each). The commented module config files are
never touched.

Usage:
  de_cameras.py get
  de_cameras.py apply '<json>' [--dry-run]

get prints:
  {"state_source": "state.json"|"config",
   "cameras":  [{"key","cam_id","name","backend","state","fps","restarts"}],
   "channels": [{"name","route","policy","consumers"}],
   "modules":  [{"name","unit","installed","enabled","active","channel","route"}],
   "video":    ["<camera key>", ...],   # capture key behind each de_camera entry
   "vision":   {"mode": "auto"|"fixed", "camera": "<camera key>"},
   "land":     "<camera key>",
   "ir":       "<camera key>",          # RGB camera de_ir_camera fuses with
   "ir_sensor": {"port","exists","node","usb_id","product","ok"},
   "unassigned_devices": [{"by_path","by_id","card","node"}],
   "perceive_channel": "<channel>",
   "perceive_channel_ok": <bool>,
   "legacy_active": <bool>}

Every camera object also carries device_path ("" when the camera_list
entry has none), path_exists and resolved_node.

apply takes the new page contract:
  {"video": ["c270", "testcam2"],
   "vision": {"mode": "fixed", "camera": "testcam2"},
   "land": "c270",
   "ir": "c270",
   "modules": {"de_camera": true, "de_tracker": false},
   "add_cameras": [{"device": "/dev/video2", "name": "C270"}],
   "remove_cameras": ["c270"]}
Every part except modules is optional. video writes one fixed
stream_<key> de_capture channel per camera and one framebus entry per
camera in de_camera.config.cameras.json. vision mode auto writes trk as
follow_stream with no fixed route; mode fixed writes trk fixed to the
camera. land and ir are always fixed; ir is the RGB camera that
de_ir_camera reads on the "ir" channel for the thermal/RGB fusion
("" clears the route). de_perceive must read trk; the helper never
writes a separate route for it.

add_cameras and remove_cameras edit the de_capture camera_list. The
helper copies the effective list into the de_capture overlay and edits
it there (the commented module config stays as it is). An added camera
gets a v4l2 on_demand entry with "device_path" set to the device given:
a /dev/v4l/by-path or by-id link, or /dev/videoN ("video2" and "2" are
accepted too). The device must exist and be a video capture node that
no entry selects yet. {"csi": "<libcamera id or model>"} adds a CSI
camera (IMX500 or a normal Pi camera) that rpicam-hello --list-cameras
lists; get reports those as "csi_cameras" [{"kind","ref","index","name",
"device","backend","saved"}]. When the module config holds an entry for
it ("saved"), that entry comes back as it was, with its params; else a
new rpicam_vid entry gets --camera N. The test camera (/dev/video99) is
always part of the de_capture list: a remove of it is refused and every
camera list write puts it back. Video cameras (de_camera) attach it or
not. A removed camera leaves the video set, its
stream_<key> channel drops out, and every other route to it is cleared
(trk goes back to follow_stream). Both need de_capture in list mode.

The legacy form stays accepted for one release:
  {"channels": {"stream": "cam0", "trk": "follow_stream", "ir": ""},
   "modules":  {"de_camera": true, "de_tracker": false}}
A legacy channel value is a camera key, cam_id or name, "" to clear the
route, or "follow_stream" for the follow_stream policy.

Only units that changed get enable --now or disable --now. de_capture
restarts only when its overlay file changes; de_camera restarts only
when its overlay file changes. de_ir_camera does not turn on without a
supported IR sensor; turning it off is always allowed. When a
LEGACY_CAM_SERVICES unit is active, apply refuses and changes nothing.
Camera keys are converted to lowercase and accepted.
"""

import fcntl
import json
import os
import re
import shutil
import struct
import subprocess
import sys

# Hardcoded to /home/pi because cockpit runs this via superuser (root),
# where os.path.expanduser("~") resolves to /root.
CAPTURE_CONFIG = "/home/pi/drone_engage/de_capture/de_capture.config.module.json"
CAPTURE_OVERLAY = "/home/pi/drone_engage/de_capture/de_capture.config.cameras.json"
CAMERA_CONFIG = "/home/pi/drone_engage/de_camera/de_camera.config.module.json"
CAMERA_OVERLAY = "/home/pi/drone_engage/de_camera/de_camera.config.cameras.json"
PERCEIVE_CONFIG = "/home/pi/drone_engage/de_perceive/de_perceive.config.module.json"
IR_CONFIG = "/home/pi/drone_engage/de_ir_camera/de_ir_camera.config.module.json"
IR_SENSOR_USB_ID = "0416:b020"
CAPTURE_UNIT = "de_capture.service"
CAMERA_UNIT = "de_camera.service"
DEFAULT_SOCKET_DIR = "/tmp/de_capture"
V4L_BY_PATH_DIR = "/dev/v4l/by-path"
V4L_BY_ID_DIR = "/dev/v4l/by-id"
UNIT_DIRS = ("/etc/systemd/system", "/run/systemd/system",
             "/usr/lib/systemd/system", "/lib/systemd/system")

# Linux VIDIOC_QUERYCAP on struct v4l2_capability (104 bytes), and the
# two capability bits that make a node usable as a streaming camera.
VIDIOC_QUERYCAP = 0x80685600
V4L2_CAP_VIDEO_CAPTURE = 0x00000001
V4L2_CAP_STREAMING = 0x04000000

# Non-camera drivers from de_capture's node probe in
# droneengage_capture src/backends/capture_backend.cpp (kNonCameraDrivers):
# the Pi CSI receiver, ISP and codec blocks, and the virtual loopback device.
# rp1-cfe is the Pi 5 CSI receiver driver in the same platform pipeline.
NON_CAMERA_DRIVERS = (
    "unicam",
    "rp1-cfe",
    "pispbe",
    "bcm2835-isp",
    "bcm2835-codec",
    "rpivid",
    "v4l2 loopback",
    "v4l2loopback",
)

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
KEY_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")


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


def load_strict_json(path):
    """Parse a strict-JSON overlay. A missing or broken file is ignored,
    as the modules ignore it."""
    try:
        with open(path, "r") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return {}


def slugify(name):
    """Same rule as de_common cameraSlugify: lowercase alnum, other runs
    -> _, a leading digit gets cam_, maximum 32 chars."""
    out = re.sub(r"_+", "_", re.sub(r"[^a-z0-9]+", "_", name.lower())).strip("_")
    if out and out[0].isdigit():
        out = "cam_" + out
    if len(out) > 32:
        out = out[:32].rstrip("_")
    return out


def valid_key(key):
    return isinstance(key, str) and KEY_RE.match(key) is not None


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


def read_sysfs_value(path):
    try:
        with open(path, "r") as f:
            return f.read().strip()
    except OSError:
        return ""


def usb_device_from_sysfs(node, sys_root="/sys"):
    if not node.startswith("/dev/"):
        return {"usb_id": "", "product": ""}
    sys_root = os.path.normpath(sys_root)
    sys_device = os.path.join(sys_root, "class/tty", os.path.basename(node), "device")
    if not os.path.exists(sys_device):
        return {"usb_id": "", "product": ""}
    current = os.path.realpath(sys_device)
    for _ in range(8):
        vendor = read_sysfs_value(os.path.join(current, "idVendor")).lower()
        product_id = read_sysfs_value(os.path.join(current, "idProduct")).lower()
        if vendor and product_id:
            return {
                "usb_id": vendor + ":" + product_id,
                "product": read_sysfs_value(os.path.join(current, "product")),
            }
        parent = os.path.dirname(current)
        inside_root = parent == sys_root or parent.startswith(sys_root + os.sep)
        if parent == current or not inside_root:
            break
        current = parent
    return {"usb_id": "", "product": ""}


def ir_sensor_state():
    cfg = load_jsonc(IR_CONFIG)
    camera = cfg.get("camera") if isinstance(cfg.get("camera"), dict) else {}
    port = camera.get("source_ir_port")
    if not isinstance(port, str):
        port = ""
    exists = bool(port) and os.path.exists(port)
    node = os.path.realpath(port) if exists else ""
    usb = usb_device_from_sysfs(node) if node else {"usb_id": "", "product": ""}
    return {
        "port": port,
        "exists": exists,
        "node": node,
        "usb_id": usb["usb_id"],
        "product": usb["product"],
        "ok": bool(exists and usb["usb_id"] == IR_SENSOR_USB_ID),
    }


def ir_sensor_block_message(state):
    sensor = state.get("ir_sensor") or {}
    port = sensor.get("port") or "<not configured>"
    if not sensor.get("exists"):
        detail = f"no IR sensor found at {port}"
    else:
        detail = f"unknown device at {port}"
    return (f"cannot enable de_ir_camera: {detail}; the supported sensor "
            f"is a Meridian MI48 with USB ID {IR_SENSOR_USB_ID}")


def _dict(value):
    return value if isinstance(value, dict) else {}


def capture_camera_list_state(module_cfg, overlay):
    """(entries, has_list) for the de_capture camera_list that counts.
    As in de_capture, a valid overlay list replaces the module config
    list wholesale. An empty list is still list mode; scan mode means
    no valid list at all."""
    entries = _dict(overlay.get("camera")).get("camera_list")
    if isinstance(entries, list):
        return entries, True
    entries = _dict(module_cfg.get("camera")).get("camera_list")
    if isinstance(entries, list):
        return entries, True
    return [], False


def capture_camera_entries(module_cfg, overlay):
    """The de_capture camera_list that counts."""
    return capture_camera_list_state(module_cfg, overlay)[0]


def capture_slugify(name):
    """The de_capture manager's slug rule: lowercase alnum, every other
    byte becomes _, edge underscores drop; runs are not collapsed."""
    out = "".join(c.lower() if c.isalnum() else "_" for c in name).strip("_")
    return out


def capture_entry_key(entry, index):
    if not isinstance(entry, dict):
        return f"cam_{index}"
    raw_key = entry.get("key")
    if isinstance(raw_key, str) and raw_key.strip():
        return raw_key.strip().lower()
    name = entry.get("name")
    if isinstance(name, str):
        key = capture_slugify(name)
        if key:
            return key
    return f"cam_{index}"


def _aliases(*values):
    out = set()
    for value in values:
        if value:
            text = str(value).lower()
            out.add(text)
            out.add(slugify(text))
            out.add(capture_slugify(text))
    out.discard("")
    return out


def entry_matches_camera(entry, index, cam):
    key = capture_entry_key(entry, index)
    cam_id = entry.get("cam_id") or key
    entry_aliases = _aliases(key, cam_id, entry.get("name"))
    cam_aliases = _aliases(cam.get("key"), cam.get("cam_id"), cam.get("name"))
    return bool(entry_aliases & cam_aliases)


def annotate_camera_device_paths(cameras, entries):
    """Add the configured stable-path state to each live/config camera."""
    valid_entries = [e for e in entries if isinstance(e, dict)]
    for cam in cameras:
        if not isinstance(cam, dict):
            continue
        entry = None
        for i, candidate in enumerate(valid_entries):
            if entry_matches_camera(candidate, i, cam):
                entry = candidate
                break
        device_path = ""
        if entry is not None and isinstance(entry.get("device_path"), str):
            device_path = entry.get("device_path").strip()
        exists = bool(device_path) and os.path.exists(device_path)
        cam["in_list"] = entry is not None
        cam["test"] = entry_is_testcam(entry)
        cam["device_path"] = device_path
        cam["path_exists"] = exists
        cam["resolved_node"] = (canonical_video_node(os.path.realpath(device_path))
                                if exists else "")


def _c_string(raw):
    return raw.split(b"\0", 1)[0].decode("utf-8", "replace")


def probe_v4l2_node(node):
    """VIDIOC_QUERYCAP for one node. capture_node is true only for a
    streaming video-capture node; metadata-only nodes stay false."""
    result = {"driver": "", "card": "", "capture_node": False,
              "can_capture": False}
    try:
        fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
    except OSError:
        return result
    try:
        buf = bytearray(104)
        try:
            fcntl.ioctl(fd, VIDIOC_QUERYCAP, buf, True)
        except OSError:
            return result
        result["driver"] = _c_string(buf[0:16]).lower()
        result["card"] = _c_string(buf[16:48])
        _, capabilities, device_caps = struct.unpack_from("III", buf, 80)
        caps = device_caps or capabilities
        result["can_capture"] = bool(
            caps & V4L2_CAP_VIDEO_CAPTURE and caps & V4L2_CAP_STREAMING)
        result["capture_node"] = bool(
            caps & V4L2_CAP_VIDEO_CAPTURE and caps & V4L2_CAP_STREAMING
            and result["driver"] not in NON_CAMERA_DRIVERS)
    finally:
        os.close(fd)
    return result


def canonical_video_node(node):
    base = os.path.basename(node)
    if re.match(r"^video[0-9]+$", base):
        return "/dev/" + base
    return node


def scan_v4l2_capture_devices(by_path_dir=V4L_BY_PATH_DIR,
                              by_id_dir=V4L_BY_ID_DIR):
    """Capture nodes visible through /dev/v4l/by-path/*-video-index0."""
    devices = []
    seen_nodes = set()
    try:
        names = sorted(os.listdir(by_path_dir))
    except OSError:
        names = []
    try:
        id_names = sorted(os.listdir(by_id_dir))
    except OSError:
        id_names = []

    for name in names:
        if not name.endswith("-video-index0"):
            continue
        by_path = os.path.join(by_path_dir, name)
        raw_node = os.path.realpath(by_path)
        node = canonical_video_node(raw_node)
        if node in seen_nodes:
            continue
        probe = probe_v4l2_node(raw_node)
        if not probe["capture_node"]:
            continue
        seen_nodes.add(node)
        by_id = ""
        for id_name in id_names:
            candidate = os.path.join(by_id_dir, id_name)
            if canonical_video_node(os.path.realpath(candidate)) == node:
                by_id = candidate
                break
        devices.append({
            "by_path": by_path,
            "by_id": by_id,
            "card": probe["card"],
            "node": node,
        })
    return devices


def entry_selects_node(entry, node, card):
    """True when a camera_list entry selects this node. Selector precedence
    matches de_capture: non-empty device_path, then device_num, then
    device_name."""
    if not isinstance(entry, dict):
        return False
    device_path = entry.get("device_path")
    if isinstance(device_path, str) and device_path.strip():
        return canonical_video_node(os.path.realpath(device_path.strip())) == node
    try:
        device_num = int(entry.get("device_num"))
    except (TypeError, ValueError):
        device_num = None
    if device_num is not None:
        return node == f"/dev/video{device_num}"
    device_name = entry.get("device_name")
    return isinstance(device_name, str) and bool(device_name) and card == device_name


def scan_mode_camera_nodes(cameras):
    """Video nodes scan-mode de_capture cameras own.

    state.json has no node field today, but scan-mode v4l2 cameras are
    named videoN after the node the manager opened. The node and path
    fields are accepted too so a future state file needs no helper
    change."""
    nodes = set()
    for cam in cameras:
        if not isinstance(cam, dict):
            continue
        for field in ("node", "resolved_node", "device_path"):
            value = cam.get(field)
            if isinstance(value, str) and value.strip():
                nodes.add(canonical_video_node(os.path.realpath(value.strip())))
        for field in ("name", "key", "cam_id"):
            value = cam.get(field)
            if not isinstance(value, str):
                continue
            match = re.fullmatch(r"video([0-9]+)", value.strip().lower())
            if match:
                nodes.add("/dev/video" + match.group(1))
    return nodes


def unassigned_capture_devices(entries, devices, scan_mode=False, cameras=None):
    if scan_mode:
        used_nodes = scan_mode_camera_nodes(cameras or [])
        return [dev for dev in devices if dev["node"] not in used_nodes]
    valid_entries = [e for e in entries if isinstance(e, dict)]
    return [dev for dev in devices
            if not any(entry_selects_node(entry, dev["node"], dev["card"])
                       for entry in valid_entries)]


def merged_channels(module_cfg, overlay):
    """Effective channel table: name -> {camera, policy}. The overlay's
    channels.<ch> values win over the module config's."""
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
                cur["policy"] = (entry.get("policy") or "fixed").lower()
    return channels


def config_cameras(module_cfg, overlay):
    """Camera fallback list from the effective camera block (no live state)."""
    cameras = []
    for index, entry in enumerate(capture_camera_entries(module_cfg, overlay)):
        if not isinstance(entry, dict) or not entry.get("name"):
            continue
        key = capture_entry_key(entry, index)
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


def de_camera_list_state():
    """(overlay, entries, source): the de_camera camera_list that counts.
    A valid overlay list replaces the module config list wholesale, even
    when it is empty."""
    overlay = load_strict_json(CAMERA_OVERLAY)
    camera = _dict(overlay.get("camera"))
    entries = camera.get("camera_list")
    if isinstance(entries, list):
        return overlay, entries, "overlay"

    module_cfg = load_jsonc(CAMERA_CONFIG)
    entries = _dict(module_cfg.get("camera")).get("camera_list")
    if isinstance(entries, list):
        return overlay, entries, "config"
    return overlay, [], "config"


def de_camera_entry_key(entry, index):
    """The key de_camera derives for one camera_list entry."""
    if not isinstance(entry, dict):
        return f"cam_{index}"
    raw_key = entry.get("key")
    if isinstance(raw_key, str) and raw_key.strip():
        key = raw_key.strip().lower()
        if valid_key(key):
            return key
    name = entry.get("name")
    if isinstance(name, str):
        key = slugify(name)
        if valid_key(key):
            return key
    return f"cam_{index}"


def camera_policies(module_cfg, overlay):
    """Capture policy per camera key / cam_id (lowercase), overlay wins."""
    policies = {}
    for block in (_dict(_dict(module_cfg.get("capture")).get("cameras")),
                  _dict(_dict(overlay.get("capture")).get("cameras"))):
        for ref, entry in block.items():
            if isinstance(entry, dict) and entry.get("policy"):
                policies[str(ref).lower()] = str(entry["policy"]).lower()
    return policies


def is_external_entry(entry, socket_dir):
    """A de_camera entry that reads a frame-bus socket outside de_capture,
    for example de_ir_camera's /tmp/de_ir_camera/thermal.sock. It is not
    a capture camera: the page never lists it as a video camera and apply
    keeps it in camera_list as it is."""
    if not isinstance(entry, dict) or entry.get("source") != "framebus":
        return False
    sock = entry.get("frame_bus_socket")
    if not isinstance(sock, str) or not sock.strip():
        return False
    base = os.path.normpath(socket_dir or DEFAULT_SOCKET_DIR)
    return os.path.dirname(os.path.normpath(sock.strip())) != base


def external_video_entries(state):
    return [e for e in state["video_entries"]
            if is_external_entry(e, state.get("socket_dir"))]


def resolved_video_keys(entries, cameras, channels, socket_dir=None):
    """The capture camera key behind each de_camera camera_list entry.

    A framebus entry reads a de_capture channel, so its camera is the
    camera that channel routes to now. A hand-written entry such as
    {"key": "cam_test", "frame_bus_channel": "test"} then reports the
    capture key of the test camera, which the page can match. Entries
    that cannot be resolved keep the key de_camera derives. External
    entries (is_external_entry) are left out."""
    chan_by_name = {c.get("name"): c for c in channels
                    if isinstance(c, dict) and c.get("name")}
    resolver = camera_resolver(cameras)
    keys = []
    valid_entries = [e for e in entries
                     if isinstance(e, dict)
                     and isinstance(e.get("name"), str)
                     and e.get("name")]
    for i, entry in enumerate(valid_entries):
        if is_external_entry(entry, socket_dir):
            continue
        key = ""
        bus_channel = entry.get("frame_bus_channel")
        if entry.get("source") == "framebus" and bus_channel:
            chan = chan_by_name.get(bus_channel) or {}
            route = (chan.get("route") or "").strip()
            if route:
                key = resolve_route_key(cameras, route)
        if not key:
            entry_key = de_camera_entry_key(entry, i)
            key = resolver.get(entry_key) or entry_key
        if key not in keys:
            keys.append(key)
    return keys


def collect_state():
    """The merged current view used by both get and apply."""
    module_cfg = load_jsonc(CAPTURE_CONFIG)
    overlay = load_strict_json(CAPTURE_OVERLAY)
    camera_overlay, video_entries, video_source = de_camera_list_state()
    camera_entries, capture_has_list = capture_camera_list_state(module_cfg, overlay)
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
        cameras = config_cameras(module_cfg, overlay)
        channels = [{"name": name, "route": cfg["camera"],
                     "policy": cfg["policy"], "consumers": 0}
                    for name, cfg in channels_cfg.items()]
        source = "config"

    annotate_camera_device_paths(cameras, camera_entries)
    v4l2_devices = scan_v4l2_capture_devices()
    unassigned = unassigned_capture_devices(camera_entries, v4l2_devices,
                                            scan_mode=not capture_has_list,
                                            cameras=cameras)

    policies = camera_policies(module_cfg, overlay)
    for cam in cameras:
        if isinstance(cam, dict) and "policy" not in cam:
            pol = (policies.get(str(cam.get("key", "")).lower())
                   or policies.get(str(cam.get("cam_id", "")).lower()))
            if pol:
                cam["policy"] = pol

    perceive_ch = perceive_channel()
    chan_by_name = {c["name"]: c for c in channels if c.get("name")}
    modules = []
    for name, fixed_ch in MODULE_CHANNELS.items():
        unit = f"{name}.service"
        # de_perceive has no independent source in the page contract: it
        # shares trk with de_tracker. Its real configured channel is
        # reported only as perceive_channel / perceive_channel_ok.
        ch = fixed_ch if fixed_ch is not None else "trk"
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
        "camera_overlay": camera_overlay,
        "video_entries": video_entries,
        "video_source": video_source,
        "video": resolved_video_keys(video_entries, cameras, channels,
                                     socket_dir),
        "unassigned_devices": unassigned,
        "csi_cameras": detected_csi_cameras(module_cfg, overlay,
                                            camera_entries, capture_has_list),
        "capture_module_cfg": module_cfg,
        "capture_entries": camera_entries,
        "capture_has_list": capture_has_list,
        "perceive_channel": perceive_ch,
        "ir_sensor": ir_sensor_state(),
        "legacy_active": [u for u in LEGACY_CAM_SERVICES if unit_active(u)],
    }


def camera_resolver(cameras):
    """Map key / cam_id / name / slugged name (any case) -> canonical key."""
    lookup = {}
    for cam in cameras:
        key = cam.get("key")
        if not key:
            continue
        key = str(key).lower()
        for alias in (key, cam.get("cam_id"), cam.get("name")):
            if alias:
                lookup[str(alias).lower()] = key
                lookup[slugify(str(alias))] = key
    return lookup


def resolve_route_key(cameras, route):
    """Resolve a state.json route (normally a cam_id) to a camera key."""
    route = (route or "").strip()
    if not route:
        return ""
    resolver = camera_resolver(cameras)
    ref = route.lower()
    return resolver.get(ref) or resolver.get(slugify(ref)) or ref


def effective_routes(state):
    """Current route per channel, keyed by channel name. The live
    state.json route wins (resolved cam_id -> key); without it the
    merged config route counts."""
    routes = {name: cfg["camera"]
              for name, cfg in state["channels_cfg"].items()}
    for c in state["channels"]:
        name = c.get("name")
        if not name:
            continue
        routes[name] = resolve_route_key(state["cameras"], c.get("route"))
    return routes


def channel_policy(state, name):
    for chan in state["channels"]:
        if chan.get("name") == name:
            return (chan.get("policy") or "fixed").lower()
    cfg = state["channels_cfg"].get(name, {})
    return (cfg.get("policy") or "fixed").lower()


def vision_from_state(state):
    policy = channel_policy(state, "trk")
    camera = effective_routes(state).get("trk", "")
    return {
        "mode": "auto" if policy == FOLLOW_STREAM else "fixed",
        "camera": camera,
    }


def public_state(state):
    return {
        "state_source": state["state_source"],
        "cameras": state["cameras"],
        "channels": state["channels"],
        "modules": state["modules"],
        "video": state["video"],
        "vision": vision_from_state(state),
        "land": effective_routes(state).get("land", ""),
        "ir": effective_routes(state).get("ir", ""),
        "unassigned_devices": state["unassigned_devices"],
        "csi_cameras": state["csi_cameras"],
        "perceive_channel": state["perceive_channel"],
        "perceive_channel_ok": state["perceive_channel"] == "trk",
        "ir_sensor": state["ir_sensor"],
        "legacy_active": bool(state["legacy_active"]),
    }


def normalize_modules(raw):
    modules = raw if raw is not None else {}
    if isinstance(modules, list):
        modules = {m.get("name"): bool(m.get("enabled")) for m in modules
                   if isinstance(m, dict) and m.get("name")}
    if not isinstance(modules, dict):
        fail("apply json needs 'modules' as an object or array")
    return modules


def normalize_legacy_channels(raw):
    channels = raw if raw is not None else {}
    if isinstance(channels, list):
        channels = {c.get("name"): c.get("route", "") for c in channels
                    if isinstance(c, dict) and c.get("name")}
    if not isinstance(channels, dict):
        fail("apply json needs 'channels' as an object or array")
    return channels


def resolve_camera_ref(raw, state, label):
    """Resolve a key/cam_id/name to the canonical lowercase key. Unknown
    refs are accepted only when no camera inventory exists."""
    if not isinstance(raw, str) or not raw.strip():
        fail(f"{label} needs a camera key")
    ref = raw.strip().lower()
    resolver = camera_resolver(state["cameras"])
    key = resolver.get(ref) or resolver.get(slugify(ref))
    if key:
        return key.lower()
    if state["cameras"]:
        valid = sorted({str(c.get("key")).lower() for c in state["cameras"]
                        if c.get("key")})
        fail(f"unknown camera '{raw}' for {label} "
             f"(known: {', '.join(valid)})")
    if not valid_key(ref):
        fail(f"invalid camera key '{raw}' for {label}")
    return ref


def normalize_video(raw, state):
    if not isinstance(raw, list):
        fail("apply json needs 'video' as an array of camera keys")
    keys = []
    for item in raw:
        key = resolve_camera_ref(item, state, "video")
        if key not in keys:
            keys.append(key)
    return keys


def normalize_vision(raw, state):
    if not isinstance(raw, dict):
        fail("apply json needs 'vision' as an object")
    mode = str(raw.get("mode") or "").strip().lower()
    if mode not in ("auto", "fixed"):
        fail("vision mode must be 'auto' or 'fixed'")
    if mode == "auto":
        return {"mode": "auto", "camera": ""}
    return {"mode": "fixed",
            "camera": resolve_camera_ref(raw.get("camera"), state, "vision")}


def normalize_land(raw, state):
    if raw is None or (isinstance(raw, str) and not raw.strip()):
        return ""
    return resolve_camera_ref(raw, state, "land")


def normalize_ir(raw, state):
    if raw is None or (isinstance(raw, str) and not raw.strip()):
        return ""
    return resolve_camera_ref(raw, state, "ir")


def legacy_channel_edits(raw_channels, state):
    edits = {}
    for raw_name, raw_value in raw_channels.items():
        name = str(raw_name).strip().lower()
        if not name:
            fail("legacy channel names must not be empty")
        if raw_value is None or str(raw_value).strip() == "":
            edits[name] = {"camera": "", "policy": "fixed"}
            continue
        ref = str(raw_value).strip().lower()
        if ref == FOLLOW_STREAM:
            edits[name] = {"camera": "", "policy": FOLLOW_STREAM}
            continue
        edits[name] = {"camera": resolve_camera_ref(ref, state,
                                                    f"channel '{name}'"),
                       "policy": "fixed"}
    return edits


def capture_camera_lookup(state):
    lookup = {}
    for cam in state["cameras"]:
        key = cam.get("key")
        if key:
            lookup[str(key).lower()] = cam
    return lookup


def existing_video_lookup(state):
    lookup = {}
    valid_entries = [e for e in state["video_entries"]
                     if isinstance(e, dict)
                     and isinstance(e.get("name"), str)
                     and e.get("name")]
    for i, entry in enumerate(valid_entries):
        lookup[de_camera_entry_key(entry, i)] = entry
    return lookup


def video_overlay_entries(video_keys, state):
    """One de_camera framebus entry per selected video camera, then the
    external entries (de_ir_camera tracks) unchanged."""
    capture_by_key = capture_camera_lookup(state)
    existing_by_key = existing_video_lookup(state)
    entries = []
    for key in video_keys:
        name = key
        cam_id = key
        cam = capture_by_key.get(key)
        if cam:
            name = cam.get("name") or name
            cam_id = cam.get("cam_id") or cam_id
        elif key in existing_by_key:
            old = existing_by_key[key]
            name = old.get("name") or name
            cam_id = old.get("cam_id") or cam_id
        entries.append({
            "name": name,
            "key": key,
            "cam_id": cam_id,
            "source": "framebus",
            "frame_bus_channel": f"stream_{key}",
        })
    entries.extend(copy_overlay(e) for e in external_video_entries(state))
    return entries


def copy_overlay(overlay):
    return json.loads(json.dumps(overlay))


def build_capture_overlay(state, video_keys, channel_edits):
    """Merge the wanted video/vision/land state into the de_capture
    overlay. Other overlay keys and channel profile fields stay as they
    are. Tool-owned stream_<key> channels that left the video set drop
    out."""
    overlay = copy_overlay(state["overlay"])
    capture = _dict(overlay.get("capture"))
    overlay["capture"] = capture
    channels = _dict(capture.get("channels"))
    capture["channels"] = channels

    if video_keys is not None:
        wanted_names = {f"stream_{key}" for key in video_keys}
        for name in list(channels):
            if name.startswith("stream_") and name not in wanted_names:
                del channels[name]
        for key in video_keys:
            name = f"stream_{key}"
            entry = channels.get(name)
            if not isinstance(entry, dict):
                entry = {}
            else:
                entry = dict(entry)
            entry["camera"] = key
            entry["policy"] = "fixed"
            channels[name] = entry

    for name, edit in channel_edits.items():
        entry = channels.get(name)
        if not isinstance(entry, dict):
            entry = {}
        else:
            entry = dict(entry)
        entry["camera"] = edit["camera"]
        entry["policy"] = edit["policy"]
        channels[name] = entry

    return overlay


def build_camera_overlay(state, video_keys):
    overlay = copy_overlay(state["camera_overlay"])
    camera = _dict(overlay.get("camera"))
    overlay["camera"] = camera
    camera["camera_list"] = video_overlay_entries(video_keys, state)
    return overlay


NEW_CAMERA_PARAMS = {"backend": "v4l2", "policy": "on_demand",
                     "width": 640, "height": 480, "fps": 15}
DEVICE_PATH_RE = re.compile(r"^/dev/[A-Za-z0-9_.:@+/-]+$")
LOOPBACK_DRIVERS = ("v4l2 loopback", "v4l2loopback")
RPICAM_VID_BINARIES = ("/usr/local/bin/rpicam-vid", "/usr/bin/rpicam-vid")
IMX500_POST_PROCESS = "/home/pi/rpicam-apps/assets/imx500_mobilenet_ssd.json"
LIST_CAMERAS_TOOLS = ("/usr/local/bin/rpicam-hello", "/usr/bin/rpicam-hello",
                      "/usr/bin/libcamera-hello")
LIST_CAMERAS_RE = re.compile(r"^\s*(\d+)\s*:\s*(\S+).*\((/[^)]+)\)\s*$")


I2C_DEVICES_DIR = "/sys/bus/i2c/devices"
DEVICETREE_ROOT = "/sys/firmware/devicetree"
# image sensor driver names; a lens (VCM) driver such as dw9807 also has
# a v4l-subdev and must not count as a camera
CSI_SENSOR_RE = re.compile(r"^(imx|ov|ar|gc|os|s5k|hm|sc|vd)\d", re.IGNORECASE)


def sysfs_csi_cameras():
    """CSI sensors from sysfs, without opening the camera:
    [{"index", "id", "model"}]. id is the devicetree path, the same as the
    libcamera camera id. index is the place in the id order; the add step
    reads the exact --camera index from rpicam-hello."""
    cams = []
    try:
        names = sorted(os.listdir(I2C_DEVICES_DIR))
    except OSError:
        return []
    for name in names:
        dev = os.path.join(I2C_DEVICES_DIR, name)
        try:
            subdevs = [n for n in os.listdir(os.path.join(dev, "video4linux"))
                       if n.startswith("v4l-subdev")]
        except OSError:
            continue
        if not subdevs:
            continue
        node = os.path.realpath(os.path.join(dev, "of_node"))
        if not node.startswith(DEVICETREE_ROOT + "/base/"):
            continue
        model = read_sysfs_value(os.path.join(dev, "name")) or ""
        model = model.split()[0] if model else ""
        if not CSI_SENSOR_RE.match(model):
            continue
        cams.append({"id": node[len(DEVICETREE_ROOT):], "model": model})
    cams.sort(key=lambda c: c["id"])
    for i, cam in enumerate(cams):
        cam["index"] = i
    return cams


def list_csi_cameras(probe=False):
    """Pi camera-connector (CSI) cameras: [{"index", "id", "model"}].
    The page poll reads sysfs only (probe False): rpicam-hello
    --list-cameras opens libcamera and can disturb a camera that is
    streaming. The add step probes with rpicam-hello for the exact
    --camera index, and falls back to sysfs. The IMX500 and the normal Pi
    cameras (imx708, imx219, ov5647, ...) have no /dev/videoN capture node
    of their own, so the v4l2 scan cannot list them. A USB camera that
    libcamera also lists is left out: its id is not a /base/ path."""
    if not probe:
        return sysfs_csi_cameras()
    for tool in LIST_CAMERAS_TOOLS:
        if not os.path.isfile(tool):
            continue
        try:
            proc = subprocess.run([tool, "--list-cameras"], capture_output=True,
                                  text=True, timeout=8)
        except (OSError, subprocess.SubprocessError):
            return []
        cams = []
        for line in (proc.stdout or "").splitlines():
            match = LIST_CAMERAS_RE.match(line)
            if match and match.group(3).startswith("/base/"):
                cams.append({"index": int(match.group(1)), "id": match.group(3),
                             "model": match.group(2)})
        return cams or sysfs_csi_cameras()
    return sysfs_csi_cameras()


def camera_params_table(module_cfg, overlay):
    """capture.cameras params per lowercase key, overlay fields over the
    module config fields (as de_capture merges them)."""
    params = {}
    for block in (_dict(_dict(module_cfg.get("capture")).get("cameras")),
                  _dict(_dict(overlay.get("capture")).get("cameras"))):
        for key, value in block.items():
            if isinstance(value, dict):
                params.setdefault(str(key).lower(), {}).update(value)
    return params


def entry_params(entry, index, params):
    key = capture_entry_key(entry, index)
    return (params.get(key) or params.get(str(entry.get("cam_id") or "").lower())
            or {})


def rpicam_camera_index(cam_params):
    """The --camera N an rpicam_vid entry passes (0 when it passes none)."""
    match = re.search(r"--camera\s+(\d+)", str(cam_params.get("args") or ""))
    return int(match.group(1)) if match else 0


def entry_selects_csi(entry, index, cam, params):
    """True when a camera_list entry owns this CSI camera: its device_name
    is a part of the libcamera id or model (as in de_capture), or the slug
    of the id (the scan-mode name); or it is an rpicam_vid entry with no
    device_name on the same --camera index."""
    if not isinstance(entry, dict):
        return False
    wanted = entry.get("device_name")
    if isinstance(wanted, str) and wanted.strip():
        wanted = wanted.strip().lower()
        return (wanted in cam["id"].lower() or wanted in cam["model"].lower()
                or wanted == capture_slugify(cam["id"]))
    cam_params = entry_params(entry, index, params)
    if str(cam_params.get("backend", "")).lower() != "rpicam_vid":
        return False
    if entry.get("device_path") or entry.get("device_num") is not None:
        return False
    return rpicam_camera_index(cam_params) == cam["index"]


def saved_csi_entry(module_cfg, overlay, entries, cam):
    """(key, entry) of a module config camera_list entry for this CSI
    camera that the effective list does not hold, or None. The page adds
    it back as it was, with its module config params."""
    saved = _dict(module_cfg.get("camera")).get("camera_list")
    if not isinstance(saved, list):
        return None
    params = camera_params_table(module_cfg, overlay)
    used = set()
    for i, entry in enumerate(entries):
        if isinstance(entry, dict):
            used |= entry_aliases(entry, i)
    for i, entry in enumerate(saved):
        if not isinstance(entry, dict) or entry_aliases(entry, i) & used:
            continue
        if entry_selects_csi(entry, i, cam, params):
            return capture_entry_key(entry, i), entry
    return None


def detected_csi_cameras(module_cfg, overlay, entries, has_list):
    """CSI cameras that are connected but not in the camera list:
    [{"kind": "csi", "ref", "index", "name", "device", "saved"}]. saved is
    the module config key the add restores, or "" for a new entry."""
    if not has_list:
        return []
    params = camera_params_table(module_cfg, overlay)
    out = []
    for cam in list_csi_cameras():
        if any(entry_selects_csi(e, i, cam, params) for i, e in enumerate(entries)):
            continue
        saved = saved_csi_entry(module_cfg, overlay, entries, cam)
        out.append({"kind": "csi", "ref": cam["id"], "index": cam["index"],
                    "name": cam["model"], "device": cam["id"],
                    "backend": "rpicam_vid", "saved": saved[0] if saved else ""})
    return out


def new_csi_params(cam):
    """de_capture params for a new CSI camera: rpicam_vid, the backend the
    production IMX500 uses, with --camera N for the connector."""
    binary = next((b for b in RPICAM_VID_BINARIES if os.path.isfile(b)),
                  RPICAM_VID_BINARIES[0])
    params = {"backend": "rpicam_vid", "binary": binary,
              "policy": "on_demand", "width": 640, "height": 480, "fps": 15}
    if cam["index"]:
        params["args"] = f"--camera {cam['index']}"
    if cam["model"].lower() == "imx500":
        params.update({"policy": "warm", "width": 832, "height": 600})
        if os.path.isfile(IMX500_POST_PROCESS):
            params["post_process_file"] = IMX500_POST_PROCESS
    return params


def normalize_device_ref(raw):
    """A device the user names: /dev/videoN, videoN or N (any case), or
    another /dev path such as a /dev/v4l/by-path link (kept as given)."""
    if not isinstance(raw, str) or not raw.strip():
        fail("add_cameras needs a 'device' for each camera")
    text = raw.strip()
    match = (re.fullmatch(r"(?:/dev/)?video([0-9]+)", text, re.IGNORECASE)
             or re.fullmatch(r"([0-9]+)", text))
    if match:
        return f"/dev/video{int(match.group(1))}"
    if (not DEVICE_PATH_RE.match(text)
            or "/../" in text + "/" or "/./" in text + "/"):
        fail(f"invalid device path '{raw}' (use /dev/videoN or a /dev/v4l link)")
    return text


def entry_aliases(entry, index):
    key = capture_entry_key(entry, index)
    return _aliases(key, entry.get("cam_id") or key, entry.get("name"))


def unique_camera_key(base, used):
    key = base if valid_key(base) else ("cam_" + base)[:32].strip("_")
    if not valid_key(key):
        key = "cam"
    candidate, n = key, 2
    while candidate in used:
        suffix = f"_{n}"
        candidate = key[:32 - len(suffix)] + suffix
        n += 1
    return candidate


def unique_camera_name(base, used):
    candidate, n = base, 2
    while candidate.lower() in used:
        candidate = f"{base} {n}"
        n += 1
    return candidate


def new_csi_camera_entry(raw, entries, state):
    """(entry, params) for a connected CSI camera: the saved module config
    entry when there is one (params None - its module config params stay),
    else a new rpicam_vid entry."""
    wanted = str(raw.get("csi") or "").strip()
    cams = list_csi_cameras(probe=True)
    cam = next((c for c in cams if c["id"] == wanted), None) or next(
        (c for c in cams if c["model"].lower() == wanted.lower()), None)
    if cam is None:
        fail(f"CSI camera '{wanted}' not found (rpicam-hello --list-cameras)")
    module_cfg = state["capture_module_cfg"]
    params = camera_params_table(module_cfg, state["overlay"])
    for i, entry in enumerate(entries):
        if entry_selects_csi(entry, i, cam, params):
            fail(f"CSI camera {cam['model']} is already in the camera list "
                 f"as '{capture_entry_key(entry, i)}'")
    saved = saved_csi_entry(module_cfg, state["overlay"], entries, cam)
    if saved:
        return copy_overlay(saved[1]), None
    name = raw.get("name")
    name = name.strip()[:64] if isinstance(name, str) and name.strip() else cam["model"]
    used_keys = {capture_entry_key(e, i) for i, e in enumerate(entries)}
    used_names = {str(e.get("name", "")).lower() for e in entries}
    name = unique_camera_name(name, used_names)
    key = unique_camera_key(capture_slugify(name).lower(), used_keys)
    entry = {"name": name, "device_name": cam["id"].lower(),
             "key": key, "cam_id": key}
    return entry, new_csi_params(cam)


def new_camera_entry(raw, entries, state=None):
    """(camera_list entry, capture params or None) for an add_cameras item:
    {"device": ...} for a V4L2 node, or {"csi": <libcamera id or model>}
    for a CSI camera that rpicam-hello lists."""
    if isinstance(raw, str):
        raw = {"device": raw}
    if not isinstance(raw, dict):
        fail("add_cameras needs objects like {\"device\": \"/dev/video2\"}")
    if raw.get("csi") is not None:
        return new_csi_camera_entry(raw, entries, state)
    device = normalize_device_ref(raw.get("device"))
    if not os.path.exists(device):
        fail(f"device {device} not found")
    real = os.path.realpath(device)
    node = canonical_video_node(real)
    probe = probe_v4l2_node(real)
    usable = probe["capture_node"] or (
        probe["can_capture"] and probe["driver"] in LOOPBACK_DRIVERS)
    if not usable:
        fail(f"device {device} ({node}) is not a video capture node")
    for i, entry in enumerate(entries):
        if entry_selects_node(entry, node, probe["card"]):
            fail(f"device {device} ({node}) is already in the camera list "
                 f"as '{capture_entry_key(entry, i)}'")

    name = raw.get("name")
    name = name.strip() if isinstance(name, str) else ""
    if not name:
        name = probe["card"].strip() or os.path.basename(node)
    name = name[:64]
    used_keys = {capture_entry_key(e, i) for i, e in enumerate(entries)}
    used_names = {str(e.get("name", "")).lower() for e in entries}
    name = unique_camera_name(name, used_names)
    key = unique_camera_key(capture_slugify(name).lower(), used_keys)
    return ({"name": name, "device_path": device, "key": key, "cam_id": key},
            dict(NEW_CAMERA_PARAMS))


def plan_camera_list(data, state):
    """(entries, added_keys, removed_keys) or None when the request does
    not edit the camera list."""
    adds = data.get("add_cameras")
    removes = data.get("remove_cameras")
    if adds is None and removes is None:
        return None
    if adds is not None and not isinstance(adds, list):
        fail("apply json needs 'add_cameras' as an array")
    if removes is not None and not isinstance(removes, list):
        fail("apply json needs 'remove_cameras' as an array")
    if not state["capture_has_list"]:
        fail("de_capture has no camera_list (it scans for cameras); "
             "add a camera_list to its config before adding or removing cameras")

    entries = [copy_overlay(e) for e in state["capture_entries"]
               if isinstance(e, dict)]
    removed = []
    for raw in removes or []:
        ref = str(raw or "").strip().lower()
        if not ref:
            fail("remove_cameras needs camera keys")
        found = None
        for i, entry in enumerate(entries):
            if _aliases(ref) & entry_aliases(entry, i):
                found = i
                break
        if found is None:
            fail(f"camera '{raw}' is not in the de_capture camera list")
        if entry_is_testcam(entries[found]):
            fail("the test camera is always part of de_capture and cannot be "
                 "removed; untick it under Video cameras to detach it from "
                 "de_camera")
        removed.append(capture_entry_key(entries[found], found))
        del entries[found]

    added = {}
    for raw in adds or []:
        entry, params = new_camera_entry(raw, entries, state)
        entries.append(entry)
        added[capture_entry_key(entry, len(entries) - 1)] = params
    added.update(ensure_testcam(entries, state["capture_module_cfg"]))
    return entries, added, removed


def apply_camera_list(overlay, entries, added, removed, state):
    """Write the edited camera_list and the per-camera params into the
    de_capture overlay; drop what belonged to removed cameras."""
    camera = _dict(overlay.get("camera"))
    overlay["camera"] = camera
    camera["camera_list"] = entries
    capture = _dict(overlay.get("capture"))
    overlay["capture"] = capture
    cameras = _dict(capture.get("cameras"))
    for key in removed:
        cameras.pop(key, None)
    for key, params in added.items():
        # a restored entry keeps its module config params: drop any
        # override so the field-by-field merge does not change them
        if params is None:
            cameras.pop(key, None)
        else:
            cameras[key] = params
    if cameras:
        capture["cameras"] = cameras
    else:
        capture.pop("cameras", None)
    channels = _dict(capture.get("channels"))
    for key in removed:
        channels.pop(f"stream_{key}", None)
    if channels:
        capture["channels"] = channels


def removed_route_edits(state, removed):
    """Channel edits that clear every route to a removed camera."""
    if not removed:
        return {}
    aliases = set()
    for cam in state["cameras"]:
        cam_aliases = _aliases(cam.get("key"), cam.get("cam_id"), cam.get("name"))
        if cam_aliases & set(removed):
            aliases |= cam_aliases
    aliases |= set(removed)
    edits = {}
    for name, cfg in effective_routes(state).items():
        if name.startswith("stream_"):
            continue
        if cfg and _aliases(cfg) & aliases:
            edits[name] = ({"camera": "", "policy": FOLLOW_STREAM}
                           if name == "trk" else {"camera": "", "policy": "fixed"})
    return edits


def plan_modules(req_modules, state):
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
                if name == "de_ir_camera" and not state["ir_sensor"].get("ok"):
                    fail(ir_sensor_block_message(state))
                enable.append(mod["unit"])
        elif mod["enabled"] or mod["active"]:
            disable.append(mod["unit"])
    return enable, disable


def perceive_block_message(state):
    return ("de_perceive reads frame bus channel "
            f"'{state['perceive_channel']}', not 'trk'; fix the "
            "de_perceive config before changing the Tracker + AI source")


def plan_apply(data):
    if not isinstance(data, dict):
        fail("apply argument must be a JSON object")
    state = collect_state()

    if state["legacy_active"]:
        fail("a legacy camera unit is active "
             f"({', '.join(state['legacy_active'])}); refusing to change "
             "the camera setup")

    list_edit = plan_camera_list(data, state)
    new_form = any(k in data for k in ("video", "vision", "land", "ir",
                                       "add_cameras", "remove_cameras"))
    legacy_form = "channels" in data
    if new_form and legacy_form:
        fail("use either video/vision/land/ir or the legacy channels form, not both")

    video_keys = None
    wanted_vision = None
    wanted_land = None
    channel_edits = {}

    if not legacy_form:
        if "video" in data:
            video_keys = normalize_video(data.get("video"), state)
        if "vision" in data:
            if state["perceive_channel"] != "trk":
                fail(perceive_block_message(state))
            wanted_vision = normalize_vision(data.get("vision"), state)
            if wanted_vision["mode"] == "auto":
                channel_edits["trk"] = {"camera": "", "policy": FOLLOW_STREAM}
            else:
                channel_edits["trk"] = {"camera": wanted_vision["camera"],
                                        "policy": "fixed"}
        if "land" in data:
            wanted_land = normalize_land(data.get("land"), state)
            channel_edits["land"] = {"camera": wanted_land, "policy": "fixed"}
        if "ir" in data:
            channel_edits["ir"] = {"camera": normalize_ir(data.get("ir"), state),
                                   "policy": "fixed"}
        if list_edit is not None and list_edit[2]:
            removed = list_edit[2]
            for name, edit in removed_route_edits(state, removed).items():
                channel_edits.setdefault(name, edit)
            base_video = video_keys if video_keys is not None else state["video"]
            if any(k in removed for k in base_video):
                video_keys = [k for k in base_video if k not in removed]
    else:
        req_channels = normalize_legacy_channels(data.get("channels"))
        requested_edits = legacy_channel_edits(req_channels, state)
        if "trk" in requested_edits and state["perceive_channel"] != "trk":
            fail(perceive_block_message(state))
        if (state["perceive_channel"] != "trk"
                and state["perceive_channel"] in requested_edits):
            fail("de_perceive reads frame bus channel "
                 f"'{state['perceive_channel']}'; this helper never writes "
                 "a separate de_perceive route")

        # Keep the one-release legacy behavior: a channels/modules apply
        # writes every known channel route explicitly, so no channel falls
        # back to the single-camera auto-route. The only exception is a
        # wrongly configured de_perceive channel - the helper never writes
        # a separate route for it.
        routes = effective_routes(state)
        for name, route in routes.items():
            if (state["perceive_channel"] != "trk"
                    and name == state["perceive_channel"]):
                continue
            channel_edits[name] = {"camera": route,
                                   "policy": channel_policy(state, name)}
        channel_edits.update(requested_edits)

    req_modules = normalize_modules(data.get("modules"))
    enable, disable = plan_modules(req_modules, state)

    capture_overlay = copy_overlay(state["overlay"])
    if video_keys is not None or channel_edits:
        capture_overlay = build_capture_overlay(state, video_keys, channel_edits)
    if list_edit is not None:
        apply_camera_list(capture_overlay, *list_edit, state)
    write_capture_overlay = capture_overlay != state["overlay"]

    camera_overlay = copy_overlay(state["camera_overlay"])
    if video_keys is not None:
        camera_overlay = build_camera_overlay(state, video_keys)
    write_camera_overlay = camera_overlay != state["camera_overlay"]

    restart = []
    if write_capture_overlay:
        restart.append(CAPTURE_UNIT)
    if write_camera_overlay:
        restart.append(CAMERA_UNIT)

    plan = {
        "changed": (write_capture_overlay or write_camera_overlay
                    or bool(enable) or bool(disable)),
        "write_overlay": write_capture_overlay,
        "write_camera_overlay": write_camera_overlay,
        "overlay_path": CAPTURE_OVERLAY,
        "camera_overlay_path": CAMERA_OVERLAY,
        "overlay": capture_overlay,
        "camera_overlay": camera_overlay,
        "restart": restart,
        "enable": enable,
        "disable": disable,
    }
    if video_keys is not None:
        plan["video"] = video_keys
    if wanted_vision is not None:
        plan["vision"] = wanted_vision
    if wanted_land is not None:
        plan["land"] = wanted_land
    if list_edit is not None:
        plan["added"] = list(list_edit[1])
        plan["removed"] = list_edit[2]
    return plan


def write_json_file(path, data):
    if os.path.isfile(path):
        shutil.copy2(path, path + ".bak")
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)


def do_apply(data, dry_run):
    plan = plan_apply(data)
    if dry_run:
        plan["dry_run"] = True
        print(json.dumps(plan, indent=2))
        return

    errors = []
    writes = []
    if plan["write_overlay"]:
        writes.append((CAPTURE_OVERLAY, plan["overlay"]))
    if plan["write_camera_overlay"]:
        writes.append((CAMERA_OVERLAY, plan["camera_overlay"]))
    for path, content in writes:
        try:
            write_json_file(path, content)
        except OSError as e:
            errors.append(f"write {path}: {e}")
    if errors:
        result = {"ok": False, "changed": plan["changed"], "errors": errors}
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
              "write_camera_overlay": plan["write_camera_overlay"],
              "restart": plan["restart"],
              "enable": plan["enable"], "disable": plan["disable"],
              "added": plan.get("added", []),
              "removed": plan.get("removed", [])}
    if errors:
        result["errors"] = errors
        print(json.dumps(result, indent=2))
        print("ERROR: " + "; ".join(errors), file=sys.stderr)
        sys.exit(1)
    print(json.dumps(result, indent=2))


TESTCAM_UNIT = "de_testcam_feed.service"
TESTCAM_DEVICE = "/dev/video99"
TESTCAM_VIDEO_NR = 99


def entry_is_testcam(entry):
    if not isinstance(entry, dict):
        return False
    try:
        if int(entry.get("device_num", -1)) == TESTCAM_VIDEO_NR:
            return True
    except (TypeError, ValueError):
        pass
    path = entry.get("device_path")
    return (isinstance(path, str) and bool(path.strip())
            and canonical_video_node(os.path.realpath(path.strip())) == TESTCAM_DEVICE)


def testcam_cam_id(entries):
    """The cam_id of the camera_list entry bound to the loopback device."""
    for i, entry in enumerate(entries):
        if entry_is_testcam(entry):
            return entry.get("cam_id") or capture_entry_key(entry, i)
    return None


TESTCAM_DEFAULT_ENTRY = {"name": "TestVideo", "device_num": TESTCAM_VIDEO_NR,
                         "key": "testcam", "cam_id": "testcam"}
TESTCAM_DEFAULT_PARAMS = {"backend": "v4l2", "device_path": TESTCAM_DEVICE,
                          "policy": "on_demand", "width": 640, "height": 480,
                          "fps": 15}


def testcam_entry_for(module_cfg):
    """(entry, params or None) the camera list must hold for the test
    camera, or None when this unit has no test camera. The module config
    entry wins (params None - its module config params stay)."""
    saved = _dict(module_cfg.get("camera")).get("camera_list")
    for entry in saved if isinstance(saved, list) else []:
        if entry_is_testcam(entry):
            return copy_overlay(entry), None
    if os.path.exists(TESTCAM_DEVICE):
        return dict(TESTCAM_DEFAULT_ENTRY), dict(TESTCAM_DEFAULT_PARAMS)
    return None


def ensure_testcam(entries, module_cfg):
    """The test camera is always part of de_capture: append it to entries
    when it is missing. Returns {key: params} for what it appended."""
    if any(entry_is_testcam(e) for e in entries):
        return {}
    found = testcam_entry_for(module_cfg)
    if found is None:
        return {}
    entry, params = found
    entries.append(entry)
    return {capture_entry_key(entry, len(entries) - 1): params}


def testcam_state():
    module_cfg = load_jsonc(CAPTURE_CONFIG) if os.path.isfile(CAPTURE_CONFIG) else {}
    overlay = load_strict_json(CAPTURE_OVERLAY)
    entries, _has_list = capture_camera_list_state(module_cfg, overlay)
    cam_id = testcam_cam_id(entries)
    cam_state = None
    cam_fps = 0.0
    cam_key = None
    state = None
    if cam_id:
        socket_dir = ((module_cfg.get("capture") or {}).get("socket_dir")
                      or DEFAULT_SOCKET_DIR)
        state = read_state(socket_dir)
        for cam in (state or {}).get("cameras", []):
            if cam.get("cam_id") == cam_id:
                cam_state = cam.get("state")
                cam_fps = cam.get("fps", 0.0)
                cam_key = cam.get("key")
                break
    label = ""
    try:
        label = open("/sys/class/video4linux/video%d/name" % TESTCAM_VIDEO_NR).read().strip()
    except OSError:
        pass
    channels = []
    if cam_id:
        for ch in ((state or {}).get("channels", []) if cam_id else []):
            if ch.get("route") == cam_id:
                channels.append(ch.get("name"))
    return {
        "device": os.path.exists(TESTCAM_DEVICE),
        "device_label": label,
        "cam_id": cam_id,
        "key": cam_key or cam_id,
        "feeder_installed": unit_installed(TESTCAM_UNIT),
        "feeder_enabled": unit_enabled(TESTCAM_UNIT),
        "feeder_active": unit_active(TESTCAM_UNIT),
        "capture_state": cam_state,
        "capture_fps": cam_fps,
        "routed_channels": channels,
        "configured": cam_id is not None,
    }


def ensure_testcam_in_capture():
    """Put the test camera back in the de_capture list when an older edit
    took it out. Returns the keys it added."""
    state = collect_state()
    if not state["capture_has_list"] or state["legacy_active"]:
        return []
    if any(entry_is_testcam(e) for e in state["capture_entries"]):
        return []
    plan = plan_apply({"add_cameras": []})
    if not plan["write_overlay"]:
        return []
    write_json_file(CAPTURE_OVERLAY, plan["overlay"])
    systemctl("restart", CAPTURE_UNIT)
    return plan.get("added", [])


def do_testcam(op):
    if op == "status":
        print(json.dumps(testcam_state(), indent=2))
        return
    if op not in ("on", "off"):
        fail(f"unknown testcam operation '{op}'")
    errors = []
    if op == "on":
        if not unit_installed(TESTCAM_UNIT):
            fail(f"{TESTCAM_UNIT} is not installed")
        rc, _, err = systemctl("enable", "--now", TESTCAM_UNIT)
        if rc != 0:
            errors.append(f"enable {TESTCAM_UNIT}: {err or rc}")
        try:
            ensure_testcam_in_capture()
        except OSError as e:
            errors.append(f"add the test camera to de_capture: {e}")
    else:
        rc, _, err = systemctl("disable", "--now", TESTCAM_UNIT)
        if rc != 0:
            errors.append(f"disable {TESTCAM_UNIT}: {err or rc}")
    result = {"ok": not errors}
    result.update(testcam_state())
    if errors:
        result["errors"] = errors
        print(json.dumps(result, indent=2))
        print("ERROR: " + "; ".join(errors), file=sys.stderr)
        sys.exit(1)
    print(json.dumps(result, indent=2))


def main():
    if len(sys.argv) < 2:
        print("Usage: de_cameras.py {get|apply '<json>' [--dry-run]|testcam {status|on|off}}",
              file=sys.stderr)
        sys.exit(1)

    action = sys.argv[1].lower()
    if action == "testcam":
        op = sys.argv[2].lower() if len(sys.argv) > 2 else "status"
        do_testcam(op)
        return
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
