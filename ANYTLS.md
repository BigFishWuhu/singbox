# Alpine / Debian 13 AnyTLS

`anytls-alpine.sh` 适用于 Alpine 稳定版 3.19 及以上和 Debian 13。Alpine 使用 OpenRC，Debian 13 使用 systemd。
Debian 13 需要运行中的 systemd 和 `systemd-sysusers`。脚本在 `/etc/apt/sources.list.d/sagernet.sources` 配置 sing-box 官方 APT 仓库 `https://deb.sagernet.org/`，为该源单独指定签名密钥，再通过 APT 安装 `/usr/bin/sing-box`。源不可用或签名校验失败时停止安装。

Alpine 3.23+ 使用当前分支的 community 软件源安装 sing-box >= 1.12。
Alpine 3.19–3.22（x86_64/aarch64）使用固定版本 sing-box 1.14.7 的官方 musl 构建。
本仓库的 `assets/` 保存未修改的官方发布压缩包，优先通过支持 IPv6 的 `raw.githubusercontent.com`
下载，失败后才尝试官方 Releases 地址；安装时无需访问 GitHub API。
脚本使用内置的官方 SHA256 校验压缩包后，安装至 `/usr/local/libexec/anytls/sing-box`，不混用新版 Alpine 软件包。
脚本为各节点生成独立的密码和 `amd.com` 自签证书，并设置对应 init 系统的开机自启。

以 root 在脚本所在目录执行 `sh anytls-alpine.sh install`，也可以直接运行 `sh anytls-alpine.sh` 打开菜单。
输入编号勾选或取消，支持一次输入多个编号，例如 `1 3`。输入 `a` 全选，回车确认，输入 `q` 退出。
每个节点的 TCP 端口可以选 1–65535，各节点使用不同端口。已有节点提示输入 `r` 重装，直接回车跳过。重装默认保留原端口、密码和证书，启动失败会恢复旧配置。

也可以直接指定模式和端口安装单个节点。省略 `--mode` 时默认安装 `v6-auto`。

```sh
sh anytls-alpine.sh install --mode v4-v4   8443
sh anytls-alpine.sh install --mode v4-auto 8444
sh anytls-alpine.sh install --mode v6-v4   8445
sh anytls-alpine.sh install --mode v6-auto 8446
sh anytls-alpine.sh install --mode v6-prefer6 8447
```

| 模式 | 入站 | 出站 |
| --- | --- | --- |
| `v4-v4` | 监听 `0.0.0.0`，无需启用 IPv6 | 仅 IPv4 |
| `v4-auto` | 监听 `0.0.0.0` | 双栈，使用系统出口 |
| `v6-v4` | 绑定本机全局 IPv6 地址 | 仅 IPv4 |
| `v6-auto` | 绑定本机全局 IPv6 地址 | 双栈，使用系统出口 |
| `v6-prefer6` | 绑定本机全局 IPv6 地址 | 双栈，TCP 优先 IPv6，自动回退 IPv4 |

仅 IPv4 出站的模式使用 IPv4 解析结果，并拒绝 IPv6 目标。服务器需要已有可用的 IPv4 出口，例如原生公网 IPv4、NAT 或本机 WARP。
双栈模式沿用服务器现有网络，实际访问 IPv4 和 IPv6 目标分别需要可用的出口。

原生只有 IPv6、已配置 WARP IPv4 出口的服务器可选菜单第 5 项 `v6-prefer6`。脚本不会安装 WARP。
客户端向节点提交域名时，sing-box 用系统 DNS 解析。双栈目标先尝试 IPv6，若 IPv6 建连失败则立即尝试 IPv4，
若 300ms 后仍未连通则并行尝试 IPv4，使用先建立的 TCP 连接。仅有 IPv4 地址的域名直接走 IPv4。
直接提交 IP 时按该地址连接。已建立连接后的 TLS 或 HTTP 错误不会触发回退。

新装 `v6-prefer6` 使用独立服务 `anytls-v6-prefer6`，菜单默认端口为 `8447`。
如果原服务 `anytls` 已使用该策略，脚本会识别并复用原路径。已有 `v6-auto` 节点时，新模式需使用不同端口。

3.19–3.22 若连 `raw.githubusercontent.com` 也无法访问，
可在能下载的电脑上获取 sing-box 官方发布的对应架构 **Linux musl 压缩包**
（如 `sing-box-版本-linux-amd64-musl.tar.gz`），校验官方压缩包 SHA256 后解压。
上传其中的 `sing-box` 可执行文件至服务器 `/root/sing-box`；在来源电脑计算并记录该文件的
`sha256sum sing-box`，然后在服务器执行（替换校验值）：

```sh
ANYTLS_LOCAL_BINARY=/root/sing-box \
ANYTLS_BINARY_SHA256=这里填写二进制文件的64位SHA256 \
sh anytls-alpine.sh install 8443
```

这里填写的是解压后可执行文件的 SHA256。脚本会验证校验值、可执行性及最低版本后再安装。
请使用更新后的脚本，不要仅删除旧脚本的系统版本检查。

在菜单中可为每个节点输入客户端使用的公网入口地址，直接回车可使用提示的地址或自动探测。命令行也可传入地址（IPv6 不加方括号）。

```sh
sh anytls-alpine.sh install 8443 2001:db8::1234
sh anytls-alpine.sh install --mode v6-v4 8443 2001:db8::1234
sh anytls-alpine.sh install --mode v4-v4 9443 203.0.113.42
```

上述地址是文档示例。经过 IPv4 NAT 或使用 WARP 出站时，请显式传入客户端可访问的入站 IPv4。IPv4 NAT 需要映射所选 TCP 端口。
安装完成会输出 `anytls://` 链接，IPv6 自动加方括号。客户端需要支持 AnyTLS、能够访问入口 IP，并设置 SNI 为 `amd.com`、跳过证书校验为开启。
链接包含 `sni=amd.com&insecure=1`；若客户端未识别参数，请手动配置这两项。
这是一张本机生成的自签证书，并非 AMD 签发的证书，也不会转发 TLS 握手到 AMD。
自签证书有效期为 10 年；跳过校验无法验证服务器身份，请妥善保管节点链接和密码。

主机防火墙与云安全组需放行所选地址族的 TCP 入站。防火墙由服务器管理员配置。

```sh
sh anytls-alpine.sh show --mode v4-auto
sh anytls-alpine.sh show --mode v6-v4 2001:db8::1234
sh anytls-alpine.sh set-port --mode v6-v4 9443
sh anytls-alpine.sh status --mode v6-v4
sh anytls-alpine.sh restart --mode v6-v4
# Debian 13
journalctl -u anytls-v6-v4.service -n 50 --no-pager
# Alpine
tail -n 50 /var/log/anytls-v6-v4.log
```

节点各有自己的配置和服务，例如 `/etc/anytls-v6-v4/` 和 `anytls-v6-v4`。Alpine 服务文件位于 `/etc/init.d/`，Debian 13 服务文件位于 `/etc/systemd/system/`。旧版脚本在 `/etc/anytls/` 安装的直出节点会按配置识别并复用原路径。首次安装 `v6-auto` 时，如果原路径可用，也使用 `/etc/anytls/`。
菜单也识别此前使用 `anytls-direct` 服务安装的直出节点。省略管理命令的 `--mode` 时，优先操作 `/etc/anytls/` 里的原节点。原路径没有节点时，可对唯一已安装的节点省略模式。
要持久更新导入链接地址，可修改对应配置目录的 `public-ipv6` 或 `public-ipv4`。
IPv6 入站模式绑定具体的本机 IPv6 地址。网卡地址变更后，可用菜单重装并更新入口地址。

参考：[sing-box AnyTLS 入站](https://sing-box.sagernet.org/configuration/inbound/anytls/)、
[TLS 配置](https://sing-box.sagernet.org/configuration/shared/tls/)、
[Alpine 3.23 sing-box 软件包](https://pkgs.alpinelinux.org/package/v3.23/community/x86_64/sing-box)。
