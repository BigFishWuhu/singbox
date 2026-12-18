#!/bin/sh
set -eu

# Alpine/Debian AnyTLS server with selectable address families.
BASE_CONFIG_DIR="${ANYTLS_CONFIG_DIR:-/etc/anytls}"
BASE_SERVICE_FILE="${ANYTLS_SERVICE_FILE:-}"
BASE_LOG_FILE="${ANYTLS_LOG_FILE:-/var/log/anytls.log}"
CONFIG_DIR="$BASE_CONFIG_DIR"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="$BASE_SERVICE_FILE"
LOG_FILE="$BASE_LOG_FILE"
SERVICE_NAME=anytls
MODES='v4-v4 v4-auto v6-v4 v6-auto v6-prefer6'
SNI=amd.com
BINARY_FILE="${ANYTLS_BINARY_FILE:-/usr/local/libexec/anytls/sing-box}"
OS_FAMILY=
INIT_FAMILY=

info() { printf '[INFO] %s\n' "$*"; }
die() { printf '[错误] %s\n' "$*" >&2; exit 1; }
require_root() { [ "$(id -u)" -eq 0 ] || die '请以 root 运行'; }

usage() {
    cat <<'EOF'
Alpine/Debian AnyTLS 节点脚本（sing-box >= 1.12）

用法：
  sh anytls-alpine.sh install
  sh anytls-alpine.sh install [--mode 模式] <端口> [公网IP]
  sh anytls-alpine.sh show [--mode 模式] [公网IP]
  sh anytls-alpine.sh set-port [--mode 模式] <端口>
  sh anytls-alpine.sh status [--mode 模式]
  sh anytls-alpine.sh restart [--mode 模式]

直接运行或执行 install 打开多选菜单。端口范围 1-65535。
支持 Alpine 稳定版 >= 3.19 和 Debian 13。
Debian 13 需要 systemd，使用 sing-box 官方 APT 仓库。
Alpine 3.19-3.22 自动下载官方独立二进制。
旧系统使用固定版本的官方 musl 构建，经 raw.githubusercontent.com 下载并校验 SHA256。
Alpine 也可指定 ANYTLS_LOCAL_BINARY 和 ANYTLS_BINARY_SHA256 使用本地二进制。
v4-v4：IPv4 入站，IPv4 出站。
v4-auto：IPv4 入站，双栈出站。
v6-v4：IPv6 入站，IPv4 出站。
v6-auto（默认）：IPv6 入站，双栈出站。
v6-prefer6：IPv6 入站，双栈出站，TCP 优先 IPv6，失败或等待 300ms 后尝试 IPv4。
IPv4 出站需要服务器已有可用的 IPv4 出口，例如公网 IPv4、NAT 或 WARP。
SNI 固定 amd.com；使用自签证书，客户端须跳过证书校验。
在主机防火墙和云安全组放行对应地址族的 TCP 入站。
EOF
}

validate_port() {
    # Reject leading zeros: POSIX shell arithmetic may interpret them as octal.
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 5 ] && [ "$1" -le 65535 ]
}

validate_ipv6() {
    # Literal IPv6 only, without brackets, scope IDs, or IPv4-mapped suffixes.
    case "$1" in ''|*[!0-9a-fA-F:]*) return 1 ;; esac
    printf '%s\n' "$1" | awk '
        function groups(s, a, n, i) {
            if (s == "") return 0
            n = split(s, a, ":")
            for (i = 1; i <= n; i++)
                if (length(a[i]) < 1 || length(a[i]) > 4 || a[i] ~ /[^0-9a-fA-F]/) return -100
            return n
        }
        {
            if ($0 !~ /:/ || $0 ~ /[^0-9a-fA-F:]/ || $0 ~ /:::/) exit 1
            n = split($0, halves, "::")
            if (n == 1) exit !(groups($0) == 8)
            if (n != 2) exit 1
            left = groups(halves[1]); right = groups(halves[2])
            exit !(left >= 0 && right >= 0 && left + right < 8)
        }'
}

validate_ipv4() {
    case "$1" in ''|*[!0-9.]*) return 1 ;; esac
    printf '%s\n' "$1" | awk -F '[.]' '
        NF != 4 { exit 1 }
        {
            for (i = 1; i <= 4; i++)
                if ($i !~ /^(0|[1-9][0-9]*)$/ || length($i) > 3 || $i > 255) exit 1
        }'
}

require_platform() {
    if [ -r /etc/alpine-release ]; then
        OS_FAMILY=alpine
        INIT_FAMILY=openrc
        alpine_version=$(cat /etc/alpine-release)
        case "$alpine_version" in *[!0-9.]*) die '请使用 Alpine >= 3.19 的稳定版' ;; esac
        alpine_major=${alpine_version%%.*}
        alpine_rest=${alpine_version#*.}
        alpine_minor=${alpine_rest%%.*}
        [ "$alpine_major" -gt 3 ] || { [ "$alpine_major" -eq 3 ] && [ "$alpine_minor" -ge 19 ]; } ||
            die '需要 Alpine 稳定版 >= 3.19'
        command -v rc-service >/dev/null 2>&1 || die '需要 OpenRC（rc-service）'
        [ -n "$BASE_SERVICE_FILE" ] || BASE_SERVICE_FILE=/etc/init.d/anytls
        BINARY_FILE="${ANYTLS_BINARY_FILE:-/usr/local/libexec/anytls/sing-box}"
        return
    fi
    [ -r /etc/os-release ] || die '仅支持 Alpine Linux 或 Debian 13'
    # shellcheck disable=SC1091
    . /etc/os-release
    [ "${ID:-}" = debian ] && [ "${VERSION_ID:-}" = 13 ] ||
        die '仅支持 Alpine >= 3.19 或 Debian 13'
    OS_FAMILY=debian
    INIT_FAMILY=systemd
    command -v systemctl >/dev/null 2>&1 || die 'Debian 13 需要 systemd（systemctl）'
    command -v apt-get >/dev/null 2>&1 || die 'Debian 13 需要 apt-get'
    command -v systemd-sysusers >/dev/null 2>&1 && [ -d /run/systemd/system ] ||
        die '请在使用 systemd 启动且包含 systemd-sysusers 的 Debian 13 上运行'
    [ -n "$BASE_SERVICE_FILE" ] || BASE_SERVICE_FILE=/etc/systemd/system/anytls.service
    BINARY_FILE="${ANYTLS_BINARY_FILE:-/usr/bin/sing-box}"
}

require_ipv6() {
    [ -r /proc/net/if_inet6 ] && [ -n "$(cat /proc/net/if_inet6)" ] ||
        die '系统未启用 IPv6，请先配置 IPv6 网络'
}

install_debian_packages() (
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl jq openssl iproute2
    apt_work=$(mktemp -d)
    trap 'rm -rf "$apt_work"' EXIT
    trap 'exit 1' HUP INT TERM
    keyring=/etc/apt/keyrings/sagernet.asc
    source_file=/etc/apt/sources.list.d/sagernet.sources
    curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
        https://sing-box.app/gpg.key -o "$apt_work/sagernet.asc"
    grep -q '^-----BEGIN PGP PUBLIC KEY BLOCK-----' "$apt_work/sagernet.asc" ||
        die '下载的 SagerNet 公钥格式错误'
    cat > "$apt_work/sagernet.sources" <<EOF
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: $keyring
EOF
    if [ -e "$source_file" ] && ! cmp -s "$apt_work/sagernet.sources" "$source_file"; then
        die "已有不同的 APT 源配置，请检查 $source_file"
    fi
    install -d -m 0755 /etc/apt/keyrings
    install -m 0644 "$apt_work/sagernet.asc" "$keyring"
    install -m 0644 "$apt_work/sagernet.sources" "$source_file"
    # Limit both package resolution and signature verification to SagerNet.
    set -- -o "Dir::Etc::sourcelist=$source_file" -o Dir::Etc::sourceparts=-
    apt-get "$@" update --error-on=any
    apt-get "$@" install -y sing-box
    pkg_version=$(dpkg-query -W -f='${Version}' sing-box)
    dpkg --compare-versions "$pkg_version" ge 1.12.0 && [ -x "$BINARY_FILE" ] ||
        die '需要 sing-box 官方软件包 >= 1.12.0'
)

install_packages() {
    if [ "$OS_FAMILY" = debian ]; then
        install_debian_packages
        return
    fi
    apk add --no-cache ca-certificates curl jq openssl iproute2
    if [ -z "${ANYTLS_LOCAL_BINARY:-}" ] && { [ "$alpine_major" -gt 3 ] || [ "$alpine_minor" -ge 23 ]; }; then
        community="https://dl-cdn.alpinelinux.org/alpine/v${alpine_major}.${alpine_minor}/community"
        apk add --no-cache --repository "$community" 'sing-box>=1.12.0' ||
            die '无法从 Alpine 官方软件源安装 sing-box >= 1.12'
        return
    fi
    if [ -z "${ANYTLS_LOCAL_BINARY:-}" ] && sing_box_path >/dev/null 2>&1; then
        current_version=$(sing_box version 2>/dev/null | awk 'NR == 1 {print $3}')
        case "$current_version" in
            ''|*[!0-9.]*) ;;
            *) if [ "$(apk version -t "$current_version" 1.12.0)" != '<' ]; then return; fi ;;
        esac
    fi
    install_binary
}

sing_box_path() {
    if [ "$OS_FAMILY" = alpine ] && [ -z "${ANYTLS_LOCAL_BINARY:-}" ] &&
        [ -x /usr/bin/sing-box ] && apk info -e sing-box >/dev/null 2>&1 &&
        { [ "$alpine_major" -gt 3 ] || [ "$alpine_minor" -ge 23 ]; }; then
        printf '%s\n' /usr/bin/sing-box
        return
    fi
    if [ -x "$BINARY_FILE" ]; then printf '%s\n' "$BINARY_FILE"; else command -v sing-box; fi
}

sing_box() { "$(sing_box_path)" "$@"; }

verify_sha256() {
    case "$2" in ''|*[!0-9a-fA-F]*) die '缺少或无效的 SHA256 校验值' ;; esac
    [ "${#2}" -eq 64 ] || die 'SHA256 必须为 64 位十六进制字符串'
    actual_digest=$(sha256sum "$1" | awk '{print $1}')
    [ "$actual_digest" = "$(printf '%s' "$2" | tr 'A-F' 'a-f')" ] || die 'SHA256 校验失败，停止安装'
}

release_metadata() {
    # Pinned, tested release. Hashes are from the official GitHub release assets.
    # The API and github.com have no AAAA records; raw serves IPv6-only hosts.
    binary_version=1.14.7
    case "$(uname -m)" in
        x86_64)
            binary_arch=amd64
            binary_digest=eeefe94753321ecf679d5f12e5e7c287889304be50a7185b975a55a6e900fc39
            ;;
        aarch64)
            binary_arch=arm64
            binary_digest=bac1ea2997b5483704d851bc734a88bad97843c026f3458b6440b064ecc2594f
            ;;
        *) die '独立二进制自动安装仅支持 x86_64/aarch64；其他架构请指定本地二进制' ;;
    esac
    binary_name="sing-box-${binary_version}-linux-${binary_arch}-musl"
    binary_url="https://github.com/SagerNet/sing-box/releases/download/v${binary_version}/${binary_name}.tar.gz"
    binary_raw_url="https://raw.githubusercontent.com/BigFishWuhu/singbox/main/assets/${binary_name}.tar.gz"
}

download_release() {
    for source_url in "$binary_raw_url" "$binary_url"; do
        info "下载地址：$source_url"
        if curl --proto '=https' --proto-redir '=https' -fLsS \
            --connect-timeout 8 --max-time 180 --retry 1 "$source_url" -o "$binary_work/release.tar.gz"; then
            verify_sha256 "$binary_work/release.tar.gz" "$binary_digest"
            return
        fi
        rm -f "$binary_work/release.tar.gz"
        info '此下载地址不可达，尝试下一个来源'
    done
    die '下载失败；可上传官方二进制，并指定 ANYTLS_LOCAL_BINARY 和 ANYTLS_BINARY_SHA256'
}

install_binary() (
    umask 077
    binary_work=$(mktemp -d)
    trap 'rm -rf "$binary_work"' EXIT
    trap 'exit 1' HUP INT TERM
    if [ -n "${ANYTLS_LOCAL_BINARY:-}" ]; then
        [ -f "$ANYTLS_LOCAL_BINARY" ] || die '指定的本地 sing-box 二进制不存在'
        cp "$ANYTLS_LOCAL_BINARY" "$binary_work/sing-box"
        verify_sha256 "$binary_work/sing-box" "${ANYTLS_BINARY_SHA256:-}"
    else
        release_metadata
        info "正在下载 sing-box $binary_version 官方 musl 构建（不混用 Alpine 软件源）"
        download_release
        # Extract only the expected executable, never archive-provided paths.
        tar -xzOf "$binary_work/release.tar.gz" "$binary_name/sing-box" > "$binary_work/sing-box"
    fi
    chmod 700 "$binary_work/sing-box"
    installed_version=$("$binary_work/sing-box" version | awk 'NR == 1 {print $3}')
    case "$installed_version" in ''|*[!0-9.]*) die '无法运行此 sing-box 二进制，或版本号无效' ;; esac
    [ "$(apk version -t "$installed_version" 1.12.0)" != '<' ] || die '需要 sing-box >= 1.12.0'
    mkdir -p "$(dirname "$BINARY_FILE")"
    # Validate before replacing a previously installed private binary.
    cp "$binary_work/sing-box" "$BINARY_FILE.new"
    chmod 755 "$BINARY_FILE.new"
    mv "$BINARY_FILE.new" "$BINARY_FILE"
    info "已安装独立 sing-box $installed_version：$BINARY_FILE"
)

port_in_use() {
    command -v ss >/dev/null 2>&1 || return 1
    ss -H -lnt | awk -v port="$1" '
        { n = split($4, a, ":"); if (a[n] == port) found = 1 }
        END { exit !found }'
}

public_ip() {
    family=$1
    case "$family" in
        4) ipify=https://api.ipify.org ;;
        6) ipify=https://api6.ipify.org ;;
    esac
    for endpoint in "$ipify" https://ifconfig.co/ip; do
        detected=$(curl --noproxy '*' "-$family" -fsS --connect-timeout 5 --max-time 8 "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)
        if "validate_ipv$family" "$detected"; then
            printf '%s\n' "$detected"
            return
        fi
    done
    return 1
}

ipv6_listen_address() {
    # Use the advertised address if it is assigned locally. Behind address
    # translation, fall back to a usable global-scope address on the host.
    if [ -n "$1" ]; then
        ip -6 -o addr show to "$1/128" scope global
    fi
    ip -6 -o addr show scope global
}

write_config() {
    jq -n --argjson users "$1" --argjson port "$2" --arg sni "$SNI" \
        --arg cert "$CONFIG_DIR/server.crt" --arg key "$CONFIG_DIR/server.key" \
        --arg listen "$3" --arg egress "$4" '
        {log:{level:"info",timestamp:true},
         inbounds:[{type:"anytls",tag:"anytls-in",listen:$listen,listen_port:$port,
           users:$users,
           tls:{enabled:true,server_name:$sni,certificate_path:$cert,key_path:$key}}],
         outbounds:[{type:"direct",tag:"direct"}],route:{final:"direct"}}
        | if $egress == "ipv4" then
            .dns = {servers:[{type:"local",tag:"system"}]}
            | .route.default_domain_resolver = {server:"system",strategy:"ipv4_only"}
            | .route.rules = [{ip_version:6,action:"reject"}]
          elif $egress == "prefer_ipv6" then
            .dns = {servers:[{type:"local",tag:"system"}]}
            | .route.default_domain_resolver = {server:"system",strategy:"prefer_ipv6"}
            | .outbounds[0].fallback_delay = "300ms"
          else . end'
}

write_service() {
    if [ "$INIT_FAMILY" = systemd ]; then
        cat > "$1" <<EOF
[Unit]
Description=AnyTLS server (sing-box)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStartPre=$(sing_box_path) check -c $CONFIG_FILE
ExecStart=$(sing_box_path) run -c $CONFIG_FILE
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        chmod 644 "$1"
        return
    fi
    cat > "$1" <<EOF
#!/sbin/openrc-run
name="AnyTLS"
description="AnyTLS server (sing-box)"
command="$(sing_box_path)"
command_args="run -c $CONFIG_FILE"
supervisor="supervise-daemon"
respawn_delay=3
respawn_max=0
output_log="$LOG_FILE"
error_log="$LOG_FILE"

depend() {
    need net
    after firewall hk-firewall
}

start_pre() {
    checkpath --file --mode 0600 --owner root:root "$LOG_FILE"
    "\$command" check -c "$CONFIG_FILE"
}
EOF
    chmod 755 "$1"
}

node_service() {
    if [ "$INIT_FAMILY" = systemd ]; then
        case "$1" in
            active) systemctl is-active --quiet "$SERVICE_NAME" ;;
            status) systemctl --no-pager status "$SERVICE_NAME" ;;
            refresh) systemctl daemon-reload ;;
            *) systemctl "$1" "$SERVICE_NAME" ;;
        esac
    else
        case "$1" in
            active) rc-service "$SERVICE_NAME" status >/dev/null 2>&1 ;;
            enable) rc-update add "$SERVICE_NAME" default ;;
            disable) rc-update del "$SERVICE_NAME" default ;;
            refresh) rc-update -u ;;
            *) rc-service "$SERVICE_NAME" "$1" ;;
        esac
    fi
}

mode_details() {
    case "$1" in
        v4-v4)   inbound_family=4; egress=ipv4; mode_label='IPv4 入站 + IPv4 出站'; default_port=8443 ;;
        v4-auto) inbound_family=4; egress=auto; mode_label='IPv4 入站 + 双栈出站'; default_port=8444 ;;
        v6-v4)   inbound_family=6; egress=ipv4; mode_label='IPv6 入站 + IPv4 出站'; default_port=8445 ;;
        v6-auto) inbound_family=6; egress=auto; mode_label='IPv6 入站 + 双栈出站'; default_port=8446 ;;
        v6-prefer6) inbound_family=6; egress=prefer_ipv6; mode_label='IPv6 入站 + 双栈出站（IPv6 优先，自动回退 IPv4，适合纯 IPv6 + WARP）'; default_port=8447 ;;
        *) die "可用模式为 $MODES" ;;
    esac
}

installed_direct_mode() {
    [ -f "$1/config.json" ] || return 0
    # Match older direct nodes without adopting custom relay configurations.
    jq -r '
        select((.inbounds | length) == 1 and .inbounds[0].type == "anytls")
        | select((.outbounds | length) == 1 and .outbounds[0].type == "direct"
            and .route.final == .outbounds[0].tag)
        | (if (.inbounds[0].listen // "::" | contains(":")) then "v6" else "v4" end)
          + (if .route.default_domain_resolver.strategy == "ipv4_only" then "-v4"
             elif .route.default_domain_resolver.strategy == "prefer_ipv6"
                and (.route.rules // [] | length) == 0 then "-prefer6"
             else "-auto" end)
    ' "$1/config.json" 2>/dev/null || true
}

service_path() {
    if [ "$INIT_FAMILY" = systemd ]; then
        printf '%s%s.service\n' "${BASE_SERVICE_FILE%.service}" "$1"
    else
        printf '%s%s\n' "$BASE_SERVICE_FILE" "$1"
    fi
}

select_node() {
    node_mode=$1
    suffix=
    if [ -n "$node_mode" ]; then
        mode_details "$node_mode"
        suffix="-$node_mode"
        if [ -e "$BASE_CONFIG_DIR$suffix" ] || [ -e "$(service_path "$suffix")" ]; then
            :
        elif [ "$(installed_direct_mode "$BASE_CONFIG_DIR")" = "$node_mode" ]; then
            suffix=
        elif [ -f "$(service_path -direct)" ] &&
            [ "$(installed_direct_mode "$BASE_CONFIG_DIR-direct")" = "$node_mode" ]; then
            suffix=-direct
        elif [ "$node_mode" = v6-auto ] && [ ! -e "$BASE_CONFIG_DIR" ] && [ ! -e "$BASE_SERVICE_FILE" ]; then
            suffix=
        fi
    fi
    CONFIG_DIR="$BASE_CONFIG_DIR$suffix"
    CONFIG_FILE="$CONFIG_DIR/config.json"
    SERVICE_FILE=$(service_path "$suffix")
    LOG_FILE="$BASE_LOG_FILE"
    if [ -n "$suffix" ]; then LOG_FILE="${BASE_LOG_FILE%.log}$suffix.log"; fi
    SERVICE_NAME="anytls$suffix"
    if [ "$INIT_FAMILY" = systemd ]; then LOG_FILE="journalctl -u $SERVICE_NAME.service"; fi
}

node_exists() {
    [ -e "$CONFIG_DIR" ] || [ -e "$SERVICE_FILE" ]
}

port_reserved() {
    for existing_config in "$BASE_CONFIG_DIR/config.json" "$BASE_CONFIG_DIR-direct/config.json" \
        "$BASE_CONFIG_DIR"-v[46]-*/config.json; do
        [ "$existing_config" != "$CONFIG_FILE" ] && [ -f "$existing_config" ] || continue
        if jq -e --argjson port "$1" 'any(.inbounds[]?; .listen_port == $port)' \
            "$existing_config" >/dev/null; then
            return 0
        fi
    done
    return 1
}

require_installed() {
    require_root
    [ -r "$CONFIG_FILE" ] || die '尚未安装，请先运行 install'
    command -v jq >/dev/null 2>&1 || die '缺少 jq'
    jq -e '.inbounds[0].type == "anytls" and (.inbounds[0].listen_port | type == "number")' \
        "$CONFIG_FILE" >/dev/null || die 'AnyTLS 配置无效'
}

config_port() { jq -r '.inbounds[0].listen_port' "$CONFIG_FILE"; }

config_family() {
    case "$(jq -r '.inbounds[0].listen // "::"' "$CONFIG_FILE")" in
        *:*) printf '6\n' ;;
        *) printf '4\n' ;;
    esac
}

show_node() {
    require_installed
    inbound_family=$(config_family)
    host_file="$CONFIG_DIR/public-ipv$inbound_family"
    public_host=${1:-}
    if [ -z "$public_host" ] && [ -r "$host_file" ]; then
        public_host=$(cat "$host_file")
    fi
    [ -n "$public_host" ] || public_host=$(public_ip "$inbound_family" || true)
    if ! "validate_ipv$inbound_family" "$public_host"; then
        info "服务配置已保存，端口 $(config_port)，SNI $SNI。"
        if [ -n "${node_mode:-}" ]; then show_options=" --mode $node_mode"; else show_options=; fi
        die "请运行 sh $0 show$show_options <公网IPv$inbound_family>，IPv6 地址不带方括号"
    fi
    case "$inbound_family" in
        4) uri_host=$public_host ;;
        6) uri_host="[$public_host]" ;;
    esac
    password=$(jq -r '.inbounds[0].users[0].password | @uri' "$CONFIG_FILE")
    printf '\n协议: AnyTLS\n地址: %s\n端口: %s TCP\nSNI: %s\n跳过证书校验: 是（自签证书）\n' \
        "$public_host" "$(config_port)" "$SNI"
    printf '导入链接（含密码，请妥善保存）：\nanytls://%s@%s:%s?sni=%s&insecure=1#AnyTLS-%s\n' \
        "$password" "$uri_host" "$(config_port)" "$SNI" "${node_mode:-IPv$inbound_family}"
}

port_available() {
    validate_port "$1" && ! port_reserved "$1" &&
        { [ "$1" = "$old_port" ] || ! port_in_use "$1"; }
}

prepare_node() {
    select_node "$1"
    new_port=${2:-}
    public_host=${3:-}
    old_port=
    if node_exists; then
        require_installed
        [ -f "$SERVICE_FILE" ] || die "服务文件缺失：$SERVICE_FILE"
        old_port=$(config_port)
        [ -t 0 ] || die "$mode_label 已安装，请交互运行 install 选择重装或跳过"
        printf '%s 已安装（TCP %s）。输入 r 重装，直接回车跳过：' "$mode_label" "$old_port"
        read -r reinstall || return 1
        case "$reinstall" in
            r|R) ;;
            *) info "已跳过 $mode_label"; return 1 ;;
        esac
    fi
    if [ "$inbound_family" = 6 ]; then require_ipv6; fi
    info "$mode_label"
    if [ -z "$new_port" ]; then
        [ -t 0 ] || die '非交互环境请指定端口，例如：sh anytls-alpine.sh install 443'
        while :; do
            printf 'TCP 端口 [%s]：' "${old_port:-$default_port}"
            read -r new_port || return 1
            new_port=${new_port:-${old_port:-$default_port}}
            port_available "$new_port" && break
            info '端口无效、已占用或被其他节点保留，请重新输入。'
        done
    fi
    port_available "$new_port" || die "端口无效、已占用或被其他节点保留：$new_port"
    if [ -z "$public_host" ] && [ -t 0 ]; then
        saved_host=
        if [ -r "$CONFIG_DIR/public-ipv$inbound_family" ]; then
            saved_host=$(cat "$CONFIG_DIR/public-ipv$inbound_family") || return 1
        fi
        while :; do
            printf '入口 IPv%s [%s]：' "$inbound_family" "${saved_host:-自动检测}"
            read -r public_host || return 1
            public_host=${public_host:-$saved_host}
            if [ -z "$public_host" ] || "validate_ipv$inbound_family" "$public_host"; then break; fi
            info "请输入有效的 IPv$inbound_family 地址，IPv6 地址不带方括号。"
        done
    fi
    [ -z "$public_host" ] || "validate_ipv$inbound_family" "$public_host" ||
        die "请提供 IPv$inbound_family 地址，IPv6 地址不带方括号"
}

apply_node() (
    port_available "$new_port" || die "TCP 端口不可用：$new_port"
    [ -n "$public_host" ] || public_host=$(public_ip "$inbound_family" || true)
    listen=0.0.0.0
    if [ "$inbound_family" = 6 ]; then
        listen=$(ipv6_listen_address "$public_host" | awk '
            $3 == "inet6" && $0 !~ / (tentative|dadfailed|deprecated)( |$)/ {
                split($4, address, "/"); print address[1]; exit
            }')
        [ -n "$listen" ] || die '未找到可监听的本机全局 IPv6 地址'
        [ -n "$public_host" ] || public_host=$listen
    fi
    umask 077
    work_dir=$(mktemp -d "$CONFIG_DIR.install.XXXXXX")
    was_running=no
    deployed=no
    start_attempted=no
    finish_install() {
        result=$?
        trap - EXIT
        set +e
        restore_failed=no
        if [ "$result" -ne 0 ]; then
            if [ "$start_attempted" = yes ]; then node_service stop >/dev/null 2>&1; fi
            if [ "$deployed" = yes ]; then
                if [ -z "$old_port" ]; then node_service disable; fi
                rm -rf "$CONFIG_DIR"
                rm -f "$SERVICE_FILE"
            fi
            if [ -d "$work_dir/previous" ]; then
                mv "$work_dir/previous" "$CONFIG_DIR" || restore_failed=yes
                cp -p "$work_dir/previous-service" "$SERVICE_FILE" || restore_failed=yes
            fi
            if [ "$INIT_FAMILY" = systemd ] && [ "$deployed" = yes ]; then
                node_service refresh || restore_failed=yes
            fi
            if [ "$was_running" = yes ]; then
                node_service start || restore_failed=yes
            fi
            if [ "$restore_failed" = yes ]; then
                printf '[错误] 恢复旧节点失败，备份保存在 %s\n' "$work_dir" >&2
                exit "$result"
            elif [ -n "$old_port" ]; then
                info "已保留或恢复 $mode_label 的原配置"
            fi
        fi
        rm -rf "$work_dir"
        exit "$result"
    }
    trap finish_install EXIT
    trap 'exit 1' HUP INT TERM
    mkdir -m 700 "$work_dir/new"
    if [ -n "$old_port" ]; then
        cp -pR "$CONFIG_DIR/." "$work_dir/new/"
        cp -p "$SERVICE_FILE" "$work_dir/previous-service"
        node_users=$(jq -ce '.inbounds[0].users | select(length > 0)' "$CONFIG_FILE")
        cert_path=$(jq -er '.inbounds[0].tls.certificate_path' "$CONFIG_FILE")
        key_path=$(jq -er '.inbounds[0].tls.key_path' "$CONFIG_FILE")
        rm -f "$work_dir/new/server.crt" "$work_dir/new/server.key"
        cp "$cert_path" "$work_dir/new/server.crt"
        cp "$key_path" "$work_dir/new/server.key"
    else
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -keyout "$work_dir/new/server.key" -out "$work_dir/new/server.crt" \
            -days 3650 -subj "/CN=$SNI" -addext "subjectAltName=DNS:$SNI" >/dev/null 2>&1
        password=$(openssl rand -hex 24)
        node_users=$(jq -cn --arg password "$password" '[{name:"user",password:$password}]')
    fi
    write_config "$node_users" "$new_port" "$listen" "$egress" > "$work_dir/new/config.json"
    if [ -n "$public_host" ]; then
        printf '%s\n' "$public_host" > "$work_dir/new/public-ipv$inbound_family"
    fi
    jq --arg certdir "$work_dir/new" '
        .inbounds[0].tls.certificate_path = ($certdir + "/server.crt")
        | .inbounds[0].tls.key_path = ($certdir + "/server.key")
    ' "$work_dir/new/config.json" > "$work_dir/check.json"
    sing_box check -c "$work_dir/check.json"
    write_service "$work_dir/new-service"
    if [ -n "$old_port" ]; then
        if node_service active; then
            was_running=yes
            node_service stop
        fi
        ! port_in_use "$new_port" || die "TCP 端口仍被占用：$new_port"
        mv "$CONFIG_DIR" "$work_dir/previous"
    fi
    deployed=yes
    mv "$work_dir/new" "$CONFIG_DIR"
    mv -f "$work_dir/new-service" "$SERVICE_FILE"
    sing_box check -c "$CONFIG_FILE"
    # Older OpenRC needs its dependency cache built before the first service start.
    node_service refresh
    start_attempted=yes
    node_service start || die "启动失败，请查看 $LOG_FILE"
    sleep 1
    node_service active && port_in_use "$new_port" ||
        die "服务未监听 TCP $new_port，请查看 $LOG_FILE"
    node_service enable
    info "安装完成，已设置开机自启。请在主机防火墙和云安全组放行 IPv$inbound_family TCP $new_port。"
    info "日志：$LOG_FILE；配置：$CONFIG_FILE"
    if [ -n "$public_host" ]; then
        show_node "$public_host"
    else
        info "无法自动确定入口 IP，可以运行 show --mode $node_mode <公网IP> 生成导入链接。"
    fi
)

selection_menu() {
    selected=
    while :; do
        index=0
        indices=
        for menu_mode in $MODES; do
            index=$((index + 1))
            indices="$indices$index"
            select_node "$menu_mode"
            marker=' '
            case "$selected" in *"$index"*) marker=x ;; esac
            installed=
            if node_exists; then
                installed='（已有配置）'
                if [ -r "$CONFIG_FILE" ] && detected_port=$(config_port 2>/dev/null); then
                    installed="（已安装 TCP $detected_port）"
                fi
            fi
            printf '  [%s] %s. %s%s\n' "$marker" "$index" "$mode_label" "$installed"
        done
        printf '输入编号勾选或取消（如 1 3），a 全选，回车安装，q 退出：'
        read -r choice || return 1
        case "$choice" in
            q|Q) return 1 ;;
            a|A) selected=$indices ;;
            '') [ -n "$selected" ] && return 0 ;;
            *)
                numbers=$(printf '%s' "$choice" | tr -d '[:space:],')
                case "$numbers" in
                    ''|*[!$indices]*) info "请输入 1 至 $index 的编号、a 或 q。"; continue ;;
                esac
                index=0
                for menu_mode in $MODES; do
                    index=$((index + 1))
                    case "$numbers" in *"$index"*) ;; *) continue ;; esac
                    case "$selected" in
                        *"$index"*) selected=$(printf '%s' "$selected" | tr -d "$index") ;;
                        *) selected="$selected$index" ;;
                    esac
                done
                ;;
        esac
    done
}

install_node() (
    chosen_mode=$1
    shift
    require_root
    require_platform
    if [ -z "$chosen_mode" ] && [ "$#" -eq 0 ]; then
        [ -t 0 ] || die '多选菜单需要终端；也可以用 install --mode 模式 端口'
        selection_menu || exit 0
        set --
        index=0
        for menu_mode in $MODES; do
            index=$((index + 1))
            case "$selected" in *"$index"*) set -- "$@" "$menu_mode" ;; esac
        done
    else
        [ "$#" -le 2 ] || die '用法：install [--mode 模式] <端口> [公网IP]'
        single_port=${1:-}
        single_host=${2:-}
        set -- "${chosen_mode:-v6-auto}"
    fi
    lock_dir="$BASE_CONFIG_DIR.lock"
    mkdir -m 700 "$lock_dir" || die "另一个安装或改端口命令正在运行：$lock_dir"
    trap 'rm -f "$lock_dir/packages-ready"; rmdir "$lock_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    result=0
    for requested_mode do
        # Keep each node independent when another selected node fails.
        set +e
        (
            set -e
            if prepare_node "$requested_mode" "${single_port:-}" "${single_host:-}"; then
                if [ ! -f "$lock_dir/packages-ready" ]; then
                    install_packages
                    touch "$lock_dir/packages-ready"
                fi
                apply_node
            fi
        )
        node_result=$?
        set -e
        if [ "$node_result" -ne 0 ]; then
            info "$requested_mode 安装失败"
            result=1
        fi
    done
    exit "$result"
)

set_port() (
    require_installed
    new_port=$1
    validate_port "$new_port" || die '端口必须是 1-65535 的整数，且不能带前导零'
    if [ "$new_port" = "$(config_port)" ]; then
        show_node
        exit
    fi
    umask 077
    lock_dir="$BASE_CONFIG_DIR.lock"
    mkdir -m 700 "$lock_dir" || die "另一个安装或改端口命令正在运行：$lock_dir"
    work_dir=
    trap 'if [ -n "$work_dir" ]; then rm -rf "$work_dir"; fi; rmdir "$lock_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    ! port_in_use "$new_port" && ! port_reserved "$new_port" ||
        die "TCP 端口已占用或被其他节点保留：$new_port"
    work_dir=$(mktemp -d "$CONFIG_DIR/.port-change.XXXXXX")
    cp -p "$CONFIG_FILE" "$work_dir/previous.json"
    jq --argjson port "$new_port" '.inbounds[0].listen_port = $port' "$CONFIG_FILE" > "$work_dir/config.json"
    sing_box check -c "$work_dir/config.json"
    mv "$work_dir/config.json" "$CONFIG_FILE"
    if node_service restart && sleep 1 && node_service active && port_in_use "$new_port"; then
        info "端口已改为 $new_port，请更新主机防火墙和云安全组的 IPv$(config_family) TCP 规则。"
        show_node
    else
        cp -p "$work_dir/previous.json" "$CONFIG_FILE"
        node_service restart >/dev/null 2>&1 || true
        die "重启失败，已恢复旧配置；请查看 $LOG_FILE"
    fi
)

main() {
    action=${1:-install}
    [ "$#" -eq 0 ] || shift
    requested_mode=
    case "$action:${1:-}" in
        install:--mode|show:--mode|set-port:--mode|status:--mode|restart:--mode)
            [ "$#" -ge 2 ] || die '--mode 需要指定节点模式'
            requested_mode=$2
            mode_details "$requested_mode"
            shift 2
            ;;
    esac
    case "$action" in
        install) install_node "$requested_mode" "$@" ;;
        show|set-port|status|restart)
            require_root
            require_platform
            select_node "$requested_mode"
            if [ -z "$requested_mode" ] && ! node_exists; then
                found_mode=
                for candidate in $MODES; do
                    select_node "$candidate"
                    [ -r "$CONFIG_FILE" ] || continue
                    [ -z "$found_mode" ] || die '检测到多个节点，请使用 --mode 指定模式'
                    found_mode=$candidate
                done
                select_node "$found_mode"
            fi
            case "$action" in
                show) [ "$#" -le 1 ] || die '用法：show [--mode 模式] [公网IP]'; show_node "$@" ;;
                set-port) [ "$#" -eq 1 ] || die '用法：set-port [--mode 模式] <端口>'; set_port "$1" ;;
                status|restart) [ "$#" -eq 0 ] || die '请使用 --mode 指定模式'
                    require_installed
                    node_service "$action" ;;
            esac
            ;;
        -h|--help|help) usage ;;
        *) usage; exit 1 ;;
    esac
}

if [ "${ANYTLS_SOURCE_ONLY:-no}" != yes ]; then
    main "$@"
fi
