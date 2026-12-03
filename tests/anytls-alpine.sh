#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
trap 'exit 1' HUP INT TERM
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
require_alpine() { :; }
require_ipv6() { [ "${ipv6_disabled:-no}" = no ] || die 'IPv6 已关闭'; }
install_packages() { :; }
port_in_use() { [ "$1" = 8444 ]; }
public_ip() {
    case "$1" in
        4) printf '198.51.100.42\n' ;;
        6) printf '2001:db8::1234\n' ;;
    esac
}
ipv6_listen_address() { printf '2: eth0    inet6 2001:db8::1234/64 scope global\n'; }
sing_box() { :; }
sing_box_path() { printf '/mock/sing-box\n'; }
mkdir "$test_dir/bin"
export PATH="$test_dir/bin:$PATH"
cat > "$test_dir/bin/rc-update" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$test_dir/bin/rc-service" <<'EOF'
#!/bin/sh
if [ "${fail_new_port:-no}" = yes ] &&
    [ "$(jq -r '.inbounds[0].listen_port' "$ANYTLS_CONFIG_DIR/config.json")" = 9444 ]; then
    exit 1
fi
exit 0
EOF
chmod +x "$test_dir/bin/rc-update" "$test_dir/bin/rc-service"
sleep() { :; }

if (install_node 8444 >/dev/null 2>&1); then die '应拒绝占用的端口'; fi
[ ! -e "$CONFIG_DIR" ]
install_node 8443 > "$test_dir/install-output"
jq -e '.inbounds[0] | .type == "anytls" and .listen == "::" and .listen_port == 8443 and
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
if (install_node 9443 >/dev/null 2>&1); then die '应保护已有配置'; fi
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

for mode in v6-v4 v4-v4; do
    CONFIG_DIR="$test_dir/$mode"
    CONFIG_FILE="$CONFIG_DIR/config.json"
    SERVICE_FILE="$test_dir/$mode.init"
    case "$mode" in
        v6-v4) listen=2001:db8::1234; expected_uri='@[2001:db8::1234]:9443?' ;;
        v4-v4) listen=0.0.0.0; expected_uri='@198.51.100.42:9443?'; ipv6_disabled=yes ;;
    esac
    expected_listen=$listen
    main install --mode "$mode" 9443 > "$test_dir/install-output"
    jq -e --arg listen "$expected_listen" '.inbounds[0].listen == $listen and
        .route.default_domain_resolver.strategy == "ipv4_only" and
        any(.route.rules[]; .ip_version == 6 and .action == "reject")' "$CONFIG_FILE" >/dev/null
    grep -Fq "$expected_uri" "$test_dir/install-output"
done
if (main show 2001:db8::1 >/dev/null 2>&1); then die 'IPv4 入站应拒绝 IPv6 导入地址'; fi
main show 203.0.113.255 > "$test_dir/show-output"
grep -Fq '@203.0.113.255:9443?' "$test_dir/show-output"
for host in 192.0.2.256 192.0.02.1 192.0.2 192.0.2.1.2; do
    if validate_ipv4 "$host"; then die "错误接受 IPv4：$host"; fi
done

printf 'AnyTLS validation, address families, certificate, configuration and rollback checks passed\n'
