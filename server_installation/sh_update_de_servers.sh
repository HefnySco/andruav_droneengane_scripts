#!/bin/bash
# sh_update_de_servers.sh - rebuild and restart the DroneEngage Rust
# servers on the airgapped server Pi. Run as root (sudo bash ...).
#
# The running stack is /opt/droneengage (systemd, user droneengage):
#   authenticator/andruavauth        -> de_auth.service
#   comm_server/andruavmainserver    -> de_comm.service   (built from
#                                                        droneengage_server_plugins)
#   storage_server/de_storage_server -> de_storage.service
#   udp_proxy/droneengage-udp-proxy  -> de_udp_relay.service
#
# The sources live in /opt/droneengage/src as vendored checkouts: airgap
# has no GitHub access, so new code arrives by rsync into src before this
# script runs. The cargo/rustup toolchain belongs to user pi and /home/pi
# is 700, so the build runs here as root with pi's toolchain env, then
# src ownership goes back to droneengage. server.config(.local), ssl_local
# and data dirs are never touched.
#
# Usage: sudo bash ~/scripts/sh_update_de_servers.sh [version]

set -e

VERSION="${1:-dev}"

RED='\033[1;31m'
GREEN='\033[1;32m'
BLUE='\033[1;34m'
NC='\033[0m'

export RUSTUP_HOME=/home/pi/.rustup
export CARGO_HOME=/home/pi/.cargo
export PATH=/home/pi/.cargo/bin:/usr/local/bin:/usr/bin:/bin

echo -e "${BLUE}installing server release ${VERSION} from /opt/droneengage/src${NC}"

# src repo | binary | deployed service dir
ROWS="droneengage_authenticator|andruavauth|authenticator
droneengage_server_plugins|andruavmainserver|comm_server
droneengage_storage_server|de_storage_server|storage_server
droneengage_udp_proxy|droneengage-udp-proxy|udp_proxy"

while IFS='|' read -r src bin dir; do
    [ -n "$src" ] || continue
    echo -e "${GREEN}$bin: cargo build --release --offline in $src${NC}"
    (cd "/opt/droneengage/src/$src" && cargo build --release --offline)
    install -m 755 -o droneengage -g droneengage \
        "/opt/droneengage/src/$src/target/release/$bin" \
        "/opt/droneengage/$dir/$bin"
    install -m 755 -o droneengage -g droneengage \
        "/opt/droneengage/src/$src/target/release/$bin" \
        -t "/opt/droneengage/bin"
done <<< "$ROWS"

# the build ran as root inside droneengage-owned target dirs - restore
chown -R droneengage:droneengage /opt/droneengage/src

echo -e "${BLUE}restarting services${NC}"
systemctl restart de_auth de_comm de_storage de_udp_relay
systemctl is-active de_auth de_comm de_storage de_udp_relay
echo -e "${GREEN}server release ${VERSION} installed${NC}"
