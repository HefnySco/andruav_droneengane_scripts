# AGENTS.md — RPi Image Scripts (Bookworm)

Shell scripts and helpers for Raspberry Pi (Bookworm, 64-bit) image setup,
camera pipeline, WiFi/AP management, DroneEngage service control, and OEM
image preparation. These scripts live on the Pi under `/home/pi/scripts/`
and are sourced from this repository for distribution.

## Layout

- `wrapper/` — `camera_manager_wrapper` (C++ binary + source). Orchestrates
  the full camera pipeline: rpicam-vid → ffmpeg → v4l2loopback, plus
  optional tracker, AI tracker, gimbal, and de_camera modules.
- `service/` — systemd unit files for DroneEngage modules and camera services.
- `updates/` — OTA deployment helpers (`sh_deploy_modules.sh`,
  `sh_backup_configurations.sh`, `sh_list_versions.sh`).
- `c_helpers/` — `updateConfig` C helper for OEM credential reset.
- `not_used_but_useful/` — archived/legacy scripts.

## WiFi / AP Management

- `wifi_start_ap.sh` — Creates a NetworkManager hotspot `DE_ADMIN`
  (password `droneengage`, AP `192.169.9.1/24`). Stops hostapd/dnsmasq
  to avoid conflicts.
- `wifi_use_wlan.sh <SSID> <Password>` — Switches from AP mode to a
  client WiFi connection. Deletes the hotspot, creates a new NM
  connection profile, and activates it.
- `wifi_clean_all_non_ap.sh` — Deletes all NM connections except `hotspot`.
- `service/check-and-run.service` — On boot, checks for
  `/boot/firmware/activate_ap.txt`; if present, starts AP mode and
  removes the flag file.

### Headless WiFi Connection Fix

On headless Pis (no desktop/GNOME keyring), NetworkManager has no secret
agent running. When `nmcli con up` tries to activate a WiFi connection,
NM cannot provide the stored PSK to wpa_supplicant — it fails with
"No agents were available for this request."

`wifi_use_wlan.sh` works around this by using `nmcli con up <name>
passwd-file <file>` to pass the PSK directly at activation time, bypassing
the secret agent. A temporary file is created via `mktemp`, contains one
line (`802-11-wireless-security.psk=<password>`), and is deleted on script
exit via a `trap`.

## Camera Pipeline

`de_capture` is the only deployment method (CA-0060, CA-0084): it owns
each physical camera and publishes frames on the frame bus
(`/tmp/de_capture/<channel>.sock`). `de_camera`, `de_tracker` and
`de_perceive` consume channels `stream`/`trk` — no v4l2loopback, no
rpicam-vid, no ffmpeg in any release camera mode. Units
`de_capture.service`, `de_camera.service`, `de_tracker.service` and
`de_perceive.service` run it. The IMX500 AI camera also runs through
de_capture: the `rpicam_vid` camera backend spawns rpicam-vid inside the
de_capture worker (CA-0078) and `de_perceive` takes its detections over
UDP (`imx500_udp` backend). Both are per-device
`de_capture.config.local` / `de_perceive.config.local` overrides.

Fresh-image route note (CA-0076, fixed by CA-0109): a channel with no
configured `camera` auto-routes to the single detected camera at
startup, so a clean single-camera install (UVC or CSI) shows video with
no manual route and the decision re-derives on every boot. With 0 or 2+
cameras the unrouted channels still refuse consumers with
kResultNoRoute (-1) until a control-plane route binds them: capability
invoke `capture.route {"ch":"stream","cam":"<key>"}` or an explicit
`camera` key in `de_capture.config.local`. Runtime routes do not
survive a reboot — a config route does. Once `stream` is routed, a
video session open makes de_camera announce the served cam_id and the
`follow_stream` `trk` channel routes itself for de_tracker.

Systemd start sequence (CA-0112): `de_capture.service` is
`Type=notify` — the manager sends `READY=1` only after every configured
channel socket listens under `socket_dir`, so the consumers can never
start before the frame bus exists. `de_camera.service`,
`de_tracker.service` and `de_perceive.service` each carry
`After=` + `Wants=de_capture.service`: they start after
de_capture when both units start, and a manual consumer start pulls
de_capture in. They do not carry `Requires=` or `PartOf=` (CA-0125):
both relations stop the consumer when de_capture stops or restarts.
Instead the consumer process stays running and reconnects to its
frame-bus channel when the socket returns. This is the crash-recovery
replacement — `Restart=on-failure` still restarts one crashed consumer
alone, while a de_capture restart no longer kills the de_camera WebRTC
peer. The camera control scripts still start and stop the full unit set
explicitly. `de_tracker.service` additionally orders
`After=de_perceive.service` with `Wants=` (not `Requires=`): the
tracker reads de_perceive observations when perceive runs, but still
starts on its own when perceive is absent or fails. `de_capture` needs
a binary built with libsystemd — the build links sd_notify only when
`libsystemd-dev` is present, and a no-libsystemd binary never sends
READY so the notify unit would time out.

### First deploy — a board that ran a legacy wrapper mode (CA-0117)

Verified on rpi5 from `legacy:de_camera_teststream.service`
(`camera_manager_wrapper -s` + ffmpeg testsrc2 → v4l2loopback + a
wrapper-spawned de_camera):

1. `sudo systemctl disable --now <legacy_mode_unit>` for the running
   legacy camera unit — `legacy:de_camera_teststream.service` in the
   test. Stop the other wrapper modes too if any are active.
2. `sudo bash ~/scripts/sh_kill_all_camera_apps.sh` — kills leftover
   rpicam-vid, ffmpeg feeders, camera_manager_wrapper and the
   wrapper-spawned modules.
3. Install the unit files:
   `sudo cp ~/scripts/service/{de_capture,de_camera,de_tracker,de_perceive}.service /etc/systemd/system/`,
   then `sudo systemctl daemon-reload`.
4. Deploy a de_capture binary built with libsystemd into
   `~/drone_engage/de_capture/de_capture` (versions before CA-0113 do
   not read the overlay or write `state.json`), with
   `de_capture.config.module.json` and any `.local` beside it.
5. `sudo systemctl enable --now de_capture.service`, then
   `sudo systemctl enable --now` each consumer in use
   (`de_camera.service`, `de_tracker.service`, `de_perceive.service`) —
   `Wants=`/`After=` order them after de_capture automatically.
6. Verify: `systemctl is-active`/`is-enabled` shows all units
   active+enabled, `pgrep -af 'rpicam-vid|ffmpeg|camera_manager_wrapper'`
   returns nothing, and `<socket_dir>/state.json` lists every
   configured camera and channel route.

Direct device input stays a development option: the `legacy:<mode>`
override, the `camera_manager_wrapper` unit files and the
`sh_camera_run_*` / `sh_camera_create_named_vc.sh` scripts still run the
`rpicam-vid` → `ffmpeg` → `v4l2loopback` chain after
`de_capture.service` is stopped — no release mode starts them.

- `sh_camera_run_rpi_camera.sh [postprocess_file]` — **LEGACY-GUARDED**
  feeder. Refuses while `de_capture.service` is active. Uses
  `--nopreview` to disable on-screen display and save GPU/CPU resources
  on headless operation. Optionally attaches a post-processing JSON
  (e.g., IMX500 MobileNet SSD).
- `sh_camera_create_named_vc.sh` — **LEGACY-GUARDED**. Loads
  `v4l2loopback` with 8 named virtual cameras (DE-CAM1, DE-CAM2, DE-TRK,
  DE-RPI, DE-THERMAL, DE-AI, DE-GIMBAL, test_stream). Refuses while
  `de_capture.service` is active.
- `sh_camera_list_virtual_videos.sh` — **CURRENT** read-only diagnostic.
  Lists virtual video nodes; it starts no process and loads no module.
- `sh_kill_all_camera_apps.sh` — **CURRENT** cleanup tool. Kills
  rpicam-vid, de_capture, de_tracker, de_ai_tracker, de_camera,
  framebus_to_v4l2, de_yolo_generic and ffmpeg processes. Its de_camera
  match is narrow and does not match `de_cameras.py`.
- `sh_camera_run_gimbal_camera.sh` — **LEGACY-GUARDED** Gimbal RTSP →
  ffmpeg → v4l2loopback. Refuses while `de_capture.service` is active.
- `sh_camera_run_test_stream.sh` — **LEGACY-GUARDED** ffmpeg `testsrc2`
  pattern → v4l2loopback virtual camera `test_stream` (synthetic test
  feed). Refuses while `de_capture.service` is active.
- `sh_camera_senxor_thermal_run_on_vc.sh` — **LEGACY-GUARDED** thermal
  pipeline. Refuses while `de_capture.service` is active.
- `sh_stream_from_camera.sh` — **LEGACY-GUARDED** libcamera/gstreamer
  debug feeder. Refuses while `de_capture.service` is active.

### Script inventory and status (CA-0132)

Statuses: **current** means safe and supported on a de_capture image
(unrelated helpers are current because they do not touch the camera
pipeline); **legacy-guarded** means the script is a legacy/debug tool
and refuses to run while `de_capture.service` is active; **retired**
means the script is archived under `not_used_but_useful/`.

| Script | Status | Role |
|---|---|---|
| `create_ap.sh` | current | hostapd/dnsmasq AP image helper; unrelated to the camera pipeline. |
| `de_cam_control.sh` | current | Camera-mode dispatcher; release modes use de_capture units. |
| `de_gpio_control.sh` | current | de_rpi_gpio action dispatcher. |
| `de_service_control.sh` | current | Core DroneEngage service dispatcher. |
| `de_snd_control.sh` | current | de_snd action dispatcher. |
| `de_telnet_control.sh` | current | de_telnet action dispatcher. |
| `disable_de_gpio.sh` | current | Disables and stops de_rpi_gpio. |
| `disable_de_snd.sh` | current | Disables and stops de_snd. |
| `disable_de_telnet.sh` | current | Disables and stops de_telnet. |
| `disable_droneengage_service.sh` | current | Disables and stops the core comm/mavlink/camera units; camera-mode cleanup stays with `stop_rpi_cam.sh`. |
| `enable_and_restart_de_gpio.sh` | current | Enables and starts de_rpi_gpio. |
| `enable_and_restart_de_snd.sh` | current | Enables and starts de_snd. |
| `enable_and_restart_de_telnet.sh` | current | Enables and starts de_telnet. |
| `enable_and_restart_rpi_cam.sh` | current | Selects a camera mode; release modes use de_capture and remove conflicting legacy units. |
| `enable_and_restart_services.sh` | current | Enables and starts core comm/mavlink/camera units; `de_camera.service` pulls de_capture through systemd. |
| `hlp_check_open_ports.sh` | current | Read-only network diagnostic helper. |
| `hlp_delete_file_instances.sh` | current | Destructive file cleanup helper; unrelated to the camera pipeline. |
| `hlp_reset_oem.sh` | current | OEM image reset orchestrator. |
| `isBullseye.sh` | current | Raspberry Pi OS codename check. |
| `restart_de_gpio.sh` | current | Restarts de_rpi_gpio. |
| `restart_de_snd.sh` | current | Restarts de_snd. |
| `restart_de_telnet.sh` | current | Restarts de_telnet. |
| `restart_droneengage_services.sh` | current | Restarts core comm/mavlink/camera units; camera-mode restart uses `restart_rpi_cam.sh`. |
| `restart_rpi_cam.sh` | current | Restarts the full selected camera mode, de_capture first. |
| `sh_camera_create_named_vc.sh` | legacy-guarded | Loads the eight legacy v4l2loopback nodes. |
| `sh_camera_list_virtual_videos.sh` | current | Read-only virtual-video diagnostic. |
| `sh_camera_run_gimbal_camera.sh` | legacy-guarded | Gimbal RTSP → ffmpeg → v4l2loopback feeder. |
| `sh_camera_run_rpi_camera.sh` | legacy-guarded | rpicam-vid → ffmpeg → v4l2loopback feeder. |
| `sh_camera_run_test_stream.sh` | legacy-guarded | ffmpeg test pattern → v4l2loopback feeder. |
| `sh_camera_senxor_thermal_run_on_vc.sh` | legacy-guarded | Thermal sensor → ffmpeg → v4l2loopback feeder. |
| `sh_clean_logs.sh` | current | Destructive OEM log/image cleanup; unrelated to the camera pipeline. |
| `sh_kill_all_camera_apps.sh` | current | Camera-process cleanup sweep; the narrow de_camera match excludes `de_cameras.py`. |
| `sh_reset_config_local_files.sh` | current | Removes module `.local` identity files. |
| `sh_start_simulators.sh` | current | Starts the Pi SITL simulator instances. |
| `sh_stop_simulators.sh` | current | Stops the Pi SITL simulator instances. |
| `sh_stream_from_camera.sh` | legacy-guarded | gstreamer/libcamera physical-camera debug feeder. |
| `sh_update_de_comm_config_in_sim.sh` | current | Copies identity fields into simulator de_comm configs. |
| `stop_de_gpio.sh` | current | Stops de_rpi_gpio without changing autostart. |
| `stop_de_snd.sh` | current | Stops de_snd without changing autostart. |
| `stop_de_telnet.sh` | current | Stops de_telnet without changing autostart. |
| `stop_droneengage_services.sh` | current | Stops core comm/mavlink/camera units; camera-mode stop uses `stop_rpi_cam_only.sh` or `stop_rpi_cam.sh`. |
| `stop_rpi_cam.sh` | current | Stops and disables every capture-path and legacy camera unit. |
| `stop_rpi_cam_only.sh` | current | Stops every capture-path and legacy camera unit without changing autostart. |
| `wifi_clean_all_non_ap.sh` | current | Deletes non-AP NetworkManager profiles. |
| `wifi_start_ap.sh` | current | Starts the NetworkManager AP mode. |
| `wifi_use_wlan.sh` | current | Switches NetworkManager from AP mode to a client network. |
| `not_used_but_useful/sh_camera_run_on_vc.sh` | retired | Old indexed rpicam-vid feeder, kept only as reference. |

### Kernel Note (IMX500)

Kernel `6.12.75+rpt-rpi-v8` broke the IMX500 camera via the
`bcm2835_unicam_legacy` driver (`stream on failed in subdev`). Pin to
kernel `6.12.34+rpt-rpi-v8` in `/boot/firmware/config.txt`:

```
[all]
kernel=vmlinuz-6.12.34+rpt-rpi-v8
initramfs initrd.img-6.12.34+rpt-rpi-v8 followkernel
```

And hold the kernel package: `sudo apt-mark hold raspberrypi-kernel`.

## OEM Image Preparation

- `hlp_reset_oem.sh` — Resets credentials to placeholders, starts AP
  mode, cleans WiFi profiles, runs `sh_clean_logs.sh`, deletes camera
  images and `.bak` files.
- `sh_clean_logs.sh` — Sanitizes image for distribution: clears journals,
  logs, history, temp files, apt cache, old kernels, SSH host keys,
  `~/.ssh/*`, `*.local` files, and config backups. **Destructive** — do
  not run on a production Pi. If run over SSH, it will kill the session
  at step 9 (SSH host key regeneration).
- `sh_reset_config_local_files.sh` — Deletes `*.local` instance identity
  files from `/home/pi/drone_engage/`.

## Service Control

### Core Services (de_communicator, de_mavlink, de_camera)

- `de_service_control.sh {enable|restart|stop|disable}` — Wrapper that
  dispatches collective DroneEngage service actions.
- `enable_and_restart_services.sh` — Enables and starts all DroneEngage
  systemd services (unmasks first).
- `disable_droneengage_service.sh` — Stops and disables all services.
- `restart_droneengage_services.sh` — Restarts all services.
- `stop_droneengage_services.sh` — Stops all services (autostart unchanged).

### RPI Camera (`de_camera_*`)

- `de_cam_control.sh {<camera_service>|restart|stop|disable}` — Wrapper
  that dispatches RPI camera actions. Modes:
  `de_camera_rpi_cam.service`, `de_camera_imx_ai.service`,
  `de_camera_tracker.service`, `de_camera_perceive.service`.
- `enable_and_restart_rpi_cam.sh [service]` — Enables and starts one
  camera mode. Every mode maps to a de_capture unit set —
  `de_camera_rpi_cam.service` → `de_capture` + `de_camera` (frame bus);
  `de_camera_tracker.service` → + `de_tracker`;
  `de_camera_perceive.service` and `de_camera_imx_ai.service` → +
  `de_tracker` + `de_perceive` (imx_ai differs only in config: the
  rpicam_vid backend in `de_capture.config.local` and `imx500_udp` in
  `de_perceive.config.local`). Conflicting units stop first:
  the de_capture units always (a running de_capture holds the physical
  camera); plus the wider `LEGACY_CAM_SERVICES` list for a release mode
  (teststream, gimbal, yolo and senxor need v4l2loopback, which the new
  path does not load); or only the `LEGACY_MODE_UNITS` list for a
  `legacy:` mode (the wrapper loads v4l2loopback, so the other units
  keep running, as the old script did). Prefix a mode or wrapper unit
  with `legacy:` to force the old pipeline — the ffmpeg test stream is
  reachable only as `legacy:de_camera_teststream.service`.
- `restart_rpi_cam.sh` — Restarts the full unit set of the selected
  camera mode (autostart unchanged). The enabled units select the mode;
  stopped units of the set are started again (e.g. `de_camera.service`
  after `stop_droneengage_services.sh`). Units restart in start order,
  `de_capture` first. When nothing is enabled, running units select the
  mode. `de_capture` is never left active while `de_camera` is inactive.
- `stop_rpi_cam_only.sh` — Stops all camera modes (autostart unchanged,
  resume on reboot).
- `stop_rpi_cam.sh` — Stops and disables all camera modes.

### Sound (`de_snd`)

- `de_snd_control.sh {enable|restart|stop|disable}` — Wrapper that
  dispatches de_snd actions.
- `enable_and_restart_de_snd.sh` — Enables and starts de_snd.
- `restart_de_snd.sh` — Restarts de_snd (autostart unchanged).
- `stop_de_snd.sh` — Stops de_snd (autostart unchanged, resume on reboot).
- `disable_de_snd.sh` — Stops and disables de_snd.

### GPIO (`de_rpi_gpio`)

- `de_gpio_control.sh {enable|restart|stop|disable}` — Wrapper that
  dispatches de_rpi_gpio actions.
- `enable_and_restart_de_gpio.sh` — Enables and starts de_rpi_gpio.
- `restart_de_gpio.sh` — Restarts de_rpi_gpio (autostart unchanged).
- `stop_de_gpio.sh` — Stops de_rpi_gpio (autostart unchanged, resume on
  reboot).
- `disable_de_gpio.sh` — Stops and disables de_rpi_gpio.

### Telnet (`de_telnet`)

- `de_telnet_control.sh {enable|restart|stop|disable}` — Wrapper that
  dispatches de_telnet actions. WARNING: de_telnet exposes a remote
  terminal on the DroneEngage bus — restrict access via `allowed_users`
  in the config file.
- `enable_and_restart_de_telnet.sh` — Enables and starts de_telnet.
- `restart_de_telnet.sh` — Restarts de_telnet (autostart unchanged).
- `stop_de_telnet.sh` — Stops de_telnet (autostart unchanged, resume on
  reboot).
- `disable_de_telnet.sh` — Stops and disables de_telnet.

### MAVLink Config Helper

- `de_mavlink_config_helper.py` — Python helper used by the Cockpit
  `de_plugin_mavlink_configurator` to read/write de_mavlink FCB
  connection and MAVLink ID settings.

### Cameras Page Helper (`de_cameras.py`)

Python helper the Cockpit `de_plugin_cameras` page calls through
`cockpit.spawn` with superuser. Python 3 standard library only.

- `de_cameras.py get` — Prints one JSON object: `cameras` (live from
  `<socket_dir>/state.json`, else the `camera.camera_list` block),
  `channels` (name, route, policy, consumers), `modules` (unit name,
  installed = unit file exists, enabled, active, channel, route),
  `video` (the camera keys de_camera streams, from
  `de_camera.config.cameras.json` or the module config), `vision`
  (`auto` when trk is `follow_stream`, else `fixed` plus the camera
  key), `land` (the fixed Precision Landing camera key),
  `perceive_channel` (the configured de_perceive channel),
  `perceive_channel_ok` (true only when de_perceive reads `trk`) and
  `legacy_active` (true when a `LEGACY_CAM_SERVICES` unit is active).
- `de_cameras.py apply '<json>' [--dry-run]` — Saves page edits:
  `{"video": ["<key>"], "vision": {"mode": "auto|fixed",
  "camera": "<key>"}, "land": "<key>", "modules": {"<name>":
  true|false}}`. Every part except `modules` is optional. `video`
  writes one fixed `stream_<key>` de_capture channel for each camera,
  drops `stream_<key>` channels that left the set, and writes the
  matching framebus `camera_list` in `de_camera.config.cameras.json`.
  `vision` writes only the shared `trk` channel: `auto` means
  `follow_stream` with no fixed route; `fixed` means policy `fixed`
  and the selected camera. `land` is always fixed. The helper never
  writes a separate de_perceive route. When de_perceive reads a channel
  other than `trk`, a vision change refuses with a clear message.
- The legacy apply form stays accepted for one release:
  `{"channels": {"<ch>": "<camera>|\"\"|follow_stream"}, "modules":
  {"<name>": true|false}}` (the get array forms are accepted too).
- Both overlay writes use temp + rename and keep one `.bak`. The
  commented `de_capture.config.module.json` and
  `de_camera.config.module.json` files are never written. `de_capture`
  restarts only when its overlay file changes; `de_camera` restarts
  only when its overlay file changes. Only units that changed get
  `enable --now` / `disable --now`. While a legacy unit is active,
  apply refuses and changes nothing. `--dry-run` prints the planned
  writes, restarts and unit changes and does nothing.
- Module → channel map: `de_camera` → `stream` for the legacy view,
  `de_tracker` → `trk` (a `follow_stream` policy shows as
  `same-as-video`), `de_precland` → `land`, `de_ir_camera` → `ir`,
  `de_perceive` → `trk` (the shared Tracker + AI source; the configured
  channel is reported only through `perceive_channel` /
  `perceive_channel_ok`).
- Camera keys are lowercased on the way in; a camera name or cam_id
  resolves to its key.

## Production Restore — droneengage.local de_capture Test (CA-0075)

droneengage.local production runs the legacy `de_camera_imx_ai.service`
pipeline. The CA-0075 hardware proof deploys release binaries of
`de_capture`, `de_camera` and `de_tracker` with the packaged framebus
configs, then selects `de_camera_tracker.service` mode — the test
temporarily replaces production binaries and configs. This section is
the way back. Stop rpi5's `de_*` services before powering production on
(identity clone), and run only inside a human-approved window.

### Before the test — record production state

- Versions: `bash ~/scripts/updates/sh_list_versions.sh` and
  `cat ~/drone_engage/.versions/*.version`.
- Enabled camera mode: `systemctl is-enabled de_camera_imx_ai.service
  de_camera_rpi_cam.service de_camera_tracker.service
  de_camera_teststream.service` (production:
  `de_camera_imx_ai.service` enabled, the rest disabled).
- Module dirs the test replaces — binaries AND configs:
  `cp -a ~/drone_engage/de_camera ~/drone_engage/de_camera.prod_backup`
  and the same for `de_tracking`. The dir backup is needed because the
  test puts the packaged framebus configs in place —
  `sh_deploy_modules.sh` restores the configs it saved at deploy time,
  so a re-deploy alone does not bring the production set back.
- JSON set: `bash ~/scripts/updates/sh_backup_configurations.sh`
  (keeps the 3 most recent under `~/drone_engage_config_backups/`).
  This also saves `de_mavlink.config.module.json` — the test points
  `fcb_connection_uri` at the desktop SITL.

### Restore

1. Stop every camera unit, autostart unchanged:
   `bash ~/scripts/stop_rpi_cam_only.sh`.
2. Put the production dirs back:
   `rm -rf ~/drone_engage/de_camera ~/drone_engage/de_tracking`,
   `mv ~/drone_engage/de_camera.prod_backup ~/drone_engage/de_camera`,
   `mv ~/drone_engage/de_tracking.prod_backup ~/drone_engage/de_tracking`,
   then write the recorded versions back into
   `~/drone_engage/.versions/de_camera.version` and
   `de_tracking.version`.
   No dir backup → `bash ~/scripts/updates/sh_deploy_modules.sh
   <prev_version> de_camera` (and `de_tracking`), then copy the
   production `*.config.module.json` and `*.local` files back over the
   packaged ones from `~/drone_engage_config_backups/<timestamp>/`.
3. Restore de_mavlink's production `fcb_connection_uri` if it was
   changed for the SITL test (config from the backup), then
   `sudo systemctl restart de_mavlink`.
4. Select the production camera mode:
   `bash ~/scripts/enable_and_restart_rpi_cam.sh
   legacy:de_camera_imx_ai.service` (the `legacy:` prefix forces the
   wrapper unit — CA-0084 maps the plain imx_ai mode to the de_capture
   unit set). The script disables and stops the de_capture units and
   the other wrapper modes, then enables and starts the imx_ai
   wrapper — rpicam-vid → ffmpeg → v4l2loopback → de_camera /
   de_tracker / de_perceive.
5. Optional exact-parity cleanup: remove the test-only install
   `~/drone_engage/de_capture`, `.versions/de_capture.version` and the
   `de_capture.service` / `de_tracker.service` unit files (if installed
   for the test), then `sudo systemctl daemon-reload`. Leaving them
   installed-but-disabled is safe — the next release image ships them.

### Verify the restore

- `systemctl is-active de_camera_imx_ai.service` → active;
  `is-enabled` → enabled. `de_capture.service`, `de_camera.service` and
  `de_tracker.service` → inactive and disabled (the wrapper spawns
  de_camera / de_tracker itself).
- `pgrep -af 'rpicam-vid|ffmpeg|camera_manager_wrapper'` shows the
  legacy pipeline; `lsmod | grep v4l2loopback` is loaded again.
- `bash ~/scripts/updates/sh_list_versions.sh` matches the recorded
  production versions.
- WebClient shows the production video; IMX500 obs messages flow on the
  bus; mode/arm commands reach the real FCB again.

## Simulators

- `sh_start_simulators.sh` — Starts SITL simulator instances.
- `sh_stop_simulators.sh` — Stops simulators.
- `sh_update_de_comm_config_in_sim.sh` — Updates de_comm config for sim.

## Conventions

- Scripts use `sudo nmcli` for all network operations (NetworkManager
  managed).
- WiFi connection names follow the pattern `Wifi_<SSID>_Conn`.
- The AP connection is always named `hotspot`.
- All scripts are POSIX-compatible bash; no bashisms beyond arrays.

## Test camera set (testcam)

`de_cameras.py testcam status|on|off` controls the v4l2loopback test camera:
`de_testcam_feed.service` (ffmpeg testsrc2 -> /dev/video99) plus
`de_testcam.conf` (modprobe.d entry creating video99 as TestVideo at boot).
de_capture needs a `testcam` camera entry (v4l2, device_path /dev/video99,
on_demand) with a `test` channel routed to it; de_camera needs a TestVideo
camera_list entry on frame_bus_channel test. The Cockpit Cameras page has
the Test Camera card that drives these commands.

The test camera (TestVideo) is always part of the de_capture camera list:
`de_cameras.py apply` refuses to remove it and puts it back on every
camera list write, and `testcam on` adds it back when an older edit took
it out. The Video cameras set (or "Send to de_camera" on the card)
attaches it to de_camera or not.

## CSI cameras (IMX500, Pi camera modules)

`de_cameras.py get` lists CSI cameras that no camera entry uses as
`csi_cameras`. The poll reads sysfs only (`/sys/bus/i2c/devices/*` with a
v4l-subdev and a sensor driver name; the devicetree path is the libcamera
id). Do not call `rpicam-hello --list-cameras` in a poll: it opens
libcamera and can stop a camera that streams. `apply` with
`{"add_cameras": [{"csi": "<id or model>"}]}` probes rpicam-hello once,
restores the module config entry for that camera when there is one, or
else writes a new `rpicam_vid` entry with `--camera N`.
