#!/usr/bin/env bash

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

MESH_GATEWAY_IP="192.168.77.1"
export MESH_NETWORK_PREFIX="24"
MESH_DHCP_START="192.168.77.50"
MESH_DHCP_END="192.168.77.150"
MESH_NETMASK="255.255.255.0"
MESH_SSID_PREFIX="DE_MESH_"
MESH_DEFAULT_PASSPHRASE_FILE="/etc/de_mesh/passphrase"

mesh_fail() {
    log_error "$1"
    exit 1
}

mesh_validate_interface() {
    local interface_name="$1"
    if [[ ! "$interface_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]]; then
        mesh_fail "Invalid interface name: $interface_name"
    fi
    if [[ "$interface_name" == "lo" ]]; then
        mesh_fail "The loopback interface is not valid for the mesh"
    fi
}

mesh_validate_netns() {
    local namespace_name="$1"
    if [[ ! "$namespace_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]]; then
        mesh_fail "Invalid network namespace name: $namespace_name"
    fi
}

mesh_validate_ssid() {
    local ssid="$1"
    if [[ -z "$ssid" || ${#ssid} -gt 32 ]]; then
        mesh_fail "The SSID must have 1 to 32 characters"
    fi
}

mesh_validate_passphrase() {
    local passphrase="$1"
    if [[ ${#passphrase} -lt 8 || ${#passphrase} -gt 63 ]]; then
        mesh_fail "The WPA2 passphrase must have 8 to 63 characters"
    fi
}

mesh_validate_country() {
    local country_code="$1"
    if [[ ! "$country_code" =~ ^[A-Za-z]{2}$ ]]; then
        mesh_fail "The country code must have two letters"
    fi
}

mesh_validate_channel() {
    local channel="$1"
    if [[ ! "$channel" =~ ^[0-9]+$ || "$channel" -lt 1 || "$channel" -gt 14 ]]; then
        mesh_fail "The 2.4 GHz channel must be a number from 1 to 14"
    fi
}

mesh_default_ssid() {
    local host_part
    host_part=$(hostname | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g' | tr -d '\n')
    printf '%s%s' "$MESH_SSID_PREFIX" "$host_part"
}

mesh_escape_config_string() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

mesh_read_passphrase() {
    local passphrase_file="${1:-}"
    local passphrase=""
    if [[ -n "$passphrase_file" ]]; then
        if [[ ! -r "$passphrase_file" ]]; then
            mesh_fail "Cannot read the passphrase file: $passphrase_file"
        fi
        IFS= read -r passphrase < "$passphrase_file" || true
    elif [[ -n "${DE_MESH_PASSPHRASE_FILE:-}" ]]; then
        if [[ ! -r "$DE_MESH_PASSPHRASE_FILE" ]]; then
            mesh_fail "Cannot read the passphrase file: $DE_MESH_PASSPHRASE_FILE"
        fi
        IFS= read -r passphrase < "$DE_MESH_PASSPHRASE_FILE" || true
    elif [[ -n "${DE_MESH_PASSPHRASE:-}" ]]; then
        passphrase="$DE_MESH_PASSPHRASE"
    elif [[ -r "$MESH_DEFAULT_PASSPHRASE_FILE" ]]; then
        IFS= read -r passphrase < "$MESH_DEFAULT_PASSPHRASE_FILE" || true
    fi
    if [[ -z "$passphrase" ]]; then
        return 1
    fi
    mesh_validate_passphrase "$passphrase"
    printf '%s' "$passphrase"
}

mesh_render_hostapd_config() {
    local interface_name="$1"
    local ssid="$2"
    local passphrase="$3"
    local country_code="$4"
    local channel="$5"
    cat <<CONFIG
interface=$interface_name
driver=nl80211
ssid=$ssid
country_code=$country_code
hw_mode=g
channel=$channel
macaddr_acl=0
auth_algs=1
ignore_broadcast_ssid=0
wpa=2
wpa_passphrase=$passphrase
wpa_key_mgmt=WPA-PSK WPA-PSK-SHA256
rsn_pairwise=CCMP
CONFIG
}

mesh_render_dnsmasq_config() {
    local interface_name="$1"
    cat <<CONFIG
port=0
interface=$interface_name
bind-interfaces
dhcp-authoritative
dhcp-range=$MESH_DHCP_START,$MESH_DHCP_END,$MESH_NETMASK,12h
dhcp-option=3,$MESH_GATEWAY_IP
dhcp-option=6,$MESH_GATEWAY_IP
log-dhcp
CONFIG
}

mesh_render_wpa_supplicant_config() {
    local passphrase="$1"
    local country_code="$2"
    shift 2
    local escaped_passphrase
    local priority=100
    local ssid
    local escaped_ssid
    escaped_passphrase=$(mesh_escape_config_string "$passphrase")
    printf 'country=%s\n' "$country_code"
    for ssid in "$@"; do
        escaped_ssid=$(mesh_escape_config_string "$ssid")
        cat <<CONFIG

network={
    ssid="$escaped_ssid"
    psk="$escaped_passphrase"
    key_mgmt=WPA-PSK
    priority=$priority
}
CONFIG
        priority=$((priority - 1))
    done
}

mesh_print_mother_configs() {
    local interface_name="$1"
    local ssid="$2"
    local passphrase="$3"
    local country_code="$4"
    local channel="$5"
    echo "=== hostapd config ==="
    mesh_render_hostapd_config "$interface_name" "$ssid" "$passphrase" "$country_code" "$channel"
    echo "=== dnsmasq config ==="
    mesh_render_dnsmasq_config "$interface_name"
}

mesh_print_child_configs() {
    local passphrase="$1"
    local country_code="$2"
    shift 2
    echo "=== wpa_supplicant config ==="
    mesh_render_wpa_supplicant_config "$passphrase" "$country_code" "$@"
}
