# VPS 加固工具

## 服务器交互菜单（Debian 13 和 Alpine）

把 `vps-harden.sh` 单文件放到服务器，以 root 运行。此菜单适合需要保留 AnyTLS 等其他入站服务的主机。

Debian 13 如缺少 wget，先执行 `apt-get update && apt-get install -y wget ca-certificates`。系统使用 systemd 和 APT，需要独立运行的 `ssh.service`。如果 `ssh.socket` 已运行或已设置开机启动，脚本会停止 SSH 相关操作，避免端口由套接字单元接管。

```sh
wget -O vps-harden.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/vps-harden.sh && bash vps-harden.sh
```

Alpine 3.19 及以上使用 OpenRC，需要对应版本的 `main` 和 `community` 软件源。

```sh
apk add --no-cache bash
wget -O vps-harden.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/vps-harden.sh && bash vps-harden.sh
```

下载后可用 `bash vps-harden.sh` 再次打开菜单。交互从 `/dev/tty` 读取，远程执行需分配终端。

## 首次加固

1. **保留原 SSH 会话**，准备好服务商控制台。选择 `1`，输入已有登录用户，粘贴一行 `.pub` 文件内容。仅向该用户的 `~/.ssh/authorized_keys` 追加公钥，保留其他密钥和已有密钥限制。用本地 `ssh-keygen -lf ~/.ssh/id_ed25519.pub` 核对指纹。私钥始终留在本机。
2. 采用随机建议端口，或输入 `20000–65535`。自行在云安全组和主机防火墙放行对应 TCP 端口，按需同时放行 IPv4、IPv6。确认前不要移除旧规则。脚本不修改安全组和常驻入站放行规则。
3. 确认 Fail2Ban 策略。脚本通过系统软件源安装依赖，探测本地 SSH 日志。先保留原 SSH 端口与认证策略，同时开放新监听并启用公钥登录。
4. 在本地另开终端，按提示连接。把下面的私钥路径、端口、用户名和地址替换为自己的值。登录后保持连接，回到原窗口按回车。

   ```sh
   ssh -o ControlPath=none -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -i ~/.ssh/id_ed25519 -p 30233 root@服务器地址
   ```

5. 脚本把新登录日志中的用户名、指纹、客户端地址和源端口与实际连接核对。通过后切到新端口，**所有 SSH 用户**仅允许公钥登录，同时关闭密码和键盘交互。按第二次提示再建一个新连接。通过后才提交，之后可清理旧防火墙规则并更新本地 SSH 配置。
6. 提交后可选择进入 tcpfit 菜单。退出或调优失败均不撤销 SSH 加固。

## 分项操作

- `2` 仅做 SSH 加固。已有本工具策略、已运行或已加入默认启动级别的 Fail2Ban 会提示同步更新。
- `3` 仅追加公钥。不会更改服务端认证策略，也不会额外放开 root 登录权限。
- `4` 为当前 SSH 端口安装或更新 Fail2Ban，写入 `/etc/fail2ban/jail.d/zz-vps-harden.local`。Debian 通过 APT 安装 `fail2ban`、`python3-systemd` 和 `nftables`，使用 `sshd` jail 读取 systemd journal。Alpine 使用 `sshd` 和可用的 `sshd-ddos` 过滤器，轮询实际日志文件。每个 jail 在 600 秒内失败 5 次后封禁 3600 秒。自动探测可用的封禁后端，需要内核和容器权限支持。会重启 Fail2Ban 并设置开机自启。
- `5` 从指定的 `Kylin010/tcpfit` main 地址完整下载，按脚本内固定的 SHA-256 校验后交给 Bash，设置 `TCPFIT_NO_TELEMETRY=1`。上游文件变化时停止运行，审核更新后再调整校验值。上游可能自行安装 `tcpfit` 命令。OpenRC 下依赖 systemd 的队列、路由持久化功能可能受限。请通过 tcpfit 自身的存档及回滚功能管理网络变更。
- `6` 查看 SSH 有效认证配置及封禁状态。
- `7` 恢复未提交的变更。已提交的变更不受此选项影响。

## 防火墙检查失败时

Debian 使用原生 nftables，先用 `nft -c` 检查内核和权限是否支持 inet 表。Alpine 先检查 `iptables`，IPv6 启用时还会检查 `ip6tables`。若检查失败且进程有防火墙管理权限，脚本按需安装并尝试原生 `nftables` 和 `iptables-legacy`。legacy 模式通过 `/etc/fail2ban/action.d/vps-iptables-legacy.conf` 指定命令，不替换系统的 `iptables`。检查时保留各命令的原始报错。

- 若提示缺少 `CAP_NET_ADMIN`，即使以 root 运行也可能无法封禁。请联系服务商确认 VPS 的防火墙权限。
- 没有可用后端时，菜单 `1`、`2` 可在确认后跳过 Fail2Ban，继续 SSH 加固。原有 Fail2Ban 配置保持不变，可能仍然保护旧端口。选择取消则不会写入公钥或修改 SSH 服务配置。
- 权限或内核问题解决后，选择 `4` 为当前端口配置 Fail2Ban。此选项在后端不可用时会停止，保留原有 jail。

## 恢复与限制

每轮验证等待输入最多 5 分钟。输入 `q`、验证超时、变更失败会触发恢复。开始变更时还会创建独立的 10 分钟回滚任务，Debian 使用 `systemd-run` 定时器，Alpine 使用 `busybox setsid`。任务等待配置写入释放锁后，仅恢复对应的未提交变更。**变更期间不要重启**，重启会丢失后台定时任务。控制台可使用菜单 `7` 或直接运行当前事务的恢复脚本。

```sh
job=$(cat /var/lib/vps-harden/pending) && bash "$job/rollback.sh"
```

备份目录为 `/var/lib/vps-harden/日期时间.随机串/`。恢复覆盖本次管理的 SSH 配置、Fail2Ban jail 和 Fail2Ban 运行及开机状态。已添加的公钥、已安装的软件包及已启动的 syslog 会保留。期间不要并行手改配置。

自定义 sshd 启动参数、Match、非常规 Include、子配置中的 Port、固定端口 ListenAddress、多因素认证等配置会停止自动迁移。SSH 登录须在本地日志中记录 `Accepted publickey` 和 SHA-256 指纹。Debian 可用 `journalctl -u ssh.service -n 50` 检查登录记录。Alpine 必要时会启动 BusyBox syslog，检查 `/var/log/auth.log`、`/var/log/secure`、`/var/log/messages`。日志轮转后若无法匹配，请取消并重试。

## 测试

分别运行 `bash tests/vps-harden.sh` 和 `bash tests/vps-harden.sh debian`。首次构建镜像需要联网。测试在断网容器中运行真实 sshd、SSH 客户端及 Fail2Ban，覆盖取消回滚、两次连接验证、重复公钥、端口和策略生效。Debian 使用真实 journald，模拟 systemd 服务调度和定时器。使用容器实际权限测试拒绝路径，模拟防火墙预检成功及 tcpfit 下载，不对宿主机应用配置。
