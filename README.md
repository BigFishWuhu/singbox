# sing-box 节点搭建脚本

## 一键安装准备

在 Alpine 3.19+（OpenRC）或 Debian 13（systemd）上以 root 执行。Debian 精简系统如没有 `wget`，先运行 `apt-get update && apt-get install -y wget ca-certificates`。

## VPS 加固菜单

Debian 13 直接运行以下命令。Alpine 首次使用请先执行 `apk add --no-cache bash`。

```sh
wget -O vps-harden.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/vps-harden.sh && bash vps-harden.sh
```

菜单支持手动添加 SSH 公钥、更换高位端口、禁用密码登录、配置 Fail2Ban 和可选的 TCPFit 调优。换端口时保留原 SSH 窗口，先放行新 TCP 端口，按提示另开终端完成两次公钥登录验证。详见 [VPS 加固与回滚说明](VPS-HARDEN.md)。

## Alpine / Debian 13 AnyTLS 一键安装

适用于 Alpine Linux 3.19 及以上和 Debian 13。Alpine 使用 OpenRC，Debian 13 使用 systemd。
Debian 13 会配置 sing-box 官方 APT 仓库并安装官方软件包。以 root 执行以下一键命令，下载脚本并打开多选菜单。

```sh
wget -O anytls-alpine.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/anytls-alpine.sh && sh anytls-alpine.sh install
```

输入编号勾选或取消，输入 `a` 全选，直接回车安装已选节点。每种模式可单独设置端口，已有节点可重装或跳过。
安装完成后输出 `anytls://` 导入链接，使用 OpenRC 或 systemd 设置开机自启。SNI 固定为 `amd.com`，使用自签证书，客户端须开启跳过证书校验。

也可以指定单个模式和端口直接安装。

```sh
sh anytls-alpine.sh install --mode v4-v4   8443  # IPv4 入站，IPv4 出站
sh anytls-alpine.sh install --mode v4-auto 8444  # IPv4 入站，双栈出站
sh anytls-alpine.sh install --mode v6-v4   8445  # IPv6 入站，IPv4 出站
sh anytls-alpine.sh install --mode v6-auto 8446  # IPv6 入站，双栈出站
sh anytls-alpine.sh install --mode v6-prefer6 8447  # IPv6 入站，双栈出站，优先 IPv6
```

原生只有 IPv6、已通过 WARP 等方式获得 IPv4 出口时，可选第 5 项 `v6-prefer6`。
访问双栈域名时先尝试 IPv6，TCP 建连失败或等待 300ms 后自动尝试 IPv4。

请在主机防火墙和云安全组放行对应地址族的 TCP 端口。IPv4 NAT 入口还需映射端口。

Alpine 3.19–3.22 使用固定的 sing-box 1.14.7 官方 musl 构建，从支持 IPv6 的
`raw.githubusercontent.com` 下载本仓库保存的原始压缩包，并按内置的官方 SHA256 校验，
无需访问 `api.github.com`；Alpine 3.23 及以上使用当前 Alpine 分支的软件源。Debian 13 使用官方 APT 仓库。
若 Alpine 服务器连 raw 地址也无法访问，请手动上传脚本和官方二进制后安装。
详细操作、查看链接及修改端口命令见 [AnyTLS 使用说明](ANYTLS.md)。

## 生成 Clash 配置

生成 Clash 配置的一键搭建脚本：

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BigFishWuhu/singbox/main/singbox.sh)"
```
