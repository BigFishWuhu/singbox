#!/usr/bin/env bash
#
# singbox.sh - 一键搭建翻墙节点 (sing-box: VLESS+REALITY + Hysteria2, optional AnyTLS/CDN)
#
# 适用系统: Debian / Ubuntu (amd64 / arm64 / armv7)
# 协议    : VLESS + Vision + REALITY (443/tcp, 主线, 抗封锁)
#           Hysteria2 + Salamander (443/udp, 备线, 高速; 与 REALITY 同端口不冲突)
#           AnyTLS (可选替代 REALITY, 443/tcp, TLS-in-TLS 填充混淆)
# 特性    : 自动开启 BBR、systemd 守护、防火墙放行、输出分享链接 + 二维码
#
# 用法: bash singbox.sh           # 进入菜单
#       bash singbox.sh install   # 直接安装
#       bash singbox.sh info      # 查看节点信息
#

set -euo pipefail

# ------------------------------------------------------------------ 常量
SB_BIN="/usr/local/bin/sing-box"
SB_DIR="/etc/sing-box"
SB_CONF="${SB_DIR}/config.json"
SB_INFO="${SB_DIR}/client-info.txt"
SB_ENV="${SB_DIR}/node.env"
SB_CERT="${SB_DIR}/cert.pem"
SB_KEY="${SB_DIR}/key.pem"
SB_CDN_CERT="${SB_DIR}/cdn_cert.pem"
SB_CDN_KEY="${SB_DIR}/cdn_key.pem"
SB_SELF_CERT="${SB_DIR}/self_cert.pem"
SB_SELF_KEY="${SB_DIR}/self_key.pem"
SB_SUB_DIR="${SB_DIR}/subscribe"
SB_SELF_NGINX="/etc/nginx/conf.d/selfsteal.conf"
SB_SELF_WWW="/var/www/selfsteal"
SB_SERVICE="/etc/systemd/system/sing-box.service"

# REALITY 偷用的目标站 (需支持 TLS1.3 + HTTP/2, 大陆可直连; 选就近、非烂大街大牌站)
# 默认 EU 站, 适配欧洲/荷兰机房; 可用 REALITY_DEST 环境变量覆盖。选站要点见 README。
REALITY_DEST="${REALITY_DEST:-www.ovhcloud.com}"
# Hysteria2 自签证书伪装的域名
HY2_SNI="${HY2_SNI:-www.bing.com}"

# ------------------------------------------------------------------ 颜色输出
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[✓]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[✗]${NC} $*" >&2; }
title() { echo -e "\n${BLUE}==== $* ====${NC}"; }

# ------------------------------------------------------------------ 前置检查
require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    error "请用 root 运行: sudo bash $0"
    exit 1
  fi
}

detect_os() {
  if [[ ! -f /etc/os-release ]]; then
    error "无法识别系统 (缺少 /etc/os-release)"; exit 1
  fi
  . /etc/os-release
  case "${ID}" in
    debian|ubuntu) OS_FAMILY="debian" ;;
    *) warn "未在 ${PRETTY_NAME} 上测试, 继续尝试 (按 Debian/Ubuntu 流程)" ; OS_FAMILY="debian" ;;
  esac
  info "系统: ${PRETTY_NAME:-$ID}"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   SB_ARCH="amd64" ;;
    aarch64|arm64)  SB_ARCH="arm64" ;;
    armv7l|armv7)   SB_ARCH="armv7" ;;
    *) error "不支持的架构: $(uname -m)"; exit 1 ;;
  esac
  info "架构: ${SB_ARCH}"
}

# ------------------------------------------------------------------ 依赖
install_deps() {
  title "安装依赖"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y curl openssl tar jq qrencode ca-certificates >/dev/null 2>&1
  info "依赖安装完成"
}

# ------------------------------------------------------------------ 时间同步
ensure_time_sync() {
  title "检查 NTP 时间同步"
  if ! command -v timedatectl >/dev/null 2>&1; then
    warn "未找到 timedatectl, 请确认 VPS 时间准确 (REALITY 对时间偏差较敏感)"
    return 0
  fi

  timedatectl set-ntp true >/dev/null 2>&1 || true
  sleep 1

  local synced
  synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo no)"
  if [[ "${synced}" == "yes" ]]; then
    info "NTP 已同步"
  else
    warn "NTP 尚未显示同步完成, 请稍后用 timedatectl status 确认系统时间"
  fi
}

# ------------------------------------------------------------------ BBR 加速
enable_bbr() {
  title "开启 BBR 网络加速"
  cat > /etc/sysctl.d/99-singbox-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 26214400
net.core.wmem_max = 26214400
EOF
  sysctl --system >/dev/null 2>&1 || true
  local cc
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  if [[ "$cc" == "bbr" ]]; then
    info "BBR 已启用"
  else
    warn "BBR 当前为: ${cc} (内核可能不支持, 不影响使用)"
  fi
}

# ------------------------------------------------------------------ 安装 sing-box
install_singbox() {
  title "下载安装 sing-box"
  local tag ver url tmp
  tag="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest | jq -r '.tag_name')"
  if [[ -z "${tag}" || "${tag}" == "null" ]]; then
    error "获取 sing-box 最新版本失败 (GitHub API 受限?)"; exit 1
  fi
  ver="${tag#v}"
  url="https://github.com/SagerNet/sing-box/releases/download/${tag}/sing-box-${ver}-linux-${SB_ARCH}.tar.gz"
  tmp="$(mktemp -d)"
  info "版本: ${tag}"
  if ! curl -fL --retry 3 -o "${tmp}/sb.tar.gz" "${url}"; then
    error "下载失败: ${url}"; rm -rf "${tmp}"; exit 1
  fi
  tar -xzf "${tmp}/sb.tar.gz" -C "${tmp}"
  install -m 755 "${tmp}/sing-box-${ver}-linux-${SB_ARCH}/sing-box" "${SB_BIN}"
  rm -rf "${tmp}"
  local vline; vline="$(${SB_BIN} version 2>/dev/null || true)"
  info "已安装: $(echo "${vline}" | head -n1)"
}

# ------------------------------------------------------------------ 生成参数
gen_params() {
  title "生成节点参数"
  mkdir -p "${SB_DIR}"

  UUID="$(${SB_BIN} generate uuid)"
  # REALITY 公私钥
  local kp
  kp="$(${SB_BIN} generate reality-keypair)"
  REALITY_PRIVATE="$(echo "${kp}" | awk '/PrivateKey/ {print $2}')"
  REALITY_PUBLIC="$(echo "${kp}" | awk '/PublicKey/ {print $2}')"
  SHORT_ID="$(openssl rand -hex 8)"
  HY2_PASS="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9')"
  HY2_PASS="${HY2_PASS:0:20}"
  HY2_OBFS_PASS="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9')"
  HY2_OBFS_PASS="${HY2_OBFS_PASS:0:24}"
  ANYTLS_PASS="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9')"
  ANYTLS_PASS="${ANYTLS_PASS:0:24}"

  # 端口: REALITY 与 AnyTLS 二选一占用 443/tcp; Hysteria2 默认 443/udp
  # (UDP 与 REALITY 的 TCP 不冲突, 且真实 HTTP/3 也走 443/udp, 比随机高位端口更隐蔽)
  REALITY_PORT="${REALITY_PORT:-443}"
  HY2_PORT="${HY2_PORT:-443}"
  ANYTLS_ENABLED="${ANYTLS_ENABLED:-0}"
  ANYTLS_PORT="${ANYTLS_PORT:-${REALITY_PORT}}"

  # 服务器公网 IP
  SERVER_IP="$(curl -fsSL4 https://api.ipify.org 2>/dev/null || curl -fsSL https://ifconfig.me 2>/dev/null || echo '你的服务器IP')"

  # CDN 默认关闭, 由 do_add_cdn 开启
  CDN_ENABLED="${CDN_ENABLED:-0}"
  CDN_DOMAIN="${CDN_DOMAIN:-}"
  CDN_PATH="${CDN_PATH:-}"
  CDN_PORT="${CDN_PORT:-8443}"

  # 偷自己 (steal-yourself) 默认关闭, 由 do_selfsteal 开启
  # SELFSTEAL_PORT 为本机 nginx 回环监听端口, 须与 CDN_PORT(8443) 不同
  SELFSTEAL_ENABLED="${SELFSTEAL_ENABLED:-0}"
  SELFSTEAL_DOMAIN="${SELFSTEAL_DOMAIN:-}"
  SELFSTEAL_PORT="${SELFSTEAL_PORT:-8553}"

  save_env
  info "参数已生成 (UUID / REALITY 密钥对 / Hysteria2 密码)"
}

# 持久化全部参数, 便于查看 / CDN / 卸载
save_env() {
  mkdir -p "${SB_DIR}"
  cat > "${SB_ENV}" <<EOF
UUID="${UUID}"
REALITY_PRIVATE="${REALITY_PRIVATE}"
REALITY_PUBLIC="${REALITY_PUBLIC}"
SHORT_ID="${SHORT_ID}"
HY2_PASS="${HY2_PASS}"
HY2_OBFS_PASS="${HY2_OBFS_PASS}"
ANYTLS_PASS="${ANYTLS_PASS}"
REALITY_PORT="${REALITY_PORT}"
HY2_PORT="${HY2_PORT}"
ANYTLS_PORT="${ANYTLS_PORT:-${REALITY_PORT}}"
REALITY_DEST="${REALITY_DEST}"
HY2_SNI="${HY2_SNI}"
SERVER_IP="${SERVER_IP}"
CDN_ENABLED="${CDN_ENABLED:-0}"
CDN_DOMAIN="${CDN_DOMAIN:-}"
CDN_PATH="${CDN_PATH:-}"
CDN_PORT="${CDN_PORT:-8443}"
ANYTLS_ENABLED="${ANYTLS_ENABLED:-0}"
SELFSTEAL_ENABLED="${SELFSTEAL_ENABLED:-0}"
SELFSTEAL_DOMAIN="${SELFSTEAL_DOMAIN:-}"
SELFSTEAL_PORT="${SELFSTEAL_PORT:-8553}"
EOF
}

# ------------------------------------------------------------------ 自签证书 (Hysteria2)
gen_cert() {
  openssl ecparam -genkey -name prime256v1 -out "${SB_KEY}" >/dev/null 2>&1
  openssl req -new -x509 -days 36500 -key "${SB_KEY}" -out "${SB_CERT}" \
    -subj "/CN=${HY2_SNI}" >/dev/null 2>&1
  chmod 600 "${SB_KEY}"
  info "Hysteria2 自签证书已生成 (CN=${HY2_SNI})"
}

# 自签证书 (CDN origin, Cloudflare Full 模式不校验 origin 证书)
gen_cdn_cert() {
  openssl ecparam -genkey -name prime256v1 -out "${SB_CDN_KEY}" >/dev/null 2>&1
  openssl req -new -x509 -days 36500 -key "${SB_CDN_KEY}" -out "${SB_CDN_CERT}" \
    -subj "/CN=${CDN_DOMAIN}" >/dev/null 2>&1
  chmod 600 "${SB_CDN_KEY}"
  info "CDN origin 自签证书已生成 (CN=${CDN_DOMAIN})"
}

# ------------------------------------------------------------------ 写配置
write_config() {
  title "写入 sing-box 配置"

  local reality_in hy2_in anytls_in cdn_in inbounds
  # REALITY 握手目标: 默认偷别人(REALITY_DEST:443); 偷自己时指向本机 nginx(127.0.0.1:SELFSTEAL_PORT)
  local r_sni r_hs_server r_hs_port
  if [[ "${SELFSTEAL_ENABLED:-0}" == "1" && -n "${SELFSTEAL_DOMAIN:-}" ]]; then
    r_sni="${SELFSTEAL_DOMAIN}"
    r_hs_server="127.0.0.1"
    r_hs_port="${SELFSTEAL_PORT}"
  else
    r_sni="${REALITY_DEST}"
    r_hs_server="${REALITY_DEST}"
    r_hs_port="443"
  fi
  reality_in="$(cat <<EOF
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "::",
      "listen_port": ${REALITY_PORT},
      "users": [
        { "uuid": "${UUID}", "flow": "xtls-rprx-vision" }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${r_sni}",
        "reality": {
          "enabled": true,
          "handshake": { "server": "${r_hs_server}", "server_port": ${r_hs_port} },
          "private_key": "${REALITY_PRIVATE}",
          "short_id": ["${SHORT_ID}"]
        }
      }
    }
EOF
)"

  hy2_in="$(cat <<EOF
    {
      "type": "hysteria2",
      "tag": "hy2",
      "listen": "::",
      "listen_port": ${HY2_PORT},
      "obfs": {
        "type": "salamander",
        "password": "${HY2_OBFS_PASS}"
      },
      "users": [
        { "password": "${HY2_PASS}" }
      ],
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "certificate_path": "${SB_CERT}",
        "key_path": "${SB_KEY}"
      }
    }
EOF
)"

  if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
    anytls_in="$(cat <<EOF
    {
      "type": "anytls",
      "tag": "anytls",
      "listen": "::",
      "listen_port": ${ANYTLS_PORT},
      "users": [
        { "name": "bwg", "password": "${ANYTLS_PASS}" }
      ],
      "padding_scheme": [
        "stop=8",
        "0=30-30",
        "1=100-400",
        "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
        "3=9-9,500-1000",
        "4=500-1000",
        "5=500-1000",
        "6=500-1000",
        "7=500-1000"
      ],
      "tls": {
        "enabled": true,
        "alpn": ["h2", "http/1.1"],
        "certificate_path": "${SB_CERT}",
        "key_path": "${SB_KEY}"
      }
    }
EOF
)"
  fi

  if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
    inbounds="${anytls_in},
${hy2_in}"
  else
    inbounds="${reality_in},
${hy2_in}"
  fi

  if [[ "${CDN_ENABLED:-0}" == "1" ]]; then
    cdn_in="$(cat <<EOF
    {
      "type": "vless",
      "tag": "vless-ws-cdn",
      "listen": "::",
      "listen_port": ${CDN_PORT},
      "users": [
        { "uuid": "${UUID}" }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${CDN_DOMAIN}",
        "certificate_path": "${SB_CDN_CERT}",
        "key_path": "${SB_CDN_KEY}"
      },
      "transport": {
        "type": "ws",
        "path": "${CDN_PATH}"
      }
    }
EOF
)"
    inbounds="${inbounds},
${cdn_in}"
  fi

  cat > "${SB_CONF}" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
${inbounds}
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ]
}
EOF
  if ! "${SB_BIN}" check -c "${SB_CONF}"; then
    error "配置校验失败"; exit 1
  fi
  info "配置校验通过"
}

# ------------------------------------------------------------------ systemd
setup_service() {
  title "注册 systemd 服务"
  cat > "${SB_SERVICE}" <<EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
ExecStart=${SB_BIN} run -c ${SB_CONF}
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable sing-box >/dev/null 2>&1
  systemctl restart sing-box
  sleep 1
  if systemctl is-active --quiet sing-box; then
    info "sing-box 已启动并设为开机自启"
  else
    error "sing-box 启动失败, 查看: journalctl -u sing-box -e"
    exit 1
  fi
}

# ------------------------------------------------------------------ 防火墙
open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
      ufw allow "${ANYTLS_PORT}"/tcp >/dev/null 2>&1 || true
      info "ufw 已放行 ${ANYTLS_PORT}/tcp (AnyTLS)"
    else
      ufw allow "${REALITY_PORT}"/tcp >/dev/null 2>&1 || true
      info "ufw 已放行 ${REALITY_PORT}/tcp (REALITY)"
    fi
    ufw allow "${HY2_PORT}"/udp >/dev/null 2>&1 || true
    info "ufw 已放行 ${HY2_PORT}/udp (Hysteria2)"
    if [[ "${CDN_ENABLED:-0}" == "1" ]]; then
      open_cloudflare_origin_firewall
    fi
  fi
}

open_cloudflare_origin_firewall() {
  local cf4 cf6 cidr ok=0
  cf4="$(curl -fsSL https://www.cloudflare.com/ips-v4 2>/dev/null || true)"
  cf6="$(curl -fsSL https://www.cloudflare.com/ips-v6 2>/dev/null || true)"

  if [[ -z "${cf4}${cf6}" ]]; then
    warn "获取 Cloudflare IP 段失败, 未开放 ${CDN_PORT}/tcp; 请稍后重试或手动配置回源白名单"
    return 0
  fi

  # 移除旧的全网放行规则，改为仅允许 Cloudflare 回源。
  ufw --force delete allow "${CDN_PORT}"/tcp >/dev/null 2>&1 || true

  while IFS= read -r cidr; do
    [[ -z "${cidr}" ]] && continue
    ufw allow proto tcp from "${cidr}" to any port "${CDN_PORT}" >/dev/null 2>&1 || true
    ok=1
  done <<< "${cf4}"

  while IFS= read -r cidr; do
    [[ -z "${cidr}" ]] && continue
    ufw allow proto tcp from "${cidr}" to any port "${CDN_PORT}" >/dev/null 2>&1 || true
    ok=1
  done <<< "${cf6}"

  if [[ "${ok}" == "1" ]]; then
    info "ufw 已将 ${CDN_PORT}/tcp 限定为 Cloudflare 回源 IP 白名单"
  fi
}

print_ufw_hint() {
  echo
  title "可选: 开启 UFW 防火墙"
  echo "脚本不会自动启用 ufw, 避免误锁 SSH。建议你确认 SSH 端口后手动执行:"
  echo
  echo "  apt-get update && apt-get install -y ufw"
  echo "  ufw allow OpenSSH"
  echo "  # 如果 SSH 不是 22 端口, 改用: ufw allow <你的SSH端口>/tcp"
  if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
    echo "  ufw allow ${ANYTLS_PORT}/tcp   # AnyTLS"
  else
    echo "  ufw allow ${REALITY_PORT}/tcp   # REALITY"
  fi
  echo "  ufw allow ${HY2_PORT}/udp   # Hysteria2"
  if [[ "${CDN_ENABLED:-0}" == "1" ]]; then
    echo "  # CDN origin ${CDN_PORT}/tcp 建议只允许 Cloudflare IP 段, 可先运行: bash $0 cdn"
  fi
  echo "  ufw default deny incoming"
  echo "  ufw default allow outgoing"
  echo "  ufw enable"
  echo "  ufw status verbose"
}

# ------------------------------------------------------------------ 输出链接
build_links() {
  local name="${1:-Node}"
  # 偷自己时, REALITY 的 SNI 必须是自己的域名; 地址仍用 IP 以求稳健 (客户端连 IP:443 + SNI=域名)
  local r_sni="${REALITY_DEST}"
  if [[ "${SELFSTEAL_ENABLED:-0}" == "1" && -n "${SELFSTEAL_DOMAIN:-}" ]]; then
    r_sni="${SELFSTEAL_DOMAIN}"
  fi
  VLESS_LINK="vless://${UUID}@${SERVER_IP}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${r_sni}&fp=chrome&pbk=${REALITY_PUBLIC}&sid=${SHORT_ID}&type=tcp#${name}-REALITY"
  HY2_LINK="hysteria2://${HY2_PASS}@${SERVER_IP}:${HY2_PORT}?insecure=1&sni=${HY2_SNI}&obfs=salamander&obfs-password=${HY2_OBFS_PASS}#${name}-HY2"
  CDN_LINK=""
  if [[ "${CDN_ENABLED:-0}" == "1" && -n "${CDN_DOMAIN:-}" ]]; then
    local encpath="${CDN_PATH//\//%2F}"
    CDN_LINK="vless://${UUID}@${CDN_DOMAIN}:443?encryption=none&security=tls&sni=${CDN_DOMAIN}&fp=chrome&type=ws&host=${CDN_DOMAIN}&path=${encpath}#${name}-CDN"
  fi
}

print_info() {
  build_links "BWG"
  {
    echo "================= 节点信息 ================="
    echo
    if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
      echo "【1】AnyTLS  (TCP 主线, 替代 REALITY)"
      echo "  地址 Address : ${SERVER_IP}"
      echo "  端口 Port    : ${ANYTLS_PORT}"
      echo "  密码 Password: ${ANYTLS_PASS}"
      echo "  SNI          : ${HY2_SNI}"
      echo "  跳过证书验证 : 是 (insecure / skip-cert-verify)"
      echo "  导入方式     : 使用 clash.yaml 或 singbox-client.json (AnyTLS 暂无通用分享链接)"
    else
      echo "【1】VLESS + REALITY  (主线, TCP, 最稳, 抗封锁)"
      echo "  地址 Address : ${SERVER_IP}"
      echo "  端口 Port    : ${REALITY_PORT}"
      echo "  UUID         : ${UUID}"
      echo "  Flow         : xtls-rprx-vision"
      if [[ "${SELFSTEAL_ENABLED:-0}" == "1" && -n "${SELFSTEAL_DOMAIN:-}" ]]; then
        echo "  REALITY 模式 : 偷自己 (dest=本机 nginx, SNI=${SELFSTEAL_DOMAIN})"
        echo "  SNI/域名     : ${SELFSTEAL_DOMAIN}"
      else
        echo "  REALITY 模式 : 偷别人 (dest=${REALITY_DEST})"
        echo "  SNI/伪装域名 : ${REALITY_DEST}"
      fi
      echo "  PublicKey    : ${REALITY_PUBLIC}"
      echo "  ShortId      : ${SHORT_ID}"
      echo "  指纹 fp      : chrome"
      echo "  分享链接     : ${VLESS_LINK}"
    fi
    echo
    echo "【2】Hysteria2 + Salamander  (备线, UDP, 晚高峰高速)"
    echo "  地址 Address : ${SERVER_IP}"
    echo "  端口 Port    : ${HY2_PORT}"
    echo "  密码 Password: ${HY2_PASS}"
    echo "  OBFS         : salamander"
    echo "  OBFS 密码    : ${HY2_OBFS_PASS}"
    echo "  SNI          : ${HY2_SNI}"
    echo "  跳过证书验证 : 是 (insecure / allowInsecure)"
    echo "  分享链接     : ${HY2_LINK}"
    echo
    if [[ -n "${CDN_LINK}" ]]; then
      echo "【3】VLESS + WS + TLS (Cloudflare CDN, 隐藏真实 IP)"
      echo "  域名 Domain  : ${CDN_DOMAIN}  (需橙云代理)"
      echo "  端口 Port    : 443  (连 CF 边缘, origin 实际 ${CDN_PORT})"
      echo "  UUID         : ${UUID}"
      echo "  传输 Network : ws"
      echo "  路径 Path    : ${CDN_PATH}"
      echo "  Host/SNI     : ${CDN_DOMAIN}"
      echo "  分享链接     : ${CDN_LINK}"
      echo
    fi
    echo "============================================"
  } | tee "${SB_INFO}"

  if command -v qrencode >/dev/null 2>&1; then
    echo
    if [[ "${ANYTLS_ENABLED:-0}" != "1" ]]; then
      echo -e "${YELLOW}[VLESS-REALITY 二维码]${NC}"
      qrencode -t ANSIUTF8 "${VLESS_LINK}"
    fi
    echo -e "${YELLOW}[Hysteria2 二维码]${NC}"
    qrencode -t ANSIUTF8 "${HY2_LINK}"
    if [[ -n "${CDN_LINK}" ]]; then
      echo -e "${YELLOW}[CDN 二维码]${NC}"
      qrencode -t ANSIUTF8 "${CDN_LINK}"
    fi
  fi
  echo
  info "信息已保存到: ${SB_INFO}"
  gen_subscriptions
}

# ------------------------------------------------------------------ 订阅文件
gen_subscriptions() {
  build_links "BWG"
  mkdir -p "${SB_SUB_DIR}"

  # 1) 通用 base64 订阅 (v2rayN / NekoBox 可作为订阅内容/链接导入)
  local links="${HY2_LINK}"
  if [[ "${ANYTLS_ENABLED:-0}" != "1" ]]; then
    links="${VLESS_LINK}
${links}"
  fi
  [[ -n "${CDN_LINK}" ]] && links="${links}
${CDN_LINK}"
  printf '%s\n' "${links}" | base64 -w0 > "${SB_SUB_DIR}/base64.txt" 2>/dev/null || \
    printf '%s\n' "${links}" | base64 | tr -d '\n' > "${SB_SUB_DIR}/base64.txt"

  # 2) Clash.Meta / mihomo 配置
  gen_clash_yaml > "${SB_SUB_DIR}/clash.yaml"

  # 3) sing-box 客户端配置
  gen_singbox_client > "${SB_SUB_DIR}/singbox-client.json"

  info "订阅文件已生成于: ${SB_SUB_DIR}/"
  echo "    - base64.txt          (v2rayN/NekoBox 订阅内容)"
  echo "    - clash.yaml          (Clash.Meta / mihomo / Clash Verge)"
  echo "    - singbox-client.json (sing-box 客户端)"
  if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
    echo "    注: AnyTLS 暂无通用分享链接, 已写入 clash.yaml 与 singbox-client.json"
  fi
}

gen_clash_yaml() {
  local proxies names r_sni="${REALITY_DEST}"
  if [[ "${SELFSTEAL_ENABLED:-0}" == "1" && -n "${SELFSTEAL_DOMAIN:-}" ]]; then
    r_sni="${SELFSTEAL_DOMAIN}"
  fi
  if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
    proxies="  - { name: ANYTLS, type: anytls, server: ${SERVER_IP}, port: ${ANYTLS_PORT}, password: ${ANYTLS_PASS}, client-fingerprint: chrome, udp: true, idle-session-check-interval: 30, idle-session-timeout: 30, min-idle-session: 0, sni: ${HY2_SNI}, alpn: [ h2, http/1.1 ], skip-cert-verify: true }
  - { name: HY2, type: hysteria2, server: ${SERVER_IP}, port: ${HY2_PORT}, password: ${HY2_PASS}, obfs: salamander, obfs-password: ${HY2_OBFS_PASS}, sni: ${HY2_SNI}, skip-cert-verify: true, alpn: [ h3 ] }"
    names="ANYTLS, HY2"
  else
    proxies="  - { name: REALITY, type: vless, server: ${SERVER_IP}, port: ${REALITY_PORT}, uuid: ${UUID}, network: tcp, tls: true, udp: true, flow: xtls-rprx-vision, servername: ${r_sni}, client-fingerprint: chrome, reality-opts: { public-key: ${REALITY_PUBLIC}, short-id: ${SHORT_ID} } }
  - { name: HY2, type: hysteria2, server: ${SERVER_IP}, port: ${HY2_PORT}, password: ${HY2_PASS}, obfs: salamander, obfs-password: ${HY2_OBFS_PASS}, sni: ${HY2_SNI}, skip-cert-verify: true, alpn: [ h3 ] }"
    names="REALITY, HY2"
  fi
  if [[ -n "${CDN_LINK}" ]]; then
    proxies="${proxies}
  - { name: CDN, type: vless, server: ${CDN_DOMAIN}, port: 443, uuid: ${UUID}, network: ws, tls: true, udp: true, servername: ${CDN_DOMAIN}, client-fingerprint: chrome, ws-opts: { path: ${CDN_PATH}, headers: { Host: ${CDN_DOMAIN} } } }"
    names="${names}, CDN"
  fi

  cat <<EOF
# Clash.Meta / mihomo 配置 (Clash Verge / FlClash / Stash 可用)
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: true

dns:
  enable: true
  ipv6: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - '*.lan'
    - '*.local'
    - '+.pool.ntp.org'
    - 'time.*.com'
    - 'time.*.apple.com'
    - localhost.ptlogin2.qq.com
  nameserver:
    - https://223.5.5.5/dns-query
    - https://1.12.12.12/dns-query
  fallback:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query
  fallback-filter:
    geoip: true
    geoip-code: CN

proxies:
${proxies}

proxy-groups:
  - name: PROXY
    type: fallback
    url: http://www.gstatic.com/generate_204
    interval: 120
    proxies: [ ${names} ]

rules:
  # 局域网 / 私有地址直连 (避免路由器后台 / NAS / localhost 走代理)
  - GEOIP,private,DIRECT,no-resolve
  # AI 服务显式走代理 (放在国内直连之前, 防止误判, 保证出口稳定一致)
  - DOMAIN-SUFFIX,openai.com,PROXY
  - DOMAIN-SUFFIX,chatgpt.com,PROXY
  - DOMAIN-SUFFIX,oaistatic.com,PROXY
  - DOMAIN-SUFFIX,oaiusercontent.com,PROXY
  - DOMAIN-SUFFIX,anthropic.com,PROXY
  - DOMAIN-SUFFIX,claude.ai,PROXY
  - DOMAIN-SUFFIX,cursor.com,PROXY
  - DOMAIN-SUFFIX,cursor.sh,PROXY
  - DOMAIN-SUFFIX,cursor-cdn.com,PROXY
  - DOMAIN-SUFFIX,cursorapi.com,PROXY
  - GEOSITE,openai,PROXY
  # 广告拦截 (可选, 不需要可删掉这行)
  - GEOSITE,category-ads-all,REJECT
  # 国内域名 / IP 直连
  - GEOSITE,CN,DIRECT
  - GEOIP,CN,DIRECT
  # 其余走代理
  - MATCH,PROXY
EOF
}

gen_singbox_client() {
  local nodes tags default_out reality_out hy2_out anytls_out cdn_out r_sni="${REALITY_DEST}"
  if [[ "${SELFSTEAL_ENABLED:-0}" == "1" && -n "${SELFSTEAL_DOMAIN:-}" ]]; then
    r_sni="${SELFSTEAL_DOMAIN}"
  fi
  reality_out="$(cat <<EOF
    {
      "type": "vless",
      "tag": "REALITY",
      "server": "${SERVER_IP}",
      "server_port": ${REALITY_PORT},
      "uuid": "${UUID}",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "${r_sni}",
        "utls": { "enabled": true, "fingerprint": "chrome" },
        "reality": { "enabled": true, "public_key": "${REALITY_PUBLIC}", "short_id": "${SHORT_ID}" }
      }
    }
EOF
)"
  hy2_out="$(cat <<EOF
    {
      "type": "hysteria2",
      "tag": "HY2",
      "server": "${SERVER_IP}",
      "server_port": ${HY2_PORT},
      "password": "${HY2_PASS}",
      "obfs": { "type": "salamander", "password": "${HY2_OBFS_PASS}" },
      "tls": { "enabled": true, "server_name": "${HY2_SNI}", "insecure": true, "alpn": ["h3"] }
    }
EOF
)"
  if [[ "${ANYTLS_ENABLED:-0}" == "1" ]]; then
    anytls_out="$(cat <<EOF
    {
      "type": "anytls",
      "tag": "ANYTLS",
      "server": "${SERVER_IP}",
      "server_port": ${ANYTLS_PORT},
      "password": "${ANYTLS_PASS}",
      "idle_session_check_interval": "30s",
      "idle_session_timeout": "30s",
      "min_idle_session": 0,
      "tls": {
        "enabled": true,
        "server_name": "${HY2_SNI}",
        "insecure": true,
        "alpn": ["h2", "http/1.1"],
        "utls": { "enabled": true, "fingerprint": "chrome" }
      }
    }
EOF
)"
    nodes="${anytls_out},
${hy2_out}"
    tags="\"ANYTLS\", \"HY2\""
    default_out="ANYTLS"
  else
    nodes="${reality_out},
${hy2_out}"
    tags="\"REALITY\", \"HY2\""
    default_out="REALITY"
  fi

  if [[ -n "${CDN_LINK}" ]]; then
    cdn_out="$(cat <<EOF
    {
      "type": "vless",
      "tag": "CDN",
      "server": "${CDN_DOMAIN}",
      "server_port": 443,
      "uuid": "${UUID}",
      "tls": {
        "enabled": true,
        "server_name": "${CDN_DOMAIN}",
        "utls": { "enabled": true, "fingerprint": "chrome" }
      },
      "transport": { "type": "ws", "path": "${CDN_PATH}", "headers": { "Host": "${CDN_DOMAIN}" } }
    }
EOF
)"
    nodes="${nodes},
${cdn_out}"
    tags="${tags}, \"CDN\""
  fi

  cat <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "dns": {
    "servers": [
      { "tag": "remote", "address": "tls://8.8.8.8", "detour": "PROXY" },
      { "tag": "local", "address": "223.5.5.5", "detour": "direct" }
    ],
    "rules": [
      { "rule_set": "geosite-cn", "server": "local" }
    ],
    "final": "remote",
    "strategy": "prefer_ipv4"
  },
  "inbounds": [
    { "type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 2080 }
  ],
  "outbounds": [
    { "type": "selector", "tag": "PROXY", "outbounds": [ ${tags} ], "default": "${default_out}" },
${nodes},
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "ip_is_private": true, "outbound": "direct" },
      { "domain_suffix": ["openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com", "anthropic.com", "claude.ai", "cursor.com", "cursor.sh", "cursor-cdn.com", "cursorapi.com"], "outbound": "PROXY" },
      { "rule_set": ["geosite-cn", "geoip-cn"], "outbound": "direct" }
    ],
    "rule_set": [
      { "type": "remote", "tag": "geosite-cn", "format": "binary", "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs", "download_detour": "PROXY" },
      { "type": "remote", "tag": "geoip-cn", "format": "binary", "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs", "download_detour": "PROXY" }
    ],
    "final": "PROXY",
    "auto_detect_interface": true
  }
}
EOF
}

load_env() {
  if [[ -f "${SB_ENV}" ]]; then
    # shellcheck disable=SC1090
    . "${SB_ENV}"
    HY2_OBFS_PASS="${HY2_OBFS_PASS:-$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | cut -c1-24)}"
    ANYTLS_PASS="${ANYTLS_PASS:-$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | cut -c1-24)}"
    ANYTLS_ENABLED="${ANYTLS_ENABLED:-0}"
    if [[ "${ANYTLS_ENABLED}" == "1" ]]; then
      ANYTLS_PORT="${REALITY_PORT:-443}"
    else
      ANYTLS_PORT="${ANYTLS_PORT:-${REALITY_PORT:-443}}"
    fi
    SELFSTEAL_ENABLED="${SELFSTEAL_ENABLED:-0}"
    SELFSTEAL_DOMAIN="${SELFSTEAL_DOMAIN:-}"
    SELFSTEAL_PORT="${SELFSTEAL_PORT:-8553}"
    return 0
  fi
  return 1
}

# ------------------------------------------------------------------ 动作
do_install() {
  require_root; detect_os; detect_arch
  install_deps; ensure_time_sync; enable_bbr; install_singbox
  gen_params; gen_cert; write_config; setup_service; open_firewall
  if ! prompt_selfsteal_default; then
    print_info
  fi
  print_ufw_hint
  echo
  info "全部完成! 把上面的分享链接导入客户端即可。"
}

prompt_selfsteal_default() {
  title "默认推荐: 开启 REALITY 偷自己"
  echo "如果你有一个域名已解析到本机 IP (${SERVER_IP}), 建议现在开启偷自己作为主线。"
  echo "这样 SNI / IP / 证书 / 地理位置完全自洽, 抗主动探测能力最好。"
  echo
  read -rp "现在配置偷自己? [Y/n] " ans
  if [[ "${ans:-Y}" =~ ^[Nn]$ ]]; then
    warn "已跳过偷自己, 当前保持默认偷别人模式 (dest=${REALITY_DEST})"
    return 1
  fi

  do_selfsteal
  [[ "${SELFSTEAL_ENABLED:-0}" == "1" ]]
}

do_info() {
  require_root
  if ! load_env; then error "未找到节点信息, 请先安装"; exit 1; fi
  print_info
}

do_add_cdn() {
  require_root
  if ! load_env; then error "未找到节点, 请先安装 (菜单 1)"; exit 1; fi

  title "添加 / 更新 Cloudflare CDN 节点"
  echo "前提: 你有一个域名, 已在 Cloudflare 添加 A 记录指向本机 IP (${SERVER_IP}),"
  echo "      并开启橙云代理 (Proxied), SSL/TLS 加密模式设为 Full。"
  echo
  read -rp "请输入你的域名 (如 cdn.example.com): " dom
  dom="$(echo "${dom}" | tr -d ' ')"
  if [[ -z "${dom}" ]]; then error "域名不能为空"; exit 1; fi

  CDN_DOMAIN="${dom}"
  CDN_PATH="${CDN_PATH:-/$(openssl rand -hex 6)}"
  CDN_PORT="${CDN_PORT:-8443}"
  CDN_ENABLED=1

  gen_cdn_cert
  save_env
  write_config
  systemctl restart sing-box
  open_firewall
  sleep 1
  if systemctl is-active --quiet sing-box; then
    info "CDN 节点已启用"
  else
    error "重启失败, 查看: journalctl -u sing-box -e"; exit 1
  fi

  echo
  warn "请在 Cloudflare 完成以下设置 (很重要):"
  echo "  1. DNS: ${CDN_DOMAIN} → A记录 → ${SERVER_IP}, 代理状态=已代理(橙云)"
  echo "  2. SSL/TLS → 概述 → 加密模式选 [Full] (完全, 非严格)"
  echo "  3. 等待 1-2 分钟 DNS 生效后即可使用"
  echo
  print_info
}

do_remove_cdn() {
  require_root
  if ! load_env; then error "未找到节点"; exit 1; fi
  CDN_ENABLED=0; CDN_DOMAIN=""; CDN_PATH=""
  save_env
  rm -f "${SB_CDN_CERT}" "${SB_CDN_KEY}"
  write_config
  systemctl restart sing-box
  info "CDN 节点已移除"
}

do_subs() {
  require_root
  if ! load_env; then error "未找到节点, 请先安装"; exit 1; fi
  gen_subscriptions
  echo
  title "base64 订阅内容 (复制到 v2rayN/NekoBox 的 '从剪贴板导入订阅')"
  cat "${SB_SUB_DIR}/base64.txt"; echo
}

do_enable_anytls() {
  require_root
  if ! load_env; then error "未找到节点, 请先安装"; exit 1; fi
  ensure_time_sync
  ANYTLS_ENABLED=1
  ANYTLS_PORT="${REALITY_PORT:-443}"
  SELFSTEAL_ENABLED=0
  save_env
  write_config
  systemctl restart sing-box
  open_firewall
  sleep 1
  if systemctl is-active --quiet sing-box; then
    info "AnyTLS 已启用 (${ANYTLS_PORT}/tcp), REALITY 已停止监听"
  else
    error "sing-box 启动失败, 查看: journalctl -u sing-box -e"; exit 1
  fi
  print_info
}

do_disable_anytls() {
  require_root
  if ! load_env; then error "未找到节点"; exit 1; fi
  ensure_time_sync
  ANYTLS_ENABLED=0
  ANYTLS_PORT="${REALITY_PORT:-443}"
  save_env
  write_config
  systemctl restart sing-box
  info "AnyTLS 已关闭, REALITY 已恢复监听 ${REALITY_PORT}/tcp"
  print_info
}

# ------------------------------------------------------------------ 偷自己 (steal-yourself)
do_selfsteal() {
  require_root
  if ! load_env; then error "未找到节点, 请先安装 (菜单 1)"; exit 1; fi
  ensure_time_sync

  title "开启 REALITY 偷自己模式 (本机 nginx + Let's Encrypt 真证书)"
  echo "原理: REALITY 仍独占公网 0.0.0.0:443; 本机 nginx 仅监听回环"
  echo "      127.0.0.1:${SELFSTEAL_PORT}, 用你域名的正式证书提供一个真实小站。"
  echo "      REALITY 把握手转发给本机 nginx => 探测者看到真站+有效证书, IP/SNI/证书/地理位置全自洽。"
  echo
  echo "前提: 域名已添加 A 记录解析到本机公网 IP (${SERVER_IP}), 且 80 端口未被占用/未被封。"
  echo
  read -rp "请输入你的域名 (如 vps.example.com): " dom
  dom="$(echo "${dom}" | tr -d ' ')"
  if [[ -z "${dom}" ]]; then error "域名不能为空"; exit 1; fi
  SELFSTEAL_DOMAIN="${dom}"
  ANYTLS_ENABLED=0
  ANYTLS_PORT="${REALITY_PORT:-443}"
  SELFSTEAL_PORT="${SELFSTEAL_PORT:-8553}"
  # 防止与 CDN 端口冲突
  if [[ "${SELFSTEAL_PORT}" == "${CDN_PORT:-8443}" ]]; then
    SELFSTEAL_PORT=8553
  fi

  warn "请确认 ${SELFSTEAL_DOMAIN} 已解析到 ${SERVER_IP} (DNS 未生效会导致签证书失败)"
  read -rp "已确认解析? 继续? [y/N] " ans
  [[ "${ans:-N}" =~ ^[Yy]$ ]] || { info "已取消"; return; }

  # 1) 依赖 (nginx + acme.sh 所需的 socat/cron)
  title "安装 nginx / socat / cron"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y nginx socat cron >/dev/null 2>&1
  info "依赖安装完成"

  # 2) acme.sh
  local acme="${HOME}/.acme.sh/acme.sh"
  if [[ ! -x "${acme}" ]]; then
    title "安装 acme.sh"
    curl -fsSL https://get.acme.sh | sh >/dev/null 2>&1 || true
  fi
  if [[ ! -x "${acme}" ]]; then
    error "acme.sh 安装失败, 请检查网络后重试"; exit 1
  fi
  "${acme}" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true

  # 3) 签发证书 (standalone 需独占 80 端口; 先停 nginx, 防止 apt 装好后默认占用 80)
  title "申请 Let's Encrypt 证书 (standalone:80)"
  systemctl stop nginx 2>/dev/null || true
  if ! "${acme}" --issue -d "${SELFSTEAL_DOMAIN}" --standalone --keylength ec-256 >/dev/null 2>&1; then
    error "证书签发失败! 常见原因: 域名未解析到本机 / 80 端口被占用或被运营商封锁。"
    error "请确认 'dig +short ${SELFSTEAL_DOMAIN}' 返回 ${SERVER_IP}, 且 80 端口可用后重试。"
    exit 1
  fi
  # 安装证书到固定路径, 并设置续期后自动 reload nginx 与 sing-box
  "${acme}" --install-cert -d "${SELFSTEAL_DOMAIN}" --ecc \
    --fullchain-file "${SB_SELF_CERT}" \
    --key-file "${SB_SELF_KEY}" \
    --reloadcmd "systemctl reload nginx; systemctl restart sing-box" >/dev/null 2>&1
  chmod 600 "${SB_SELF_KEY}"
  info "证书已签发并安装 (自动续期已配置)"

  # 4) 伪装站点内容 (真实感个人主页, 全内联无外链, 不依赖任何 CDN/字体)
  mkdir -p "${SB_SELF_WWW}"
  cat > "${SB_SELF_WWW}/index.html" <<'SELFSTEAL_HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Daan Visser</title>
<style>
  :root { --bg:#0f1115; --card:#171a21; --fg:#e7e9ee; --muted:#9aa3b2; --accent:#6ea8fe; }
  * { box-sizing:border-box; }
  body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center;
         background:var(--bg); color:var(--fg);
         font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;
         line-height:1.6; padding:24px; }
  .card { width:100%; max-width:640px; background:var(--card); border:1px solid #232733;
          border-radius:16px; padding:40px; }
  .avatar { width:72px; height:72px; border-radius:50%; background:linear-gradient(135deg,#6ea8fe,#9b8cff);
            display:flex; align-items:center; justify-content:center; font-size:28px; font-weight:700; color:#0f1115; }
  h1 { margin:20px 0 4px; font-size:26px; }
  .role { color:var(--muted); margin:0 0 20px; font-size:15px; }
  p { color:#c7cdd9; margin:0 0 16px; }
  .links { display:flex; flex-wrap:wrap; gap:12px; margin-top:24px; }
  .links a { color:var(--accent); text-decoration:none; border:1px solid #2a3140; padding:8px 14px;
             border-radius:10px; font-size:14px; transition:.15s; }
  .links a:hover { border-color:var(--accent); }
  footer { margin-top:28px; color:var(--muted); font-size:13px; border-top:1px solid #232733; padding-top:16px; }
</style>
</head>
<body>
  <main class="card">
    <div class="avatar">DV</div>
    <h1>Daan Visser</h1>
    <p class="role">Software engineer &amp; backend developer</p>
    <p>Hi, I'm Daan — a developer based in Amsterdam. I work mostly on distributed systems,
       APIs and a bit of infrastructure. This is my small corner of the web where I keep notes
       and the occasional side project.</p>
    <p>Currently tinkering with self-hosting, networking and home-lab automation.</p>
    <div class="links">
      <a href="/blog/">Blog</a>
      <a href="/projects/">Projects</a>
      <a href="/about/">About</a>
      <a href="mailto:hello@example.com">Contact</a>
    </div>
    <footer>Amsterdam, Netherlands · © 2026 Daan Visser</footer>
  </main>
</body>
</html>
SELFSTEAL_HTML

  # 5) nginx 仅监听回环, 不碰公网 80/443
  title "部署 nginx 伪装站 (仅监听 127.0.0.1:${SELFSTEAL_PORT})"
  # 禁用 Debian/Ubuntu 默认站点 (它会占用公网 80, 留着会暴露默认页)
  rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
  cat > "${SB_SELF_NGINX}" <<EOF
server {
    listen 127.0.0.1:${SELFSTEAL_PORT} ssl;
    http2 on;
    server_name ${SELFSTEAL_DOMAIN};

    ssl_certificate     ${SB_SELF_CERT};
    ssl_certificate_key ${SB_SELF_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;

    root  ${SB_SELF_WWW};
    index index.html;

    location / {
        try_files \$uri \$uri/ /index.html;
    }
}
EOF
  if ! nginx -t >/dev/null 2>&1; then
    error "nginx 配置校验失败:"; nginx -t; exit 1
  fi
  systemctl enable nginx >/dev/null 2>&1 || true
  systemctl restart nginx
  info "nginx 伪装站已就绪"

  # 6) 切换 REALITY 到偷自己, 重写配置并重启
  SELFSTEAL_ENABLED=1
  save_env
  write_config
  systemctl restart sing-box
  sleep 1
  if systemctl is-active --quiet sing-box; then
    info "REALITY 已切换为偷自己模式 (SNI=${SELFSTEAL_DOMAIN})"
  else
    error "sing-box 启动失败, 查看: journalctl -u sing-box -e"; exit 1
  fi

  echo
  warn "后续提示:"
  echo "  - 证书由 acme.sh 自动续期, 续期后会自动 reload nginx 与 sing-box。"
  echo "  - 用浏览器访问 https://${SELFSTEAL_DOMAIN} 应看到一个正常的小站 (说明伪装生效)。"
  echo "  - 关闭偷自己: bash $0 unself (REALITY 会回退到偷别人模式)。"
  echo
  print_info
}

do_unselfsteal() {
  require_root
  if ! load_env; then error "未找到节点"; exit 1; fi
  SELFSTEAL_ENABLED=0
  save_env
  # 关闭并清理 nginx 伪装站 (保留已签发证书, 便于将来再次启用)
  if [[ -f "${SB_SELF_NGINX}" ]]; then
    rm -f "${SB_SELF_NGINX}"
    if command -v nginx >/dev/null 2>&1; then
      nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
    fi
  fi
  write_config
  systemctl restart sing-box
  info "偷自己模式已关闭, REALITY 已回退到偷别人模式 (dest=${REALITY_DEST})"
}

do_restart() {
  require_root
  if load_env; then
    save_env
    write_config
  fi
  systemctl restart sing-box && info "已重启"
}
do_status()  { require_root; systemctl status sing-box --no-pager || true; }
do_log()     { require_root; journalctl -u sing-box -n 50 --no-pager || true; }

do_update() {
  require_root; detect_arch
  systemctl stop sing-box 2>/dev/null || true
  install_singbox
  if load_env; then
    save_env
    write_config
  fi
  systemctl start sing-box
  info "sing-box 已更新并重启"
}

do_uninstall() {
  require_root
  read -rp "确认卸载 sing-box 及全部配置? [y/N] " ans
  [[ "${ans:-N}" =~ ^[Yy]$ ]] || { info "已取消"; return; }
  systemctl stop sing-box 2>/dev/null || true
  systemctl disable sing-box 2>/dev/null || true
  rm -f "${SB_SERVICE}"; systemctl daemon-reload
  # 清理偷自己的 nginx 伪装站 (保留已安装的 nginx 本体)
  if [[ -f "${SB_SELF_NGINX}" ]]; then
    rm -f "${SB_SELF_NGINX}"
    command -v nginx >/dev/null 2>&1 && { nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true; }
  fi
  rm -rf "${SB_DIR}" "${SB_BIN}" "${SB_SELF_WWW}"
  info "已卸载完成"
}

# ------------------------------------------------------------------ 菜单
menu() {
  clear
  echo -e "${BLUE}"
  echo "  ┌──────────────────────────────────────────┐"
  echo "  │   sing-box 翻墙节点管理脚本               │"
  echo "  │  REALITY + HY2 | optional CDN / AnyTLS    │"
  echo "  └──────────────────────────────────────────┘"
  echo -e "${NC}"
  echo "   1) 安装 / 重新安装节点"
  echo "   2) 查看节点信息 + 二维码"
  echo "   3) 添加 / 更新 Cloudflare CDN 节点 (隐藏真实 IP)"
  echo "   4) 移除 CDN 节点"
  echo "   5) 切换到 AnyTLS (443/tcp, 替代 REALITY)"
  echo "   6) 切回 REALITY (443/tcp)"
  echo "   7) 开启 REALITY 偷自己 (本机 nginx + 真证书, 抗探测天花板)"
  echo "   8) 关闭 REALITY 偷自己 (回退偷别人)"
  echo "   9) 生成客户端订阅文件 (Clash / sing-box / base64)"
  echo "  10) 重启 sing-box"
  echo "  11) 查看运行状态"
  echo "  12) 查看日志"
  echo "  13) 更新 sing-box 内核"
  echo "  14) 卸载"
  echo "   0) 退出"
  echo
  read -rp "请选择: " choice
  case "${choice}" in
    1)  do_install ;;
    2)  do_info ;;
    3)  do_add_cdn ;;
    4)  do_remove_cdn ;;
    5)  do_enable_anytls ;;
    6)  do_disable_anytls ;;
    7)  do_selfsteal ;;
    8)  do_unselfsteal ;;
    9)  do_subs ;;
    10) do_restart ;;
    11) do_status ;;
    12) do_log ;;
    13) do_update ;;
    14) do_uninstall ;;
    0)  exit 0 ;;
    *)  warn "无效选择" ;;
  esac
}

# ------------------------------------------------------------------ 入口
main() {
  case "${1:-menu}" in
    install)    do_install ;;
    info)       do_info ;;
    cdn)        do_add_cdn ;;
    rmcdn)      do_remove_cdn ;;
    anytls)     do_enable_anytls ;;
    rmanytls)   do_disable_anytls ;;
    self)       do_selfsteal ;;
    unself)     do_unselfsteal ;;
    sub|subs)   do_subs ;;
    restart)    do_restart ;;
    status)     do_status ;;
    log)        do_log ;;
    update)     do_update ;;
    uninstall)  do_uninstall ;;
    menu|"")    menu ;;
    *) echo "用法: $0 [install|info|cdn|rmcdn|anytls|rmanytls|self|unself|sub|restart|status|log|update|uninstall]"; exit 1 ;;
  esac
}

main "$@"
