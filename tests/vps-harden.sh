#!/usr/bin/env bash
# OpenRC, sshd and Fail2Ban run only in a disposable, offline container.
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n vps-harden.sh
target=${1:-alpine}
case $target in
    alpine) image=${VPS_HARDEN_TEST_IMAGE:-vps-harden-test:3.19} ;;
    debian) image=${VPS_HARDEN_TEST_IMAGE:-vps-harden-test:13} ;;
    *) exit 2 ;;
esac
if [[ -z ${VPS_HARDEN_TEST_IMAGE:-} ]]; then
    if [[ $target == debian ]]; then
        docker build -t "$image" - <<'DOCKERFILE'
FROM debian:13-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y systemd openssh-server openssh-client iproute2 fail2ban python3-systemd nftables
DOCKERFILE
    else
    docker build -t "$image" - <<'DOCKERFILE'
FROM alpine:3.19
RUN apk add --no-cache bash openrc busybox-openrc openssh iproute2-ss fail2ban iptables ip6tables
DOCKERFILE
    fi
fi

docker run --rm -i --network none -v "$PWD/vps-harden.sh:/vps-harden.sh:ro" "$image" bash -s <<'TEST'
set -euo pipefail
source /vps-harden.sh
if [[ -f /etc/debian_version ]]; then
    mkdir -p /run/sshd /run/systemd/system /run/systemd/journal /run/log/journal
    systemd-machine-id-setup
    ln -sf /run/systemd/journal/dev-log /dev/log
    /usr/lib/systemd/systemd-journald &
    ssh-keygen -A
    /usr/sbin/sshd
    echo 'PasswordAuthentication yes' > /etc/ssh/sshd_config.d/50-cloud-init.conf
    # No systemd PID 1 in Docker. Drive real daemons at the service boundary.
    systemctl() {
        case "$*" in
            *ssh.socket) [[ ${socket_active:-no} == yes ]] ;;
            'is-active --quiet ssh.service') kill -0 "$(cat /run/sshd.pid)" ;;
            'reload ssh.service') kill -HUP "$(cat /run/sshd.pid)" ;;
            'is-active --quiet fail2ban.service') fail2ban-client ping ;;
            'is-enabled --quiet fail2ban.service') test -e /tmp/enabled ;;
            'enable fail2ban.service') touch /tmp/enabled ;;
            'disable fail2ban.service') rm -f /tmp/enabled ;;
            'start fail2ban.service'|'stop fail2ban.service'|'restart fail2ban.service')
                fail2ban-client "$1" 9>&- ;;
            *) return 1 ;;
        esac
    }
    systemd-run() {
        [[ $2 == --on-active=600s && $5 == /bin/bash && -f $6 ]]
        if [[ ${short_timer:-no} == yes ]]; then
            (sleep 2; bash "$6") 9>&- </dev/null >/tmp/timer.log 2>&1 &
        fi
    }
    export -f systemctl
    detect_platform
    if (socket_active=yes ssh_preflight) 2>/dev/null; then fail 'ssh.socket'; fi
    count_markers() { journalctl -t vps-harden --quiet | grep -c 'vps-harden-'; }
    jails=sshd
    expected_action=nftables-multiport
else
mkdir -p /run/openrc /var/log
rc-status >/dev/null 2>&1 || true
touch /run/openrc/softlevel
rc-service sshd start
detect_platform
count_markers() { grep -c 'auth.info vps-harden: ' /var/log/messages; }
jails='sshd sshd-ddos'
expected_action=iptables-multiport
fi
ssh-keygen -t ed25519 -N '' -q -f /tmp/testkey
key=$(cat /tmp/testkey.pub)
for port in 22 19999 020000 65536 '22222;exit'; do
    if valid_port "$port"; then fail "invalid port accepted: $port"; fi
done
valid_port 20000
valid_port 65535
ssh_preflight
if (read_key <<< $'root\nssh-ed25519 INVALID') 2>/dev/null; then fail 'invalid public key'; fi
cp -p "$CONFIG" /tmp/original

# Reproduce permission denial with the actual restricted container, no mocks.
missing_net_admin
set +e
action 4 <<< y > /tmp/denied 2>&1
result=$?
set -e
[[ $result != 0 && ! -e $JAIL && ! -e $BASE/pending ]]
grep -q CAP_NET_ADMIN /tmp/denied
(
    CHANGE_SSH=yes
    MANAGE_JAIL=no
    prepare_f2b <<< y
    [[ $MANAGE_JAIL == no && ! -e $JAIL ]]
)

# Stub only the firewall probes for the successful paths.
iptables() { [[ $* == '-S INPUT' ]]; }
ip6tables() { [[ $* == '-S INPUT' ]]; }
nft() { [[ $1 == -c && $2 == 'add table inet vps_check_'* ]]; }

# Exercise the real error path including the EXIT trap, without disabling errexit
# inside action by invoking it as an if-condition.
set +e
action 1 <<< "root
$key
30233
y
y
q"
result=$?
set -e
[[ $result != 0 && ! -e $BASE/pending && ! -e $JAIL ]]
cmp /tmp/original "$CONFIG"
[[ $(sshd -T | ports) == 22 ]]

# Inject an SSH client only after the log marker for each verification.
start=$(count_markers)
answers() {
    printf 'root\n%s\n30233\ny\ny\n' "$key"
    for phase in 2 3; do
        for i in {1..100}; do
            if (( $(count_markers) >= start+phase )); then break; fi
            sleep 0.1
        done
        if (( phase == 3 )); then
            # A second check with only the first session open must not commit.
            printf '\n'
            sleep 0.5
            [[ -f $BASE/pending ]]
        fi
        ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new -p 30233 -i /tmp/testkey \
            root@127.0.0.1 'sleep 60' >/dev/null 2>/tmp/ssh-client.log &
        sleep 1
        printf '\n'
    done
    printf 'n\n'
}
answers | action 1
[[ ! -e $BASE/pending ]]
[[ $(grep -c '^ssh-ed25519 ' /root/.ssh/authorized_keys) == 1 ]]
ssh_preflight
[[ $OLD_PORTS == 30233 && $(option authenticationmethods) == publickey ]]
[[ $(option passwordauthentication) == no && $(option kbdinteractiveauthentication) == no ]]
for jail in $jails; do
    [[ $(fail2ban-client get "$jail" action "$expected_action" port) == 30233 ]]
    [[ $(fail2ban-client get "$jail" maxretry) == 5 ]]
    [[ $(fail2ban-client get "$jail" findtime) == 600 ]]
    [[ $(fail2ban-client get "$jail" bantime) == 3600 ]]
done
for script in "$BASE"/*/rollback.sh; do bash "$script"; done
[[ $(sshd -T | ports) == 30233 ]]

# Use real Fail2Ban to validate each fallback action and its port.
if [[ $INIT == systemd ]]; then
    fail2ban-client get sshd journalmatch | grep -Fq '_COMM=sshd-session'
    [[ -e /tmp/enabled ]]
else
(
    missing_net_admin() { return 1; }
    iptables() { return 1; }
    nft() { [[ $1 == -c && $2 == 'add table inet vps_check_'* ]]; }
    action 4 <<< y
    [[ $(fail2ban-client get sshd action nftables-multiport port) == 30233 ]]
    nft() { return 1; }
    iptables-legacy() { [[ $* == '-S INPUT' ]]; }
    ip6tables-legacy() { [[ $* == '-S INPUT' ]]; }
    action 4 <<< y
    [[ $(fail2ban-client get sshd action vps-iptables-legacy port) == 30233 ]]
    fail2ban-client -d > /tmp/actions
    grep -q 'iptables-legacy <lockingopt>' /tmp/actions
    grep -q 'ip6tables-legacy <lockingopt>' /tmp/actions
)
fi

# Simulate losing the caller with no EXIT cleanup. Shorten only the timer in
# the container copy and leave the detached job to restore the real listener.
sed 's/^    sleep 600$/    sleep 2/' /vps-harden.sh > /tmp/short-timer.sh
(
    source /tmp/short-timer.sh
    detect_platform
    short_timer=yes
    exec 9>"$BASE/lock"
    flock 9
    CHANGE_SSH=yes
    MANAGE_JAIL=no
    NEW_PORT=30234
    begin_change
    reload_ssh stage
    [[ $(sshd -T | ports) == 30233,30234 ]]
    trap - EXIT
    flock -u 9
)
for i in {1..60}; do
    [[ -e $BASE/pending ]] || break
    sleep 0.1
done
[[ ! -e $BASE/pending && $(sshd -T | ports) == 30233 ]]
ssh -n -o BatchMode=yes -p 30233 -i /tmp/testkey root@127.0.0.1 true

# Test the tcpfit launch boundary without running any third-party code.
install_packages() { :; }
curl() { printf 'touch /tmp/ran-mock\n' > "${!#}"; }
if tcpfit_menu <<< y; then fail 'invalid digest'; fi
[[ ! -e /tmp/ran-mock ]]
TCPFIT_SHA256=$(printf 'touch /tmp/ran-mock\n' | sha256sum | cut -d' ' -f1)
tcpfit_menu <<< y
[[ -f /tmp/ran-mock ]]
echo "$PLATFORM VPS hardening checks passed"
TEST
