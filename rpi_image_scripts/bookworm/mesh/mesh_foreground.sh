#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$script_dir/mesh_common.sh"

usage() {
    cat <<USAGE
Usage:
  $0 mother --ap-if IFACE [--uplink-if IFACE] [--ssid SSID] [options]
  $0 child --client-if IFACE --mother-ssid SSID [--mother-ssid SSID ...] [options]

Options:
  --netns NAME             Run inside the named network namespace
  --passphrase-file FILE   Read the WPA2 passphrase from FILE
  --country CC             Two-letter regulatory country code (default: US)
  --channel N              Mother 2.4 GHz channel (default: 6)
  --dry-run                Print the generated configs and change nothing
  -h, --help               Show this help
USAGE
}

if [[ $# -lt 1 ]]; then
    usage
    exit 1
fi

role="$1"
shift

ap_if=""
client_if=""
uplink_if=""
ssid=""
netns=""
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
        --netns)
            [[ $# -ge 2 ]] || mesh_fail "--netns needs a value"
            netns="$2"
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
if [[ -n "$netns" ]]; then
    mesh_validate_netns "$netns"
fi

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
else
    mesh_fail "The role must be mother or child"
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
    mesh_fail "Run this script as root. Use mesh_apply.sh for a board service."
fi

passphrase=""
if ! passphrase=$(mesh_read_passphrase "$passphrase_file"); then
    mesh_fail "No passphrase source found. Use --passphrase-file, DE_MESH_PASSPHRASE_FILE, DE_MESH_PASSPHRASE or /etc/de_mesh/passphrase."
fi

required_commands=(ip ps)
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

run_in_ns() {
    if [[ -n "$netns" ]]; then
        ip netns exec "$netns" "$@"
    else
        "$@"
    fi
}

if [[ -n "$netns" ]]; then
    if ! ip netns exec "$netns" true 2>/dev/null; then
        mesh_fail "Network namespace does not exist or is not usable: $netns"
    fi
fi

mesh_interface="$ap_if"
if [[ "$role" == "child" ]]; then
    mesh_interface="$client_if"
fi
if ! run_in_ns ip link show dev "$mesh_interface" >/dev/null 2>&1; then
    if [[ -n "$netns" ]]; then
        mesh_fail "Interface $mesh_interface is not inside namespace $netns"
    fi
    mesh_fail "Interface does not exist: $mesh_interface"
fi
if [[ "$role" == "mother" && -n "$uplink_if" ]]; then
    if ! run_in_ns ip link show dev "$uplink_if" >/dev/null 2>&1; then
        mesh_fail "Uplink interface does not exist in the selected namespace: $uplink_if"
    fi
fi

runtime_dir=$(mktemp -d "/tmp/de_mesh.${role}.XXXXXX")
chmod 700 "$runtime_dir"

process_pids=()
process_names=()
network_configured=0
nat_postrouting_added=0
nat_forward_out_added=0
nat_forward_in_added=0

cleanup() {
    local exit_status=$?
    local index
    trap - EXIT INT TERM
    for index in "${!process_pids[@]}"; do
        kill "${process_pids[$index]}" 2>/dev/null || true
    done
    for index in "${!process_pids[@]}"; do
        wait "${process_pids[$index]}" 2>/dev/null || true
    done
    if [[ "$nat_forward_in_added" -eq 1 ]]; then
        run_in_ns iptables -D FORWARD -i "$uplink_if" -o "$ap_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    fi
    if [[ "$nat_forward_out_added" -eq 1 ]]; then
        run_in_ns iptables -D FORWARD -i "$ap_if" -o "$uplink_if" -j ACCEPT 2>/dev/null || true
    fi
    if [[ "$nat_postrouting_added" -eq 1 ]]; then
        run_in_ns iptables -t nat -D POSTROUTING -o "$uplink_if" -j MASQUERADE 2>/dev/null || true
    fi
    if [[ "$network_configured" -eq 1 ]]; then
        if [[ "$role" == "mother" ]]; then
            run_in_ns ip addr del "$MESH_GATEWAY_IP/$MESH_NETWORK_PREFIX" dev "$ap_if" 2>/dev/null || true
        else
            run_in_ns ip addr flush dev "$client_if" 2>/dev/null || true
        fi
    fi
    rm -f "$runtime_dir/hostapd.conf" "$runtime_dir/dnsmasq.conf" "$runtime_dir/wpa_supplicant.conf" "$runtime_dir/dhclient.leases" "$runtime_dir/dhclient.pid"
    rmdir "$runtime_dir" 2>/dev/null || true
    exit "$exit_status"
}

start_process() {
    local process_name="$1"
    shift
    run_in_ns "$@" &
    process_pids+=("$!")
    process_names+=("$process_name")
}

processes_are_running() {
    local index
    local state
    for index in "${!process_pids[@]}"; do
        state=$(ps -o stat= -p "${process_pids[$index]}" 2>/dev/null || true)
        if [[ -z "$state" || "$state" == Z* ]]; then
            log_error "Process stopped: ${process_names[$index]}"
            return 1
        fi
    done
    return 0
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "$role" == "mother" ]]; then
    mesh_render_hostapd_config "$ap_if" "$ssid" "$passphrase" "$country_code" "$channel" > "$runtime_dir/hostapd.conf"
    mesh_render_dnsmasq_config "$ap_if" > "$runtime_dir/dnsmasq.conf"
    chmod 600 "$runtime_dir/hostapd.conf" "$runtime_dir/dnsmasq.conf"

    log_info "Configure $ap_if as a mesh mother access point"
    run_in_ns ip link set dev "$ap_if" up
    run_in_ns ip addr flush dev "$ap_if"
    run_in_ns ip addr add "$MESH_GATEWAY_IP/$MESH_NETWORK_PREFIX" dev "$ap_if"
    network_configured=1

    if [[ -n "$uplink_if" ]]; then
        log_info "Enable uplink forwarding through $uplink_if"
        run_in_ns sysctl -q -w net.ipv4.ip_forward=1
        if ! run_in_ns iptables -t nat -C POSTROUTING -o "$uplink_if" -j MASQUERADE 2>/dev/null; then
            run_in_ns iptables -t nat -A POSTROUTING -o "$uplink_if" -j MASQUERADE
            nat_postrouting_added=1
        fi
        if ! run_in_ns iptables -C FORWARD -i "$ap_if" -o "$uplink_if" -j ACCEPT 2>/dev/null; then
            run_in_ns iptables -A FORWARD -i "$ap_if" -o "$uplink_if" -j ACCEPT
            nat_forward_out_added=1
        fi
        if ! run_in_ns iptables -C FORWARD -i "$uplink_if" -o "$ap_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; then
            run_in_ns iptables -A FORWARD -i "$uplink_if" -o "$ap_if" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
            nat_forward_in_added=1
        fi
    fi

    start_process hostapd hostapd "$runtime_dir/hostapd.conf"
    sleep 1
    processes_are_running
    start_process dnsmasq dnsmasq --conf-file="$runtime_dir/dnsmasq.conf" --keep-in-foreground
    sleep 1
    processes_are_running
else
    mesh_render_wpa_supplicant_config "$passphrase" "$country_code" "${mother_ssids[@]}" > "$runtime_dir/wpa_supplicant.conf"
    chmod 600 "$runtime_dir/wpa_supplicant.conf"
    dhclient_script="$script_dir/mesh_dhclient_script.sh"
    if [[ ! -x "$dhclient_script" ]]; then
        mesh_fail "Missing DHCP client script: $dhclient_script"
    fi

    log_info "Configure $client_if as a mesh child client"
    run_in_ns ip link set dev "$client_if" up
    run_in_ns ip addr flush dev "$client_if"
    network_configured=1

    start_process wpa_supplicant wpa_supplicant -D nl80211 -i "$client_if" -c "$runtime_dir/wpa_supplicant.conf"
    sleep 1
    processes_are_running
    start_process dhclient dhclient -d -v -pf "$runtime_dir/dhclient.pid" -lf "$runtime_dir/dhclient.leases" -sf "$dhclient_script" "$client_if"
    sleep 1
    processes_are_running
fi

if [[ -n "$netns" ]]; then
    log_info "Mesh $role is running in namespace $netns"
else
    log_info "Mesh $role is running in the current network namespace"
fi

while true; do
    processes_are_running
    sleep 1
done
