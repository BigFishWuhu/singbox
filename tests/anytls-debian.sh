#!/bin/sh
# Install from the live signed repository in a disposable Debian 13 container.
set -eu
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD/anytls-alpine.sh:/installer:ro" \
    "${ANYTLS_DEBIAN_IMAGE:-debian:13-slim}" sh -s <<'TEST'
set -eu
if ! command -v systemd-sysusers >/dev/null; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd
fi
ANYTLS_SOURCE_ONLY=yes . /installer
mkdir -p /run/systemd/system
require_platform
rmdir /run/systemd/system
install_packages
apt-cache policy sing-box | grep -Fm1 'https://deb.sagernet.org'
mkdir -p /run/systemd/system
test "$(sing_box_path)" = /usr/bin/sing-box
sing_box version | head -1

# Docker has no systemd manager. Validate the units, run their real binaries
# on loopback, and let systemctl create actual startup symlinks offline.
install_packages() { :; }
ipv6_listen_address() { echo '1: lo inet6 ::1/128 scope host'; }
systemctl() (
    case "$1" in
        daemon-reload) systemd-analyze verify /etc/systemd/system/anytls*.service; exit ;;
        enable|disable) command systemctl --root=/ "$@"; exit ;;
        is-active|--no-pager) kill -0 "$(cat "/tmp/$3.pid")"; exit ;;
    esac
    config="/etc/$2/config.json"
    unit="/etc/systemd/system/$2.service"
    pid="/tmp/$2.pid"
    case "$1" in
        stop|restart)
            kill "$(cat "$pid")"
            sleep 0.2
            [ "$1" = restart ] || exit 0 ;;
        start) ;;
        *) exit 1 ;;
    esac
    [ "$(jq '.inbounds[0].listen_port' "$config")" != 29999 ] || exit 1
    grep -Fxq "ExecStart=/usr/bin/sing-box run -c $config" "$unit"
    /usr/bin/sing-box run -c "$config" </dev/null >"/tmp/$2.log" 2>&1 &
    echo "$!" > "$pid"
)
for mode in $MODES; do
    echo "Testing $mode"
    select_node "$mode"
    case "$mode" in v4-*) host=127.0.0.1 ;; *) host=::1 ;; esac
    main install --mode "$mode" "$default_port" "$host" > /tmp/install.log
    test -L "/etc/systemd/system/multi-user.target.wants/$SERVICE_NAME.service"
    grep -Fq "journalctl -u $SERVICE_NAME.service" /tmp/install.log
    main status --mode "$mode"
    port_in_use "$default_port"
done
main restart --mode v6-v4
main set-port --mode v4-v4 28888 >/dev/null
port_in_use 28888
if (main set-port --mode v4-v4 29999 >/dev/null 2>&1); then exit 1; fi
sleep 1
port_in_use 28888
main show --mode v4-v4 | grep -q '@127.0.0.1:28888?'
echo 'Debian 13 AnyTLS installation, listeners, service files and rollback passed'
TEST
