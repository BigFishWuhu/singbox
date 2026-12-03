# Alpine AnyTLS

`anytls-alpine.sh` 适用于 Alpine 稳定版 3.19 及以上，使用 OpenRC。
Alpine 3.23+ 使用当前分支的 community 软件源安装 sing-box >= 1.12。
Alpine 3.19–3.22（x86_64/aarch64）使用固定版本 sing-box 1.14.7 的官方 musl 构建。
本仓库的 `assets/` 保存未修改的官方发布压缩包，优先通过支持 IPv6 的 `raw.githubusercontent.com`
下载，失败后才尝试官方 Releases 地址；安装时无需访问 GitHub API。
脚本使用内置的官方 SHA256 校验压缩包后，安装至 `/usr/local/libexec/anytls/sing-box`，不混用新版 Alpine 软件包。
脚本自动生成随机密码和 `amd.com` 自签证书，并设置 `anytls` OpenRC 服务开机自启。

以 root 在脚本所在目录执行，端口可选 1–65535：

```sh
sh anytls-alpine.sh install 443
sh anytls-alpine.sh install --mode v6-v4 8443
sh anytls-alpine.sh install --mode v4-v4 9443
```

| 模式 | 入站 | 出站 |
| --- | --- | --- |
| `v6-auto`（默认） | 监听 `[::]`，生成 IPv6 链接 | 使用现有系统路由 |
| `v6-v4` | 绑定本机全局 IPv6 地址 | 仅 IPv4 |
| `v4-v4` | 监听 `0.0.0.0`，无需启用 IPv6 | 仅 IPv4 |

仅 IPv4 出站的模式使用 IPv4 解析结果，并拒绝 IPv6 目标。服务器需要已有可用的 IPv4 出口，例如原生公网 IPv4、NAT 或本机 WARP。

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

不传端口会提示输入。自动探测失败或需要指定入口地址时，手动传入实际公网 IP（IPv6 不加方括号）：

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
sh anytls-alpine.sh show                  # 查看节点链接
sh anytls-alpine.sh show 2001:db8::1234   # 临时用指定地址输出链接
sh anytls-alpine.sh set-port 9443         # 修改端口，失败恢复原配置
sh anytls-alpine.sh status
sh anytls-alpine.sh restart
tail -n 50 /var/log/anytls.log
```

配置、证书及入口地址保存在 `/etc/anytls/`。用 `show 新IP` 可以临时生成新链接。要持久更新链接地址，以 root 修改相应的 `/etc/anytls/public-ipv6` 或 `/etc/anytls/public-ipv4`。
`v6-v4` 绑定具体的本机 IPv6 地址，若网卡地址变更，也要更新配置中的 `listen` 并重启服务。
重复安装不会覆盖已有目录或服务。
安装失败后保留现场供排查；确认不需保留后再自行移走残留配置和服务文件重试。

参考：[sing-box AnyTLS 入站](https://sing-box.sagernet.org/configuration/inbound/anytls/)、
[TLS 配置](https://sing-box.sagernet.org/configuration/shared/tls/)、
[Alpine 3.23 sing-box 软件包](https://pkgs.alpinelinux.org/package/v3.23/community/x86_64/sing-box)。
