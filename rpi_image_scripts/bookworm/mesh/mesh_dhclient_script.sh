#!/usr/bin/env bash
set -u

mesh_mask_to_prefix() {
    local mask="$1"
    local first_octet second_octet third_octet fourth_octet
    local octet
    local prefix=0
    IFS=. read -r first_octet second_octet third_octet fourth_octet <<< "$mask"
    for octet in "$first_octet" "$second_octet" "$third_octet" "$fourth_octet"; do
        case "$octet" in
            255) prefix=$((prefix + 8)) ;;
            254) prefix=$((prefix + 7)) ;;
            252) prefix=$((prefix + 6)) ;;
            248) prefix=$((prefix + 5)) ;;
            240) prefix=$((prefix + 4)) ;;
            224) prefix=$((prefix + 3)) ;;
            192) prefix=$((prefix + 2)) ;;
            128) prefix=$((prefix + 1)) ;;
            0) ;;
            *) exit 1 ;;
        esac
    done
    printf '%s' "$prefix"
}

if [[ -z "${interface:-}" ]]; then
    exit 0
fi

case "${reason:-}" in
    PREINIT)
        ip link set dev "$interface" up
        ;;
    BOUND|REBOOT|RENEW|REBIND)
        if [[ -z "${new_ip_address:-}" || -z "${new_subnet_mask:-}" ]]; then
            exit 1
        fi
        prefix=$(mesh_mask_to_prefix "$new_subnet_mask") || exit 1
        ip link set dev "$interface" up
        ip addr flush dev "$interface"
        ip addr add "$new_ip_address/$prefix" dev "$interface"
        if [[ -n "${new_routers:-}" ]]; then
            read -r mesh_router _ <<< "$new_routers"
            ip route replace default via "$mesh_router" dev "$interface" metric 200
        fi
        ;;
    EXPIRE|FAIL|RELEASE|STOP)
        ip route del default dev "$interface" 2>/dev/null || true
        ip addr flush dev "$interface" 2>/dev/null || true
        ;;
esac

exit 0
