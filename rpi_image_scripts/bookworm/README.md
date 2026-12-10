# Raspberry Pi Bookworm Scripts (High-Level Summary)

This folder contains helper and management scripts for Raspberry Pi OS (Bookworm/Bullseye) to operate DroneEngage services, networking (AP/Client), cameras, simulators, and maintenance tasks.

## Subfolders

- **c_helpers/**
  C++ helper utilities. Contains `updateConfig` — a tool to update DroneEngage JSON config files with username, access code, and server settings. Includes file locking, backup creation, and disk space checks.

- **mesh/**
  Mesh network profile scripts. They configure a mother access point or a child Wi-Fi client for board use and for Studio network namespaces.

- **service/**
  Systemd service unit files for DroneEngage modules: `de_communicator.service`, `de_mavlink.service`, `de_camera.service`, `de_capture.service`, `de_tracker.service`, `de_perceive.service`, `de_camera_rpi_cam.service`, `de_camera_tracker.service`, `de_camera_imx_ai.service`, `de_camera_perceive.service`, `de_camera_teststream.service`, `de_gpio.service`, `de_pysenxor_stream.service`, and `check-and-run.service`. The `de_camera_*` units are the legacy `camera_manager_wrapper` pipeline — development/fallback only; the release camera modes run the `de_capture`/`de_camera`/`de_tracker`/`de_perceive` units.

- **updates/**
  Scripts for configuration backup and OTA updates. See `updates/README.md` for details.

- **wrapper/**
  Camera manager wrapper (C++) for orchestrating camera pipelines and tracking modules. See `wrapper/README.md` for details.

- **not_used_but_useful/**
  Archive of scripts not currently in use but potentially useful for reference.

## Service Management
- **enable_and_restart_services.sh**
  Enables and starts DroneEngage core services: `de_communicator.service`, `de_mavlink.service`.

- **disable_droneengage_service.sh**
  Disables and stops DroneEngage services: `de_communicator.service`, `de_mavlink.service`, `de_camera.service`.

- **restart_droneengage_services.sh**
  Restarts DroneEngage services: `de_communicator.service`, `de_mavlink.service`, `de_camera.service`.

- **stop_droneengage_services.sh**
  Stops `de_communicator.service` and `de_mavlink.service`.

- **enable_and_restart_rpi_cam.sh [service]**
  Enables and starts one camera mode. All release modes run through `de_capture` (the only deployment method): `de_camera_rpi_cam.service` → `de_capture` + `de_camera`, `de_camera_tracker.service` → + `de_tracker`, `de_camera_perceive.service` / `de_camera_imx_ai.service` → + `de_tracker` + `de_perceive`. Prefix with `legacy:` to force the old `camera_manager_wrapper` unit (development only).

- **stop_rpi_cam.sh**
  Stops and disables all camera modes.

## Networking (Wi‑Fi)
- **create_ap.sh**
  Sets up a classic AP using `hostapd` and `dnsmasq` with a static IP, DHCP range, domain redirection to AP IP, IPv4 forwarding, and persistent NAT via systemd. Prompts for SSID/password and reboots.

- **wifi_start_ap.sh**
  Creates a NetworkManager hotspot AP (SSID `DE_ADMIN`, WPA2) on `wlan0`, with shared IPv4 (192.169.9.1/24). Stops/disables `hostapd`/`dnsmasq` to avoid conflicts.

- **wifi_use_wlan.sh**
  Connects to a Wi‑Fi network as a client using NetworkManager (`nmcli`). Cleans up any existing hotspot profile, creates or reuses a connection for given SSID/password, brings it up, and prints status.

- **wifi_clean_all_non_ap.sh**
  Removes all NetworkManager connections except the hotspot AP (`hotspot`). Useful for cleaning up stale Wi-Fi profiles while preserving the access point configuration.

- **mesh/mesh_network.sh**
  Controls the mesh network profile. Use `apply` for a board systemd service. Use `foreground --netns <name>` for Studio network namespaces. Use `dry-run` to print the generated `hostapd`, `dnsmasq`, and `wpa_supplicant` configs without a system change. Package installation is a separate step:

  ```bash
  sudo ./mesh/mesh_network.sh install-packages
  ```

  A mother runs `hostapd` and `dnsmasq` on the explicit `--ap-if` interface. Every mother uses the same fixed gateway IP: `192.168.77.1/24`. The DHCP range is `192.168.77.50` to `192.168.77.150`. Add `--uplink-if <iface>` to enable forwarding and NAT through that interface.

  The mother SSID follows the pattern `DE_MESH_<MOTHER_NAME>`. The default `<MOTHER_NAME>` is the host name in upper case, with other characters replaced by `_`. For example, host `rpi5` uses `DE_MESH_RPI5`. Use `--ssid` only when a different mesh SSID is required.

  A child runs `wpa_supplicant` on the explicit `--client-if` interface. Give each possible mother SSID with a repeated `--mother-ssid` option. The first entry has the highest priority.

  The mother accepts both `WPA-PSK` and `WPA-PSK-SHA256`. This keeps the advertised RSN information aligned on Raspberry Pi Wi-Fi firmware while older clients can still use `WPA-PSK`.

  The WPA2 passphrase source is, in priority order: `--passphrase-file <file>`, `DE_MESH_PASSPHRASE_FILE`, `DE_MESH_PASSPHRASE`, then `/etc/de_mesh/passphrase`. The file must contain only the passphrase on its first line. `apply` copies it to `/etc/de_mesh/passphrase` with mode `0600`. Do not commit a real passphrase.

  Examples:

  ```bash
  ./mesh/mesh_network.sh dry-run mother --ap-if wlan0 --uplink-if eth0
  ./mesh/mesh_network.sh dry-run child --client-if wlan0 --mother-ssid DE_MESH_RPI5
  sudo ./mesh/mesh_network.sh apply mother --ap-if wlan0 --uplink-if eth0 --passphrase-file ./mesh.passphrase
  sudo ./mesh/mesh_network.sh apply child --client-if wlan0 --mother-ssid DE_MESH_RPI5 --passphrase-file ./mesh.passphrase
  sudo ./mesh/mesh_network.sh foreground mother --ap-if wlan0 --uplink-if veth0 --netns mother0 --passphrase-file ./mesh.passphrase
  sudo ./mesh/mesh_network.sh disable --interface wlan0
  ```

  `foreground` makes no `apt-get` or `systemctl` call. It configures only the interface inside the selected namespace, starts the daemons in the foreground, and removes its runtime addresses and NAT rules when it stops.

## Camera and Video

`de_capture` is the only deployment method for the camera pipeline: it owns the physical cameras and serves every consumer (`de_camera`, `de_tracker`, `de_perceive`) over the frame-bus sockets — no v4l2loopback or ffmpeg in any release camera mode. The scripts below are the legacy direct-device path, kept for development only.

- **sh_camera_create_named_vc.sh** *(development only)*
  Loads `v4l2loopback` to create multiple named virtual cameras with labels: `DE-CAM1`, `DE-CAM2`, `DE-TRK`, `DE-RPI`, `DE-THERMAL`.

- **sh_camera_run_rpi_camera.sh** *(development only)*
  Streams from Raspberry Pi camera using `rpicam-vid` and forwards via `ffmpeg` to the virtual camera labeled `DE-RPI`. Optionally accepts a rpicam post-process JSON.

- **sh_camera_senxor_thermal_run_on_vc.sh** *(development only)*
  Runs a thermal pipeline (`thermal_toolbox.py`) and pipes frames via `ffmpeg` to the virtual camera labeled `DE-THERMAL`.

- **sh_stream_from_camera.sh** *(development only)*
  Simple GStreamer pipeline from `libcamerasrc` to a v4l2 sink device (e.g., `/dev/video3`).

- **sh_kill_all_camera_apps.sh**
  Force-kills camera-related processes (`rpicam-vid`, `de_*tracker.so`, `de_camera`) and restores terminal settings.

## Simulators
- **sh_start_simulators.sh**
  Stops previous simulators, cleans logs/terrain, then starts two `de_comm` + two `de_mavlink` instances and two ArduPilot SITL `arducopter` instances. Detaches processes and prints a summary.

- **sh_stop_simulators.sh**
  Gracefully terminates any running `arducopter`, `de_comm`, and `de_ardupilot` processes with retries and verification.

## Configuration and Utilities
- **sh_update_de_comm_config_in_sim.sh**
  Reads `userName`, `accessCode`, and `auth_ip` from an input JSON (comments removed on-the-fly) and updates those fields in a target simulation config JSON (creates a `.bak` backup).

- **sh_reset_config_local_files.sh**
  Deletes all `*.local` files under `/home/pi/drone_engage/` (or a specified directory).

- **hlp_delete_file_instances.sh**
  Searches for all instances of a given filename across the filesystem and deletes them after user confirmation.

- **hlp_check_open_ports.sh**
  Displays open TCP/UDP ports by PID or by application name using `ss` and `lsof`.

- **hlp_reset_oem.sh**
  Runs config update tool with placeholder credentials for multiple module configs, starts AP (`wifi_start_ap.sh`), and performs log cleanup (`sh_clean_logs.sh`).

- **isBullseye.sh**
  Detects whether the OS is Raspberry Pi OS Bullseye or Bookworm by checking `/etc/os-release`.

## Maintenance
- **sh_clean_logs.sh**
  Aggressive cleanup for image sanitization: clears journals, app logs (including rotated), temp files, APT caches, old kernels (keeps current + one), user caches and sensitive configs (e.g., SSH keys), regenerates SSH host keys, clears crontabs, and removes select backup/local files under `/home/pi`. Prints disk usage after.

---

## Notes

- Many scripts require `sudo` and assume specific paths under `/home/pi`.
- The legacy camera scripts expect `v4l2loopback`, `ffmpeg`, and `rpicam-apps` to be installed (development path only — release modes use `de_capture`).
- Networking scripts may disrupt connectivity; run from console or be ready to reconnect.
- See subfolder READMEs for detailed documentation on `updates/`, `wrapper/`, and `c_helpers/`.
