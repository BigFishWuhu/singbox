#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
if [ "${1:-}" != --interactive ]; then
    test_dir=$(mktemp -d)
    trap 'rm -rf "$test_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    export test_dir
fi
export ANYTLS_CONFIG_DIR="$test_dir/config"
export ANYTLS_SERVICE_FILE="$test_dir/anytls"
export ANYTLS_LOG_FILE="$test_dir/anytls.log"
ANYTLS_SOURCE_ONLY=yes . ./anytls-alpine.sh

printf 'checksum test\n' > "$test_dir/checksum"
verify_sha256 "$test_dir/checksum" "$(sha256sum "$test_dir/checksum" | awk '{print $1}')"
if (verify_sha256 "$test_dir/checksum" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa >/dev/null 2>&1); then
    die '应拒绝 SHA256 不符的二进制'
fi
if (verify_sha256 "$test_dir/checksum" '' >/dev/null 2>&1); then
    die '应拒绝缺少 SHA256 的二进制'
fi

for port in 1 443 8443 65535; do
    validate_port "$port"
done
for port in '' 0 00 080 65536 99999999999999999999 -1 1.2 '443;id'; do
    if validate_port "$port"; then die "错误接受端口：$port"; fi
done
for host in :: ::1 2001:db8::1 2001:DB8:1:2:3:4:5:6; do
    validate_ipv6 "$host"
done
for host in '' amd.com 1.2.3.4 '[::1]' 2001:db8:::1 1:2:3:4:5:6:7 1:2:3:4:5:6:7:8:9 \
    12345::1 1::2::3 ::1%eth0 1:2:3:4::5:6:7:8 "$(printf '::1\ninvalid')"; do
    if validate_ipv6 "$host"; then die "错误接受 IPv6：$host"; fi
done

# Mock only host/package/service boundaries; use real jq, certificate generation,
# filesystem writes and the same generated OpenRC service as a real install.
require_root() { :; }
require_platform() { OS_FAMILY=alpine; INIT_FAMILY=openrc; :; }
require_ipv6() { [ "${ipv6_disabled:-no}" = no ] || die 'IPv6 已关闭'; }
install_packages() { :; }
port_in_use() { [ "$1" = 8444 ] || grep -Fqx "$1" "$test_dir/bin/"*.port 2>/dev/null; }
public_ip() {
    case "$1" in
        4) printf '198.51.100.42\n' ;;
        6) printf '2001:db8::1234\n' ;;
    esac
}
ipv6_listen_address() { printf '2: eth0    inet6 2001:db8::1234/64 scope global\n'; }
sing_box() { :; }
sing_box_path() { printf '/mock/sing-box\n'; }
mkdir -p "$test_dir/bin"
export PATH="$test_dir/bin:$PATH"
cat > "$test_dir/bin/rc-update" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$test_dir/bin/rc-service" <<'EOF'
#!/bin/sh
conf="$ANYTLS_CONFIG_DIR${1#anytls}/config.json"
state="$test_dir/bin/$1.port"
case "$2" in
    start|restart)
        port=$(jq -r '.inbounds[0].listen_port' "$conf")
        [ "${fail_new_port:-no}:$port" != yes:9444 ] && [ "${fail_new_port:-no}:$port" != yes:9451 ] || exit 1
        printf '%s\n' "$port" > "$state" ;;
    stop) rm -f "$state" ;;
    status) test -f "$state" ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$test_dir/bin/rc-update" "$test_dir/bin/rc-service"
sleep() { :; }

if [ "${1:-}" = --interactive ]; then
    main install
    exit
fi

if (main install 8444 >/dev/null 2>&1); then die '应拒绝占用的端口'; fi
[ ! -e "$CONFIG_DIR" ]
main install 8443 > "$test_dir/install-output"
jq -e '.inbounds[0] | .type == "anytls" and .listen == "2001:db8::1234" and .listen_port == 8443 and
    .tls.server_name == "amd.com" and (.users[0].password | test("^[a-f0-9]{48}$"))' "$CONFIG_FILE" >/dev/null
[ "$(stat -c %a "$CONFIG_DIR")" = 700 ]
[ "$(stat -c %a "$CONFIG_FILE")" = 600 ]
[ "$(stat -c %a "$CONFIG_DIR/server.key")" = 600 ]
openssl x509 -in "$CONFIG_DIR/server.crt" -noout -checkhost amd.com >/dev/null
openssl x509 -in "$CONFIG_DIR/server.crt" -noout -ext subjectAltName | grep -q 'DNS:amd.com'
grep -q 'supervisor="supervise-daemon"' "$SERVICE_FILE"
grep -Fq '@[2001:db8::1234]:8443?sni=amd.com&insecure=1#' "$test_dir/install-output"
sh -n "$SERVICE_FILE"

cp "$CONFIG_FILE" "$test_dir/original.json"
[ "$(installed_direct_mode "$CONFIG_DIR")" = v6-auto ]
if (main install 9443 >/dev/null 2>&1); then die '应保护已有配置'; fi
cmp "$test_dir/original.json" "$CONFIG_FILE"
set_port 9443 > "$test_dir/change-output"
[ "$(config_port)" = 9443 ]
[ "$(jq -r '.inbounds[0].users[0].password' "$CONFIG_FILE")" = \
  "$(jq -r '.inbounds[0].users[0].password' "$test_dir/original.json")" ]
export fail_new_port=yes
if (set_port 9444 >/dev/null 2>&1); then die '应报告重启失败'; fi
[ "$(config_port)" = 9443 ]
show_node ::1 > "$test_dir/show-output"
grep -Fq '@[::1]:9443?' "$test_dir/show-output"

for mode in v6-v4 v6-prefer6 v4-v4 v4-auto; do
    case "$mode" in
        v6-v4) port=9445; listen=2001:db8::1234; expected_host='[2001:db8::1234]' ;;
        v6-prefer6) port=9448; listen=2001:db8::1234; expected_host='[2001:db8::1234]' ;;
        v4-v4) port=9446; listen=0.0.0.0; expected_host=198.51.100.42; ipv6_disabled=yes ;;
        v4-auto) port=9447; listen=0.0.0.0; expected_host=198.51.100.42 ;;
    esac
    main install --mode "$mode" "$port" > "$test_dir/install-output"
    jq -e --arg listen "$listen" --arg mode "$mode" '
        .inbounds[0].listen == $listen and .route.final == "direct" and
        (if $mode == "v4-auto" then .route.rules == null and .dns == null
         elif $mode == "v6-prefer6" then
            .dns.servers == [{type:"local",tag:"system"}] and
            .route.default_domain_resolver == {server:"system",strategy:"prefer_ipv6"} and
            .route.rules == null and .outbounds[0].fallback_delay == "300ms"
         else .route.default_domain_resolver.strategy == "ipv4_only" and
            any(.route.rules[]; .ip_version == 6 and .action == "reject") end)
    ' "$BASE_CONFIG_DIR-$mode/config.json" >/dev/null
    [ "$(installed_direct_mode "$BASE_CONFIG_DIR-$mode")" = "$mode" ]
    grep -Fq "@$expected_host:$port?" "$test_dir/install-output"
done
# An existing prefer-IPv6 node may live at the unsuffixed path, as on hk.
(
    BASE_CONFIG_DIR="$test_dir/prefer6/config"
    BASE_SERVICE_FILE="$test_dir/prefer6/anytls"
    mkdir -p "$BASE_CONFIG_DIR"
    cp "$test_dir/config-v6-prefer6/config.json" "$BASE_CONFIG_DIR/config.json"
    select_node v6-prefer6
    [ "$SERVICE_NAME" = anytls ] && [ "$(config_port)" = 9448 ] || die '未识别旧路径的 IPv6 优先节点'
    select_node v6-auto
    [ "$SERVICE_NAME" = anytls-v6-auto ]
)
if (main show --mode v4-v4 2001:db8::1 >/dev/null 2>&1); then die 'IPv4 入站应拒绝 IPv6 导入地址'; fi
main show --mode v4-v4 203.0.113.255 > "$test_dir/show-output"
grep -Fq '@203.0.113.255:9446?' "$test_dir/show-output"
for host in 192.0.2.256 192.0.02.1 192.0.2 192.0.2.1.2; do
    if validate_ipv4 "$host"; then die "错误接受 IPv4：$host"; fi
done

if script --version 2>/dev/null | grep -Fq util-linux; then
    # Exercise the actual terminal menu. The package and OpenRC mocks stay in place.
    mkdir "$test_dir/batch"
    printf 'a\n\n18443\n\n18444\n\n18445\n\n18446\n\n\n\n' |
        env test_dir="$test_dir/batch" script -qefc 'sh tests/anytls-alpine.sh --interactive' /dev/null > "$test_dir/batch-output"
    [ "$(grep -c 'anytls://' "$test_dir/batch-output")" -eq 5 ]
    [ "$(cat "$test_dir/batch/bin/anytls.port")" = 18446 ]
    [ "$(cat "$test_dir/batch/bin/anytls-v6-prefer6.port")" = 8447 ]
    printf '5\n\n\n' | script -qefc 'sh tests/anytls-alpine.sh --interactive' /dev/null > "$test_dir/prefer6-output"
    grep -Fq '[x] 5.' "$test_dir/prefer6-output"
    grep -Fq '已跳过 IPv6 入站' "$test_dir/prefer6-output"
    cp "$BASE_CONFIG_DIR-v4-v4/config.json" "$test_dir/skip.json"
    cp "$BASE_CONFIG_DIR-v4-auto/config.json" "$test_dir/reinstall.json"
    cp "$BASE_CONFIG_DIR/config.json" "$test_dir/legacy.json"
    printf '1 2 4\n4\n\n\nr\n9450\n\n' |
        script -qefc 'sh tests/anytls-alpine.sh --interactive' /dev/null > "$test_dir/menu-output"
    grep -Fq '[x] 2.' "$test_dir/menu-output"
    cmp "$test_dir/skip.json" "$BASE_CONFIG_DIR-v4-v4/config.json"
    cmp "$test_dir/legacy.json" "$BASE_CONFIG_DIR/config.json"
    jq -e --slurpfile old "$test_dir/reinstall.json" '
        .inbounds[0].listen_port == 9450 and .inbounds[0].users == $old[0].inbounds[0].users
    ' "$BASE_CONFIG_DIR-v4-auto/config.json" >/dev/null
    cp "$BASE_CONFIG_DIR-v4-auto/config.json" "$test_dir/working.json"
    if printf '2\n\nr\n9444\n9451\n\n' |
        env fail_new_port=yes script -qefc 'sh tests/anytls-alpine.sh --interactive' /dev/null > "$test_dir/rollback-output"; then
        die '应在重装启动失败时返回错误'
    fi
    cmp "$test_dir/working.json" "$BASE_CONFIG_DIR-v4-auto/config.json"
    [ "$(cat "$test_dir/bin/anytls-v4-auto.port")" = 9450 ]

    # The separately deployed direct service used the relay's certificate files.
    legacy_dir="$test_dir/legacy-layout"
    mkdir -p "$legacy_dir/config" "$legacy_dir/config-direct" "$legacy_dir/bin"
    cp "$BASE_CONFIG_DIR/server.crt" "$BASE_CONFIG_DIR/server.key" "$legacy_dir/config/"
    cp "$BASE_SERVICE_FILE" "$legacy_dir/anytls-direct"
    jq --arg dir "$legacy_dir/config" '
        .inbounds[0].tls.certificate_path = ($dir + "/server.crt")
        | .inbounds[0].tls.key_path = ($dir + "/server.key")
        | .inbounds[0].listen_port = 9443
    ' "$BASE_CONFIG_DIR/config.json" > "$legacy_dir/config-direct/config.json"
    jq '.inbounds[0].listen_port = 8443 | .route.final = "sg"
        | .outbounds = [{type:"anytls",tag:"sg"}]' "$legacy_dir/config-direct/config.json" \
        > "$legacy_dir/config/config.json"
    cp "$legacy_dir/config/config.json" "$legacy_dir/relay.json"
    printf '9443\n' > "$legacy_dir/bin/anytls-direct.port"
    printf '4\n\nr\n\n\n' |
        env test_dir="$legacy_dir" script -qefc 'sh tests/anytls-alpine.sh --interactive' /dev/null > "$test_dir/direct-output"
    grep -Fq '已安装 TCP 9443' "$test_dir/direct-output"
    cmp "$legacy_dir/relay.json" "$legacy_dir/config/config.json"
    cmp "$legacy_dir/config/server.crt" "$legacy_dir/config-direct/server.crt"
    [ "$(cat "$legacy_dir/bin/anytls-direct.port")" = 9443 ]
fi

printf 'AnyTLS address families, certificate, configuration, menu and rollback checks passed\n'
