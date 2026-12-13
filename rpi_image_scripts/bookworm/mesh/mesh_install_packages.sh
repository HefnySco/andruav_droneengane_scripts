#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
source "$script_dir/mesh_common.sh"

if [[ "$EUID" -ne 0 ]]; then
    mesh_fail "Run this script as root"
fi

log_info "Install the mesh network packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y hostapd dnsmasq wpasupplicant isc-dhcp-client iproute2 iptables procps
log_info "Mesh network packages are installed"
