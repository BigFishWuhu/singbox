#!/bin/sh
set -eu

# Alpine/OpenRC AnyTLS server with selectable address families.
CONFIG_DIR="${ANYTLS_CONFIG_DIR:-/etc/anytls}"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="${ANYTLS_SERVICE_FILE:-/etc/init.d/anytls}"
LOG_FILE="${ANYTLS_LOG_FILE:-/var/log/anytls.log}"
SERVICE_NAME=anytls
SNI=amd.com
BINARY_FILE="${ANYTLS_BINARY_FILE:-/usr/local/libexec/anytls/sing-box}"

info() { printf '[INFO] %s\n' "$*"; }
die() { printf '[错误] %s\n' "$*" >&2; exit 1; }
require_root() { [ "$(id -u)" -eq 0 ] || die '请以 root 运行'; }

usage() {
    cat <<'EOF'
Alpine AnyTLS 节点脚本（sing-box >= 1.12，OpenRC）

用法：
  sh anytls-alpine.sh install [--mode v6-auto|v6-v4|v4-v4] [端口] [公网IP]
  sh anytls-alpine.sh show [公网IP]
  sh anytls-alpine.sh set-port <端口>
  sh anytls-alpine.sh status
  sh anytls-alpine.sh restart

不带参数时进入安装；未给端口时交互输入，范围 1-65535。
系统要求 Alpine 稳定版 >= 3.19；3.19-3.22 自动下载官方独立二进制。
旧系统使用固定版本的官方 musl 构建，经 raw.githubusercontent.com 下载并校验 SHA256。
也可指定 ANYTLS_LOCAL_BINARY 和 ANYTLS_BINARY_SHA256 使用本地二进制。
v6-auto（默认）：沿用 [::] 监听和系统出口。
v6-v4：监听本机 IPv6，仅通过 IPv4 出站。
v4-v4：监听 0.0.0.0，仅通过 IPv4 出站，不要求系统启用 IPv6。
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

require_alpine() {
    [ -r /etc/alpine-release ] || die '仅支持 Alpine Linux/OpenRC'
    alpine_version=$(cat /etc/alpine-release)
    case "$alpine_version" in *[!0-9.]*) die '请使用 Alpine >= 3.19 的稳定版' ;; esac
    alpine_major=${alpine_version%%.*}
    alpine_rest=${alpine_version#*.}
    alpine_minor=${alpine_rest%%.*}
    [ "$alpine_major" -gt 3 ] || { [ "$alpine_major" -eq 3 ] && [ "$alpine_minor" -ge 19 ]; } ||
        die '需要 Alpine 稳定版 >= 3.19'
    command -v rc-service >/dev/null 2>&1 || die '需要 OpenRC（rc-service）'
}

require_ipv6() {
    [ -r /proc/net/if_inet6 ] && [ -n "$(cat /proc/net/if_inet6)" ] ||
        die '系统未启用 IPv6，请先配置 IPv6 网络'
}

install_packages() {
    apk add --no-cache ca-certificates curl jq openssl iproute2
    if [ -n "${ANYTLS_LOCAL_BINARY:-}" ] || { [ "$alpine_major" -eq 3 ] && [ "$alpine_minor" -lt 23 ]; }; then
        install_binary
        return
    fi
    # Official Alpine mirrors support IPv6; no GitHub binary download is needed.
    community="https://dl-cdn.alpinelinux.org/alpine/v${alpine_major}.${alpine_minor}/community"
    apk add --no-cache --repository "$community" 'sing-box>=1.12.0' ||
        die '无法安装 sing-box >= 1.12，请检查当前 Alpine 分支的软件源和网络'
}

sing_box_path() {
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
    jq -n --arg password "$1" --argjson port "$2" --arg sni "$SNI" \
        --arg cert "$CONFIG_DIR/server.crt" --arg key "$CONFIG_DIR/server.key" \
        --arg listen "$3" --arg egress "$4" '
        {log:{level:"info",timestamp:true},
         inbounds:[{type:"anytls",tag:"anytls-in",listen:$listen,listen_port:$port,
           users:[{name:"user",password:$password}],
           tls:{enabled:true,server_name:$sni,certificate_path:$cert,key_path:$key}}],
         outbounds:[{type:"direct",tag:"direct"}],route:{final:"direct"}}
        | if $egress == "ipv4" then
            .dns = {servers:[{type:"local",tag:"system"}]}
            | .route.default_domain_resolver = {server:"system",strategy:"ipv4_only"}
            | .route.rules = [{ip_version:6,action:"reject"}]
          else . end'
}

write_service() {
    cat > "$SERVICE_FILE" <<EOF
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
    after firewall
}

start_pre() {
    checkpath --file --mode 0600 --owner root:root "$LOG_FILE"
    "\$command" check -c "$CONFIG_FILE"
}
EOF
    chmod 755 "$SERVICE_FILE"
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
        die "请运行 sh $0 show <公网IPv$inbound_family>，IPv6 地址不带方括号"
    fi
    case "$inbound_family" in
        4) uri_host=$public_host ;;
        6) uri_host="[$public_host]" ;;
    esac
    password=$(jq -r '.inbounds[0].users[0].password | @uri' "$CONFIG_FILE")
    printf '\n协议: AnyTLS\n地址: %s\n端口: %s TCP\nSNI: %s\n跳过证书校验: 是（自签证书）\n' \
        "$public_host" "$(config_port)" "$SNI"
    printf '导入链接（含密码，请妥善保存）：\nanytls://%s@%s:%s?sni=%s&insecure=1#AnyTLS-IPv%s\n' \
        "$password" "$uri_host" "$(config_port)" "$SNI" "$inbound_family"
}

install_node() {
    mode=v6-auto
    if [ "${1:-}" = --mode ]; then
        [ "$#" -ge 2 ] || die '--mode 需要指定 v6-auto、v6-v4 或 v4-v4'
        mode=$2
        shift 2
    fi
    [ "$#" -le 2 ] || die '用法：install [--mode 模式] [端口] [公网IP]'
    case "$mode" in
        v6-auto) inbound_family=6; listen=::; egress=auto ;;
        v6-v4) inbound_family=6; egress=ipv4 ;;
        v4-v4) inbound_family=4; listen=0.0.0.0; egress=ipv4 ;;
        *) die '模式必须为 v6-auto、v6-v4 或 v4-v4' ;;
    esac
    require_root
    require_alpine
    if [ "$inbound_family" = 6 ]; then require_ipv6; fi
    [ ! -e "$CONFIG_DIR" ] || die "配置目录已存在，未覆盖：$CONFIG_DIR；可使用 show 查看"
    [ ! -e "$SERVICE_FILE" ] || die "服务文件已存在，未覆盖：$SERVICE_FILE"
    new_port=${1:-}
    if [ -z "$new_port" ]; then
        [ -t 0 ] || die '非交互环境请指定端口，例如：sh anytls-alpine.sh install 443'
        printf '请输入 AnyTLS TCP 端口 [1-65535]：'
        read -r new_port
    fi
    validate_port "$new_port" || die '端口必须是 1-65535 的整数，且不能带前导零'
    public_host=${2:-}
    [ -z "$public_host" ] || "validate_ipv$inbound_family" "$public_host" ||
        die "请提供 IPv$inbound_family 地址，IPv6 地址不带方括号"
    install_packages
    ! port_in_use "$new_port" || die "TCP 端口已被占用：$new_port"
    [ -n "$public_host" ] || public_host=$(public_ip "$inbound_family" || true)
    if [ "$mode" = v6-v4 ]; then
        listen=$(ipv6_listen_address "$public_host" | awk '
            $3 == "inet6" && $0 !~ / (tentative|dadfailed|deprecated)( |$)/ {
                split($4, address, "/"); print address[1]; exit
            }')
        [ -n "$listen" ] || die '未找到可监听的本机全局 IPv6 地址'
        [ -n "$public_host" ] || public_host=$listen
    fi
    umask 077
    mkdir -m 700 "$CONFIG_DIR"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$CONFIG_DIR/server.key" -out "$CONFIG_DIR/server.crt" \
        -days 3650 -subj "/CN=$SNI" -addext "subjectAltName=DNS:$SNI" >/dev/null 2>&1
    password=$(openssl rand -hex 24)
    write_config "$password" "$new_port" "$listen" "$egress" > "$CONFIG_FILE"
    if [ -n "$public_host" ]; then
        printf '%s\n' "$public_host" > "$CONFIG_DIR/public-ipv$inbound_family"
    fi
    sing_box check -c "$CONFIG_FILE"
    write_service
    rc-update add "$SERVICE_NAME" default
    # Older OpenRC needs its dependency cache built before the first service start.
    rc-update -u
    rc-service "$SERVICE_NAME" start || die "启动失败，请查看 $LOG_FILE"
    sleep 1
    rc-service "$SERVICE_NAME" status >/dev/null || die "服务异常，请查看 $LOG_FILE"
    info "安装完成，已设置开机自启。请在主机防火墙和云安全组放行 IPv$inbound_family TCP $new_port。"
    info "日志：$LOG_FILE；配置：$CONFIG_FILE"
    show_node
}

set_port() (
    require_installed
    new_port=$1
    validate_port "$new_port" || die '端口必须是 1-65535 的整数，且不能带前导零'
    if [ "$new_port" = "$(config_port)" ]; then
        show_node
        exit
    fi
    ! port_in_use "$new_port" || die "TCP 端口已被占用：$new_port"
    umask 077
    work_dir=$(mktemp -d "$CONFIG_DIR/.port-change.XXXXXX")
    trap 'rm -rf "$work_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    cp -p "$CONFIG_FILE" "$work_dir/previous.json"
    jq --argjson port "$new_port" '.inbounds[0].listen_port = $port' "$CONFIG_FILE" > "$work_dir/config.json"
    sing_box check -c "$work_dir/config.json"
    mv "$work_dir/config.json" "$CONFIG_FILE"
    if rc-service "$SERVICE_NAME" restart && sleep 1 && rc-service "$SERVICE_NAME" status >/dev/null; then
        info "端口已改为 $new_port，请更新主机防火墙和云安全组的 IPv$(config_family) TCP 规则。"
        show_node
    else
        cp -p "$work_dir/previous.json" "$CONFIG_FILE"
        rc-service "$SERVICE_NAME" restart >/dev/null 2>&1 || true
        die "重启失败，已恢复旧配置；请查看 $LOG_FILE"
    fi
)

main() {
    action=${1:-install}
    [ "$#" -eq 0 ] || shift
    case "$action" in
        install) install_node "$@" ;;
        show) [ "$#" -le 1 ] || die '用法：show [公网IP]'; show_node "$@" ;;
        set-port) [ "$#" -eq 1 ] || die '用法：set-port <端口>'; set_port "$1" ;;
        status|restart) [ "$#" -eq 0 ] || die '此命令不接受参数'; require_installed; rc-service "$SERVICE_NAME" "$action" ;;
        -h|--help|help) usage ;;
        *) usage; exit 1 ;;
    esac
}

if [ "${ANYTLS_SOURCE_ONLY:-no}" != yes ]; then
    main "$@"
fi
