#!/usr/bin/env bash
# Alpine Linux 3.19+ / OpenRC or Debian 13 / systemd.
if [ -z "${BASH_VERSION:-}" ]; then
    echo '请用 bash vps-harden.sh 启动。Alpine 可先执行 apk add --no-cache bash。' >&2
    exit 1
fi

CONFIG=/etc/ssh/sshd_config
INIT=openrc
JAIL=/etc/fail2ban/jail.d/zz-vps-harden.local
LEGACY_ACTION=/etc/fail2ban/action.d/vps-iptables-legacy.conf
BASE=/var/lib/vps-harden
TCPFIT_URL=https://raw.githubusercontent.com/Kylin010/tcpfit/main/tcpfit.sh
TCPFIT_SHA256=8331cc40950229a3280ce32406330a85b1a3d21ba398a4db3dc7e25c39783741

fail() { printf '\n[停止] %s\n' "$*" >&2; exit 1; }
confirm() {
    local answer
    read -r -p "$1 [y/N] " answer || return 1
    [[ $answer == [Yy] || ${answer,,} == yes ]]
}

detect_platform() {
    local version
    if [[ -r /etc/alpine-release && -d /run/openrc ]]; then
        version=$(cat /etc/alpine-release)
        [[ $(apk version -t "$version" 3.19) != '<' ]] || fail '需要 Alpine Linux 3.19 或更新版本。'
        INIT=openrc
        PLATFORM="Alpine $version / OpenRC"
    elif [[ -r /etc/os-release ]] && (source /etc/os-release && [[ ${ID:-} == debian && ${VERSION_ID:-} == 13 ]]); then
        [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null &&
            command -v apt-get >/dev/null || fail 'Debian 13 需要 systemd 和 APT。'
        INIT=systemd
        PLATFORM='Debian 13 / systemd'
    else
        fail '仅支持 Alpine 3.19+ / OpenRC 和 Debian 13 / systemd。'
    fi
}

install_packages() {
    local pkg missing=()
    if [[ $INIT == systemd ]]; then
        for pkg in "$@"; do
            [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) == 'install ok installed' ]] || missing+=("$pkg")
        done
        if ((${#missing[@]})); then
            if [[ ${APT_READY:-no} != yes ]]; then
                apt-get update || fail '无法更新 Debian 软件源。'
                APT_READY=yes
            fi
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" ||
                fail '安装失败，请检查 Debian 13 软件源。'
        fi
        return 0
    fi
    for pkg in "$@"; do
        apk info -e "$pkg" >/dev/null || missing+=("$pkg")
    done
    if ((${#missing[@]})); then
        apk add --no-cache "${missing[@]}" || fail '安装失败，请检查对应 Alpine 版本的 main 和 community 软件源。'
    fi
}

manage_service() {
    local name=$1 op=$2
    if [[ $INIT == systemd ]]; then
        [[ $name != sshd ]] || name=ssh
        case $op in
            status) systemctl is-active --quiet "$name.service" ;;
            enabled) systemctl is-enabled --quiet "$name.service" ;;
            *) systemctl "$op" "$name.service" ;;
        esac
    else
        case $op in
            enabled) [[ -L /etc/runlevels/default/$name ]] ;;
            enable) rc-update add "$name" default ;;
            disable) rc-update del "$name" default ;;
            *) rc-service "$name" "$op" ;;
        esac
    fi
}

# OpenSSH uses the first value for most directives but accumulates Port.
ports() { awk 'tolower($1)=="port" {print $2}' | sort -nu | paste -sd, -; }
option() { awk -v key="$1" 'tolower($1)==key {print $2}' <<< "$EFFECTIVE"; }

check_layout() {
    local file=$1 line child
    [[ -f $file && ! -L $file ]] || fail "不支持链接或非普通文件 $file"
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%%#*}
        local name value more
        read -r name value more <<< "${line/=/ }"
        case ${name,,} in
            match) fail "$file 有 Match 条件，请手动核对各用户的认证策略。" ;;
            include)
                [[ $file == "$CONFIG" && $value == '/etc/ssh/sshd_config.d/*.conf' && -z $more ]] ||
                    fail "请手动检查非标准 Include 配置 $file"
                for child in /etc/ssh/sshd_config.d/*.conf; do
                    [[ -e $child ]] || continue
                    check_layout "$child"
                done ;;
            port) [[ $file == "$CONFIG" ]] || fail "请先将 $file 的 Port 迁移至主配置。" ;;
            listenaddress)
                [[ ! $value =~ ^(\[.*\]|[^:]+):[0-9]+$ ]] || fail 'ListenAddress 绑定了固定端口。' ;;
        esac
    done < "$file"
}

ssh_preflight() {
    if [[ $INIT == systemd ]]; then
        if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket; then
            fail 'ssh.socket 正在运行或已启用，请先在控制台确认已切换到独立的 ssh.service。'
        fi
        if [[ -f /etc/default/ssh ]] && grep -E '^[[:space:]]*SSHD_OPTS=' /etc/default/ssh |
            grep -Evq "^[[:space:]]*SSHD_OPTS=[[:space:]]*(\"\"|'')?[[:space:]]*(#.*)?$"; then
            fail '发现自定义 SSHD_OPTS，请先核对 /etc/default/ssh。'
        fi
    elif [[ -f /etc/conf.d/sshd ]] && grep -Eq '^[[:space:]]*(cfgfile|command_args|SSHD_[A-Z_]+)=' /etc/conf.d/sshd; then
        fail '发现自定义 sshd 启动参数，请先核对 /etc/conf.d/sshd。'
    fi
    manage_service sshd status >/dev/null || fail '需要运行中的 OpenSSH 服务。'
    sshd -t
    EFFECTIVE=$(sshd -T)
    OLD_PORTS=$(ports <<< "$EFFECTIVE")
    [[ -n $OLD_PORTS ]] || fail '无法读取 SSH 端口。'
}

read_key() {
    local line kind blob info bits
    read -r -p '登录用户 [root] > ' LOGIN
    LOGIN=${LOGIN:-root}
    [[ $LOGIN =~ ^[a-z_][a-z0-9_-]*$ ]] && id "$LOGIN" >/dev/null || fail '无效的本地用户名。'
    if [[ $LOGIN == root ]]; then
        case $(option permitrootlogin) in
            yes|prohibit-password|without-password) ;;
            *) fail 'sshd 不允许 root 普通公钥登录，请改用已有管理员账户。' ;;
        esac
    fi
    case $(option authorizedkeysfile) in
        .ssh/authorized_keys|%h/.ssh/authorized_keys) ;;
        *) fail '请手动检查非标准 AuthorizedKeysFile。' ;;
    esac
    read -r -p '粘贴一整行 OpenSSH 公钥（.pub，切勿输入私钥）> ' line
    read -r kind blob _ <<< "$line"
    case $kind in
        ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
        *) fail '需要无额外选项的 OpenSSH 公钥。' ;;
    esac
    [[ $blob =~ ^[A-Za-z0-9+/]+=*$ ]] || fail '公钥编码无效。'
    PUBLIC_KEY="$kind $blob"
    info=$(ssh-keygen -E sha256 -lf - <<< "$PUBLIC_KEY") || fail 'ssh-keygen 无法解析此公钥。'
    read -r bits FINGERPRINT _ <<< "$info"
    [[ $kind != ssh-rsa || $bits -ge 2048 ]] || fail 'RSA 密钥长度需至少为 2048 位。'
    printf '目标用户  %s\n公钥指纹  %s\n' "$LOGIN" "$FINGERPRINT"
}

append_key() {
    # Run file operations as the target user, never as root inside another user's home.
    printf '%s\n' "$PUBLIC_KEY" | su -s /bin/sh -c '
        set -eu
        umask 077
        read -r kind blob
        cd "$HOME"
        [ ! -L .ssh ] && [ ! -L .ssh/authorized_keys ] || exit 1
        mkdir -p .ssh
        chmod 700 .ssh
        file=.ssh/authorized_keys
        [ ! -e "$file" ] || [ -f "$file" ] || exit 1
        touch "$file"
        chmod 600 "$file"
        if grep -Fq " $blob" "$file"; then
            echo "公钥已存在，保留原有密钥及其限制。"
        else
            printf "\n%s %s\n" "$kind" "$blob" >> "$file"
            echo "已追加公钥。回滚 SSH 配置时会保留此公钥。"
        fi
    ' "$LOGIN" || fail '写入失败，请检查用户家目录和 .ssh 权限。'
}

valid_port() { [[ $1 =~ ^[2-6][0-9]{4}$ ]] && ((10#$1 <= 65535)); }

choose_port() {
    local suggested listeners
    listeners=$(ss -Hltn | awk '$1=="LISTEN" {sub(/^.*:/,"",$4); print $4}')
    while :; do
        suggested=$((20000 + RANDOM % 12000))
        if ! grep -qx "$suggested" <<< "$listeners"; then break; fi
    done
    printf '原 SSH 端口  %s\n' "$OLD_PORTS"
    read -r -p "新端口 20000–65535 [$suggested] > " NEW_PORT
    NEW_PORT=${NEW_PORT:-$suggested}
    valid_port "$NEW_PORT" || fail '端口范围错误。'
    if [[ ,$OLD_PORTS, == *",$NEW_PORT,"* ]] || grep -qx "$NEW_PORT" <<< "$listeners"; then
        fail '端口已使用，请更换。'
    fi
    printf '请先在云安全组和本机防火墙放行 TCP %s，保留旧端口。\n' "$NEW_PORT"
    printf '本次会删除所有旧的 SSH 监听端口，并为所有用户关闭密码和键盘交互登录。\n'
    confirm '已放行新端口、核对指纹并准备好控制台救援？' || fail '已取消。'
}

write_ssh() {
    local phase=$1 port
    if [[ $phase == stage ]]; then
        for port in ${OLD_PORTS//,/ }; do printf 'Port %s\n' "$port"; done
    fi
    printf 'Port %s\nPubkeyAuthentication yes\n' "$NEW_PORT"
    if [[ $phase == final ]]; then
        printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nAuthenticationMethods publickey\n'
    fi
    awk -v phase="$phase" '{
        line=tolower($0); sub(/^[ \t]*/, "", line)
        if (line ~ /^(port|pubkeyauthentication)[ \t=]/) next
        if (phase=="final" && line ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|authenticationmethods)[ \t=]/) next
        print
    }' "$JOB/sshd_config"
}

validate_ssh() {
    local candidate=$1 expected=$2 parsed
    sshd -t -f "$candidate"
    parsed=$(sshd -T -f "$candidate")
    [[ $(ports <<< "$parsed") == "$expected" ]] || fail 'sshd 生效端口与计划不符。'
    grep -iqx 'pubkeyauthentication yes' <<< "$parsed" || fail '公钥认证未生效。'
    if [[ $expected == "$NEW_PORT" ]]; then
        local field
        for field in 'passwordauthentication no' 'kbdinteractiveauthentication no' 'authenticationmethods publickey'; do
            grep -iqx "$field" <<< "$parsed" || fail "SSH 配置未生效 $field"
        done
    fi
}

auth_records() {
    if [[ $INIT == systemd ]]; then
        journalctl --quiet --no-pager --since "@$LOG_START" -o short \
            _UID=0 SYSLOG_IDENTIFIER=vps-harden + _UID=0 _COMM=sshd + _UID=0 _COMM=sshd-session
    else
        cat "$AUTH_LOG"
    fi
}

probe_log() {
    local path i
    MARKER="vps-harden-$BASHPID-$RANDOM-$RANDOM"
    local facility
    facility=$(option syslogfacility)
    LOG_START=$(date +%s)
    logger -p "${facility,,}.info" -t vps-harden "$MARKER"
    if [[ $INIT == systemd ]]; then
        for i in {1..15}; do
            if auth_records | grep -F "$MARKER" >/dev/null; then return 0; fi
            sleep 0.2
        done
        fail '无法在 systemd journal 中读取认证日志，请检查 systemd-journald。'
    fi
    for i in {1..15}; do
        for path in /var/log/auth.log /var/log/secure /var/log/messages; do
            if [[ -f $path ]] && grep -Fq "$MARKER" "$path"; then
                AUTH_LOG=$path
                return
            fi
        done
        sleep 0.2
    done
    fail '未找到收到 AUTH 日志的本地文件。请检查 syslog 配置和日志级别。'
}

prepare_log() {
    if [[ $INIT == systemd ]]; then
        AUTH_LOG='systemd journal'
    elif [[ ! -S /dev/log ]] && ! rc-service syslog status >/dev/null 2>&1; then
        install_packages busybox-openrc
        rc-update add syslog boot
        rc-service syslog start
    fi
    probe_log
    printf '认证日志  %s\n' "$AUTH_LOG"
}

probe_iptables() {
    local suffix=${1:-} tool
    for tool in iptables ip6tables; do
        if [[ $tool == ip6tables ]] && ! grep -q . /proc/net/if_inet6 2>/dev/null; then continue; fi
        printf '检查 %s%s INPUT …\n' "$tool" "$suffix"
        "$tool$suffix" -S INPUT >/dev/null || return 1
    done
}

# Bit 12 of CapEff is CAP_NET_ADMIN. If /proc is unavailable, rely on the probes.
missing_net_admin() {
    local caps
    caps=$(awk '$1=="CapEff:" {print $2}' /proc/self/status 2>/dev/null) || return 1
    [[ $caps =~ ^[0-9a-fA-F]{4,}$ ]] && (( (16#${caps: -4} & 4096) == 0 ))
}

# Optional fallback packages must not abort the SSH-only path on APK failure.
ensure_tool() {
    command -v "$1" >/dev/null || apk add --no-cache "$2"
}

select_banaction() {
    if [[ $INIT == systemd ]]; then
        if nft -c "add table inet vps_check_$BASHPID"; then
            BANACTION=nftables-multiport
            return 0
        fi
        printf '无法使用 nftables，请检查 CAP_NET_ADMIN 权限及内核的 inet 表支持。\n' >&2
        return 1
    fi
    if probe_iptables; then
        BANACTION=iptables-multiport
        return 0
    fi
    if missing_net_admin; then
        printf '当前进程缺少 CAP_NET_ADMIN。请联系 VPS 提供商确认是否允许管理防火墙。\n' >&2
        return 1
    fi
    printf '尝试原生 nftables，使用检查模式校验 inet 表。\n'
    if ensure_tool nft nftables && nft -c "add table inet vps_check_$BASHPID"; then
        BANACTION=nftables-multiport
        return 0
    fi
    if ensure_tool iptables-legacy iptables-legacy && probe_iptables -legacy; then
        BANACTION=vps-iptables-legacy
        return 0
    fi
    printf '没有可用的封禁后端。请检查上方错误及 VPS 内核对 netfilter 的支持。\n' >&2
    return 1
}

# Scope the legacy binaries to these jails. Never replace /sbin/iptables.
legacy_definition() {
    cat <<'LEGACY'
[INCLUDES]
before = iptables-multiport.conf

[Init]
iptables = iptables-legacy <lockingopt>

[Init?family=inet6]
iptables = ip6tables-legacy <lockingopt>
LEGACY
}

prepare_f2b() {
    if [[ $INIT == systemd ]]; then
        install_packages nftables
    else
        install_packages fail2ban fail2ban-openrc iptables ip6tables
    fi
    [[ ! -L $JAIL && ( ! -e $JAIL || -f $JAIL ) ]] || fail 'Fail2Ban 管理文件异常。'
    if ! select_banaction; then
        [[ $CHANGE_SSH == yes ]] || fail '未修改 Fail2Ban 策略。'
        printf '跳过后，现有 Fail2Ban 配置保持不变，可能仍指向旧端口。\n'
        confirm '跳过 Fail2Ban，继续 SSH 加固？' || fail '已取消，未修改 SSH 配置。'
        return 0
    fi
    printf 'Fail2Ban 封禁后端  %s\n' "$BANACTION"
    MANAGE_JAIL=yes
}

write_jails() {
    local jail filter backend
    for jail in sshd sshd-ddos; do
        if [[ $INIT == systemd ]]; then
            [[ $jail == sshd ]] || continue
            filter=sshd
            backend='backend = systemd
journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd + _COMM=sshd-session'
        else
            filter=alpine-$jail
            backend="backend = polling
logpath = $AUTH_LOG"
        fi
        if [[ ! -f /etc/fail2ban/filter.d/$filter.conf ]]; then
            [[ $jail == sshd ]] || continue
            filter=sshd
        fi
        cat <<JAIL_CONF
[$jail]
enabled = true
filter = $filter
$backend
port = $1
protocol = tcp
banaction = $BANACTION
maxretry = 5
findtime = 600
bantime = 3600

JAIL_CONF
    done
}

apply_f2b() {
    if [[ $INIT == systemd ]]; then
        # APT can start and enable the service. Snapshot its state before installing.
        install_packages fail2ban python3-systemd
    fi
    if [[ $BANACTION == vps-iptables-legacy ]]; then
        if [[ ! -e $LEGACY_ACTION && ! -L $LEGACY_ACTION ]]; then
            touch "$JOB/created-legacy"
            legacy_definition > "$LEGACY_ACTION"
        elif [[ -L $LEGACY_ACTION || ! -f $LEGACY_ACTION ]] || ! legacy_definition | cmp -s - "$LEGACY_ACTION"; then
            fail "已有同名动作配置，保留原文件 $LEGACY_ACTION"
        fi
    fi
    write_jails "$1" > "$JAIL.new"
    mv -f "$JAIL.new" "$JAIL"
    fail2ban-client -t
    manage_service fail2ban enable
    if manage_service fail2ban status >/dev/null 2>&1; then
        manage_service fail2ban restart
    else
        manage_service fail2ban start
    fi
    local i
    for i in {1..20}; do
        if fail2ban-client status sshd >/dev/null 2>&1; then
            local jail
            for jail in sshd sshd-ddos; do
                grep -Fqx "[$jail]" "$JAIL" || continue
                [[ $(fail2ban-client get "$jail" action "$BANACTION" port) == "$1" ]] ||
                    fail "Fail2Ban 的 $jail 未保护预期端口 $1。"
            done
            fail2ban-client status sshd
            return
        fi
        sleep 0.3
    done
    fail 'Fail2Ban 的 sshd jail 未正常启动。'
}

# This function is also saved to a self-contained script in the root-only backup.
restore() {
    if [[ -e $JOB/sshd_config ]]; then
        cp -p "$JOB/sshd_config" "$CONFIG.restore"
        sshd -t -f "$CONFIG.restore"
        mv -f "$CONFIG.restore" "$CONFIG"
        manage_service sshd reload || manage_service sshd start
    fi
    if [[ -e $JOB/manage-jail ]]; then
        if [[ -e $JOB/jail ]]; then
            cp -p "$JOB/jail" "$JAIL"
        else
            rm -f "$JAIL"
        fi
        if [[ -e $JOB/created-legacy ]]; then rm -f "$LEGACY_ACTION"; fi
        if [[ -e $JOB/was-running ]]; then
            manage_service fail2ban restart
        elif manage_service fail2ban status >/dev/null 2>&1; then
            manage_service fail2ban stop
        fi
        if [[ ! -e $JOB/was-enabled ]] && manage_service fail2ban enabled; then
            manage_service fail2ban disable
        fi
    fi
    rm -f "$BASE/pending"
    printf '已恢复备份 %s\n' "$JOB"
}

begin_change() {
    JOB=$(mktemp -d "$BASE/$(date +%Y%m%d-%H%M%S).XXXXXX")
    if [[ $CHANGE_SSH == yes ]]; then cp -p "$CONFIG" "$JOB/sshd_config"; fi
    if [[ $MANAGE_JAIL == yes ]]; then
        touch "$JOB/manage-jail"
        if [[ -f $JAIL ]]; then cp -p "$JAIL" "$JOB/jail"; fi
        if manage_service fail2ban enabled 2>/dev/null; then touch "$JOB/was-enabled"; fi
        if manage_service fail2ban status >/dev/null 2>&1; then touch "$JOB/was-running"; fi
    fi
    {
        echo 'set -eu'
        declare -p BASE JOB CONFIG JAIL LEGACY_ACTION INIT
        declare -f manage_service restore
        cat <<'ROLLBACK'
if [[ ${1:-} == timer ]]; then
    touch "$JOB/armed"
    sleep 600
fi
exec 9>"$BASE/lock"
flock 9
[[ -f $BASE/pending && $(cat "$BASE/pending") == "$JOB" ]] || exit 0
restore
ROLLBACK
    } > "$JOB/rollback.sh"
    bash -n "$JOB/rollback.sh"
    printf '备份目录  %s\n' "$JOB"
    printf '%s\n' "$JOB" > "$BASE/pending"
    trap 'flock -u 9; bash "$JOB/rollback.sh" || echo "恢复失败，请在控制台检查 $JOB" >&2' EXIT
    trap 'exit 1' INT TERM HUP
    if [[ $INIT == systemd ]]; then
        systemd-run --quiet --on-active=600s --timer-property=AccuracySec=1s \
            --unit="vps-harden-${JOB##*/}" /bin/bash "$JOB/rollback.sh"
        return
    fi
    busybox setsid bash "$JOB/rollback.sh" timer 9>&- </dev/null >"$JOB/timer.log" 2>&1 &
    local i
    for i in {1..30}; do
        [[ ! -e $JOB/armed ]] || return 0
        sleep 0.1
    done
    fail '自动回滚任务启动失败。'
}

lock_pending() {
    flock 9
    [[ -f $BASE/pending && $(cat "$BASE/pending") == "$JOB" ]] || fail '事务已回滚。'
}

commit_change() {
    rm -f "$BASE/pending"
    trap - EXIT INT TERM HUP
    flock -u 9
    printf '配置已提交，定时回滚已取消。\n'
}

reload_ssh() {
    local phase=$1 expected=$NEW_PORT live i
    if [[ $phase == stage ]]; then
        expected=$(printf '%s\n' "${OLD_PORTS//,/$'\n'}" "$NEW_PORT" | sort -nu | paste -sd, -)
    fi
    write_ssh "$phase" > "$CONFIG.new"
    validate_ssh "$CONFIG.new" "$expected"
    mv -f "$CONFIG.new" "$CONFIG"
    manage_service sshd reload
    for ((i=0; i<25; i++)); do
        live=$(ss -Hlntp | awk '/"sshd"/ {sub(/^.*:/,"",$4);print $4}' | sort -nu | paste -sd, -)
        if [[ $live == "$expected" ]]; then return; fi
        sleep 0.2
    done
    fail "实际 SSH 监听端口与计划不符，应为 $expected，检测到 ${live:-无}。"
}

# Match a fresh key acceptance with a live connection on the target port.
verified_connection() {
    local peers ip port
    peers=$(ss -Htn state established "( sport = :$NEW_PORT )" | awk '{print $4}') || return 1
    while read -r ip port; do
        if grep -Fxq -e "$ip:$port" -e "[$ip]:$port" -e "[::ffff:$ip]:$port" <<< "$peers"; then
            return 0
        fi
    done < <(auth_records | awk -v mark="$MARKER" -v user="$LOGIN" -v fp="$FINGERPRINT" '
        index($0,mark) {fresh=1;next}
        fresh && /sshd(-session)?\[[0-9]+\]: Accepted publickey/ && $NF==fp {
            for(i=1;i<=NF-7;i++)
                if ($i=="Accepted" && $(i+1)=="publickey" && $(i+3)==user && $(i+4)=="from" && $(i+6)=="port")
                    print $(i+5),$(i+7)
        }')
    return 1
}

verify_login() {
    local answer
    probe_log
    flock -u 9
    printf '\n请保留当前会话，另开终端，用对应私钥新建连接并保持在线。\n'
    printf 'ssh -o ControlPath=none -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -i 私钥路径 -p %s %s@服务器地址\n' "$NEW_PORT" "$LOGIN"
    while :; do
        read -r -t 300 -p '登录成功后按回车检查，输入 q 放弃并恢复 > ' answer || fail '已超时或断开。'
        lock_pending
        [[ -z $answer ]] || fail '已放弃。'
        if verified_connection; then return; fi
        printf '未匹配到新端口上此用户和公钥的在线连接，请检查端口、指纹和日志。\n'
        flock -u 9
    done
}

tcpfit_menu() (
    printf '将以 root 运行 Kylin010/tcpfit，可能安装命令、修改内核参数和网络队列。\n'
    if [[ $INIT == openrc ]]; then printf 'OpenRC 下部分依赖 systemd 的队列与路由设置可能无法持久化。\n'; fi
    printf '%s\n' "$TCPFIT_URL"
    confirm '下载校验并进入 tcpfit 调优菜单？' || return 0
    install_packages curl ca-certificates iproute2 procps coreutils grep gawk
    mkdir -p /etc/sysctl.d /usr/local/bin
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -f "$tmp/tcpfit.sh"; rmdir "$tmp"' EXIT
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 90 \
        "$TCPFIT_URL" -o "$tmp/tcpfit.sh"
    printf '%s  %s\n' "$TCPFIT_SHA256" "$tmp/tcpfit.sh" | sha256sum -c - ||
        fail 'tcpfit 文件已变化，请审核上游版本并更新 SHA-256 后再试。'
    TCPFIT_NO_TELEMETRY=1 bash <(cat "$tmp/tcpfit.sh")
)

harden() {
    local mode=$1
    CHANGE_SSH=no
    MANAGE_JAIL=no
    ssh_preflight
    if [[ $mode != jail ]]; then
        check_layout "$CONFIG"
        if [[ $mode != key ]]; then
            case $(option authenticationmethods) in
                any|publickey) ;;
                *) fail '存在自定义 AuthenticationMethods，请先评估多因素认证要求。' ;;
            esac
        fi
        read_key
        if [[ $mode == key ]]; then
            confirm '仅追加此公钥，不修改 sshd 策略？' || return 0
            append_key
            printf '当前 PubkeyAuthentication 为 %s。\n' "$(option pubkeyauthentication)"
            return
        fi
        CHANGE_SSH=yes
        if [[ $INIT == systemd ]]; then install_packages iproute2; else install_packages iproute2-ss; fi
        choose_port
    fi
    if [[ $mode != ssh || -e $JAIL ]] || manage_service fail2ban enabled 2>/dev/null ||
        manage_service fail2ban status >/dev/null 2>&1; then
        printf 'Fail2Ban 将保护 SSH，10 分钟内失败 5 次，封禁 1 小时。\n'
        confirm '安装或更新 Fail2Ban 策略并设置开机启动？' || fail '已取消。'
        prepare_f2b
    fi
    prepare_log
    if [[ $CHANGE_SSH == yes ]]; then
        append_key
        [[ $(sshd -T) == "$EFFECTIVE" ]] || fail '等待期间 sshd 配置已改变，请重新开始。'
    fi
    begin_change
    printf '每次登录验证限时 5 分钟，整个变更 10 分钟后自动恢复，请勿重启服务器。\n'
    if [[ $CHANGE_SSH == yes ]]; then
        if [[ $MANAGE_JAIL == yes ]]; then apply_f2b "$OLD_PORTS,$NEW_PORT"; fi
        reload_ssh stage
        printf '第 1 次验证 · 保留原端口与原密码策略\n'
        verify_login
        reload_ssh final
        if [[ $MANAGE_JAIL == yes ]]; then apply_f2b "$NEW_PORT"; fi
        printf '第 2 次验证 · 已切换为仅公钥登录，请再开一个新连接\n'
        verify_login
    else
        apply_f2b "$OLD_PORTS"
    fi
    commit_change
    if [[ $CHANGE_SSH == yes ]]; then
        printf 'SSH 已加固。当前端口 %s，确认可登录后请自行清理旧防火墙规则。\n' "$NEW_PORT"
    fi
    if [[ $MANAGE_JAIL == no ]]; then
        printf '本次未配置 Fail2Ban，请在防火墙可用后选择菜单 4 保护新端口。\n'
    fi
    if [[ $mode == full ]]; then tcpfit_menu; fi
}

show_status() {
    ssh_preflight
    printf 'SSH 端口    %s\n公钥认证    %s\n密码认证    %s\n键盘交互    %s\n认证方式    %s\n' \
        "$OLD_PORTS" "$(option pubkeyauthentication)" "$(option passwordauthentication)" \
        "$(option kbdinteractiveauthentication)" "$(option authenticationmethods)"
    if ! command -v fail2ban-client >/dev/null; then
        printf 'Fail2Ban 尚未安装。\n'
    elif ! manage_service fail2ban status >/dev/null 2>&1; then
        printf 'Fail2Ban 已安装，未运行。\n'
    else
        fail2ban-client status sshd || printf 'sshd jail 不可用。\n'
    fi
    if [[ -e $BASE/pending ]]; then printf '待确认的变更  %s\n' "$(cat "$BASE/pending")"; fi
}

action() (
    set -euo pipefail
    umask 077
    if [[ $1 == 6 ]]; then show_status; return; fi
    [[ ! -L $BASE ]] || fail '备份目录不能是符号链接。'
    mkdir -p "$BASE"
    chmod 700 "$BASE"
    exec 9>"$BASE/lock"
    flock -n 9 || fail '另一操作正在执行。'
    if [[ $1 == 7 ]]; then
        [[ -f $BASE/pending ]] || fail '没有待恢复的变更。'
        JOB=$(cat "$BASE/pending")
        confirm "恢复 $JOB 的未提交变更？" || return 0
        flock -u 9
        bash "$JOB/rollback.sh"
        return
    fi
    [[ ! -e $BASE/pending ]] || fail '存在未提交变更，请等待回滚或使用菜单 7。'
    case $1 in
        1) harden full ;;
        2) harden ssh ;;
        3) harden key ;;
        4) harden jail ;;
        5) tcpfit_menu ;;
    esac
)

main() {
    local choice
    if [[ ${1:-} == --help || ${1:-} == -h ]]; then
        echo '用法：以 root 在 Alpine 3.19+ / OpenRC 或 Debian 13 / systemd 上运行 bash vps-harden.sh。需要交互终端。'
        return
    fi
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
    [[ $EUID == 0 ]] || fail '请使用 root 运行。'
    detect_platform
    while :; do
        printf '\n\033[1;36m━━ VPS 加固工具  ·  %s ━━\033[0m\n' "$PLATFORM"
        printf '  SSH 端口  %s    Fail2Ban  %s\n' "$(sshd -T 2>/dev/null | ports)" \
            "$(manage_service fail2ban status >/dev/null 2>&1 && echo 运行中 || echo 未运行)"
        cat <<'MENU'

  [1] 引导加固     公钥 + 换端口 + 禁用密码 + Fail2Ban + 可选调优
  [2] SSH 加固     同步现有 Fail2Ban
  [3] 追加公钥     保留现有密钥和认证方式
  [4] Fail2Ban     安装或更新 SSH 防爆破策略
  [5] 网络调优     打开 tcpfit 交互菜单
  [6] 安全检查     查看认证策略与封禁状态
  [7] 紧急恢复     回滚未提交变更
  [0] 退出
MENU
        read -r -p '请选择 > ' choice || break
        case $choice in
            0|q|Q) break ;;
            [1-7])
                action "$choice"
                if (($? != 0)); then printf '操作未完成，请查看上方提示。\n'; fi
                read -r -p '按回车返回菜单…' _ || break ;;
            *) printf '请输入 0–7。\n' ;;
        esac
    done </dev/tty
}

if [[ ${BASH_SOURCE[0]:-} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main "$@"; fi
