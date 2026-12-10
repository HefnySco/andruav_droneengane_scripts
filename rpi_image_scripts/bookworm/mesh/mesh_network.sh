#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

usage() {
    cat <<USAGE
Usage:
  $0 dry-run mother|child [role options]
  $0 foreground mother|child [role options] [--netns NAME]
  $0 apply mother|child [role options]
  $0 disable --interface IFACE
  $0 install-packages

Mother options:
  --ap-if IFACE [--uplink-if IFACE] [--ssid SSID] [--country CC] [--channel N]

Child options:
  --client-if IFACE --mother-ssid SSID [--mother-ssid SSID ...] [--country CC]

Shared passphrase options:
  --passphrase-file FILE, DE_MESH_PASSPHRASE_FILE or DE_MESH_PASSPHRASE
USAGE
}

if [[ $# -lt 1 ]]; then
    usage
    exit 1
fi

mode="$1"
shift

case "$mode" in
    dry-run)
        exec "$script_dir/mesh_foreground.sh" "$@" --dry-run
        ;;
    foreground)
        exec "$script_dir/mesh_foreground.sh" "$@"
        ;;
    apply)
        exec "$script_dir/mesh_apply.sh" "$@"
        ;;
    disable)
        exec "$script_dir/mesh_apply.sh" disable "$@"
        ;;
    install-packages)
        exec "$script_dir/mesh_install_packages.sh" "$@"
        ;;
    -h|--help)
        usage
        ;;
    *)
        echo "Unknown mode: $mode" >&2
        usage >&2
        exit 1
        ;;
esac
