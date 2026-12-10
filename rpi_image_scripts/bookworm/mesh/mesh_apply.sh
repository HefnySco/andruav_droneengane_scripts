#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$script_dir/mesh_common.sh"

install_dir="/usr/local/lib/de_mesh"
config_dir="/etc/de_mesh"

usage() {
    cat <<USAGE
Usage:
  $0 mother --ap-if IFACE [--uplink-if IFACE] [--ssid SSID] [options]
  $0 child --client-if IFACE --mother-ssid SSID [--mother-ssid SSID ...] [options]
  $0 disable --interface IFACE

Options:
  --passphrase-file FILE   Read the WPA2 passphrase from FILE
  --country CC             Two-letter regulatory country code (default: US)
  --channel N              Mother 2.4 GHz channel (default: 6)
  --dry-run                Print the generated configs and change nothing
  -h, --help               Show this help

Run this script as root for apply and disable.
USAGE
}

if [[ $# -lt 1 ]]; then
    usage
    exit 1
fi

role="$1"
shift

if [[ "$role" == "disable" ]]; then
    interface_name=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --interface)
                [[ $# -ge 2 ]] || mesh_fail "--interface needs a value"
                interface_name="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                mesh_fail "Unknown disable option: $1"
                ;;
        esac
    done
    [[ -n "$interface_name" ]] || mesh_fail "disable needs --interface"
    mesh_validate_interface "$interface_name"
    if [[ "$EUID" -ne 0 ]]; then
        mesh_fail "Run disable as root"
    fi

    log_info "Disable the mesh network services"
    systemctl disable --now de_mesh_mother.service de_mesh_child.service 2>/dev/null || true
    rm -f /etc/systemd/system/de_mesh_mother.service /etc/systemd/system/de_mesh_child.service
    rm -f "$config_dir/start-mother.sh" "$config_dir/start-child.sh" "$config_dir/passphrase"
    rmdir "$config_dir" 2>/dev/null || true
    systemctl daemon-reload
    rm -f /etc/NetworkManager/conf.d/99-de-mesh.conf
    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set "$interface_name" managed yes 2>/dev/null || true
    fi
    log_info "Mesh network services are disabled"
    exit 0
fi

ap_if=""
client_if=""
uplink_if=""
ssid=""
passphrase_file=""
country_code="US"
channel="6"
dry_run=0
mother_ssids=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ap-if)
            [[ $# -ge 2 ]] || mesh_fail "--ap-if needs a value"
            ap_if="$2"
            shift 2
            ;;
        --client-if)
            [[ $# -ge 2 ]] || mesh_fail "--client-if needs a value"
            client_if="$2"
            shift 2
            ;;
        --uplink-if)
            [[ $# -ge 2 ]] || mesh_fail "--uplink-if needs a value"
            uplink_if="$2"
            shift 2
            ;;
        --ssid)
            [[ $# -ge 2 ]] || mesh_fail "--ssid needs a value"
            ssid="$2"
            shift 2
            ;;
        --mother-ssid)
            [[ $# -ge 2 ]] || mesh_fail "--mother-ssid needs a value"
            mother_ssids+=("$2")
            shift 2
            ;;
        --passphrase-file)
            [[ $# -ge 2 ]] || mesh_fail "--passphrase-file needs a value"
            passphrase_file="$2"
            shift 2
            ;;
        --country)
            [[ $# -ge 2 ]] || mesh_fail "--country needs a value"
            country_code="$2"
            shift 2
            ;;
        --channel)
            [[ $# -ge 2 ]] || mesh_fail "--channel needs a value"
            channel="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            mesh_fail "Unknown option: $1"
            ;;
    esac
done

country_code=$(printf '%s' "$country_code" | tr '[:lower:]' '[:upper:]')
mesh_validate_country "$country_code"

if [[ "$role" == "mother" ]]; then
    [[ -n "$ap_if" ]] || mesh_fail "The mother role needs --ap-if"
    mesh_validate_interface "$ap_if"
    if [[ -n "$client_if" ]]; then
        mesh_fail "The mother role does not use --client-if"
    fi
    if [[ -n "$uplink_if" ]]; then
        mesh_validate_interface "$uplink_if"
        if [[ "$uplink_if" == "$ap_if" ]]; then
            mesh_fail "The uplink interface and the AP interface must differ"
        fi
    fi
    if [[ -z "$ssid" ]]; then
        ssid=$(mesh_default_ssid)
    fi
    mesh_validate_ssid "$ssid"
    mesh_validate_channel "$channel"
    mesh_interface="$ap_if"
elif [[ "$role" == "child" ]]; then
    [[ -n "$client_if" ]] || mesh_fail "The child role needs --client-if"
    mesh_validate_interface "$client_if"
    if [[ -n "$ap_if" || -n "$uplink_if" || -n "$ssid" ]]; then
        mesh_fail "The child role uses only --client-if and --mother-ssid"
    fi
    if [[ ${#mother_ssids[@]} -eq 0 ]]; then
        mesh_fail "The child role needs at least one --mother-ssid"
    fi
    for ssid in "${mother_ssids[@]}"; do
        mesh_validate_ssid "$ssid"
    done
    mesh_interface="$client_if"
else
    mesh_fail "The role must be mother, child or disable"
fi

if [[ "$dry_run" -eq 1 ]]; then
    if mesh_read_passphrase "$passphrase_file" >/dev/null 2>&1; then
        log_info "A passphrase source is available. The passphrase is redacted."
    else
        log_warn "No valid passphrase source is available. The dry run uses a placeholder."
    fi
    dry_run_passphrase="<redacted>"
    if [[ "$role" == "mother" ]]; then
        mesh_print_mother_configs "$ap_if" "$ssid" "$dry_run_passphrase" "$country_code" "$channel"
    else
        mesh_print_child_configs "$dry_run_passphrase" "$country_code" "${mother_ssids[@]}"
    fi
    exit 0
fi

if [[ "$EUID" -ne 0 ]]; then
    mesh_fail "Run this script as root"
fi

required_commands=(systemctl install ip ps)
if [[ "$role" == "mother" ]]; then
    required_commands+=(hostapd dnsmasq)
    if [[ -n "$uplink_if" ]]; then
        required_commands+=(sysctl iptables)
    fi
else
    required_commands+=(wpa_supplicant dhclient)
fi
for command_name in "${required_commands[@]}"; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        mesh_fail "Missing command: $command_name. Run mesh_install_packages.sh first."
    fi
done

if ! ip link show dev "$mesh_interface" >/dev/null 2>&1; then
    mesh_fail "Interface does not exist: $mesh_interface"
fi
if [[ "$role" == "mother" && -n "$uplink_if" ]]; then
    if ! ip link show dev "$uplink_if" >/dev/null 2>&1; then
        mesh_fail "Uplink interface does not exist: $uplink_if"
    fi
fi

passphrase=""
if ! passphrase=$(mesh_read_passphrase "$passphrase_file"); then
    mesh_fail "No passphrase source found. Use --passphrase-file, DE_MESH_PASSPHRASE_FILE or DE_MESH_PASSPHRASE."
fi

log_info "Install the mesh scripts"
install -d -m 0755 "$install_dir"
install -m 0755 "$script_dir/mesh_common.sh" "$install_dir/mesh_common.sh"
install -m 0755 "$script_dir/mesh_foreground.sh" "$install_dir/mesh_foreground.sh"
install -m 0755 "$script_dir/mesh_dhclient_script.sh" "$install_dir/mesh_dhclient_script.sh"

install -d -m 0700 "$config_dir"
printf '%s\n' "$passphrase" > "$config_dir/passphrase"
chmod 600 "$config_dir/passphrase"

launcher_args=()
if [[ "$role" == "mother" ]]; then
    launcher_args=(mother --ap-if "$ap_if" --ssid "$ssid" --country "$country_code" --channel "$channel")
    if [[ -n "$uplink_if" ]]; then
        launcher_args+=(--uplink-if "$uplink_if")
    fi
else
    launcher_args=(child --client-if "$client_if" --country "$country_code")
    for ssid in "${mother_ssids[@]}"; do
        launcher_args+=(--mother-ssid "$ssid")
    done
fi

launcher_file="$config_dir/start-$role.sh"
{
    echo '#!/usr/bin/env bash'
    printf 'exec %q' "$install_dir/mesh_foreground.sh"
    for launcher_arg in "${launcher_args[@]}"; do
        printf ' %q' "$launcher_arg"
    done
    printf '\n'
} > "$launcher_file"
chmod 700 "$launcher_file"

unit_file="/etc/systemd/system/de_mesh_$role.service"
cat > "$unit_file" <<UNIT
[Unit]
Description=DroneEngage mesh $role network
After=NetworkManager.service

[Service]
Type=simple
ExecStart=$launcher_file
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 "$unit_file"

if command -v nmcli >/dev/null 2>&1; then
    log_info "Mark $mesh_interface unmanaged in NetworkManager"
    install -d -m 0755 /etc/NetworkManager/conf.d
    cat > /etc/NetworkManager/conf.d/99-de-mesh.conf <<NMCONF
[keyfile]
unmanaged-devices=interface-name:$mesh_interface
NMCONF
    nmcli device disconnect "$mesh_interface" >/dev/null 2>&1 || true
    nmcli device set "$mesh_interface" managed no >/dev/null 2>&1 || true
fi

other_role="child"
if [[ "$role" == "child" ]]; then
    other_role="mother"
fi
systemctl disable --now "de_mesh_${other_role}.service" 2>/dev/null || true
systemctl disable --now hostapd.service dnsmasq.service 2>/dev/null || true
systemctl daemon-reload
systemctl enable --now "de_mesh_${role}.service"

log_info "Mesh $role service is active: de_mesh_${role}.service"
