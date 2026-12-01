# Alpine IPv6 AnyTLS

`anytls-alpine.sh` 适用于 Alpine 稳定版 3.19 及以上、OpenRC、已配置公网 IPv6 的服务器。
Alpine 3.23+ 使用当前分支的 community 软件源安装 sing-box >= 1.12。
Alpine 3.19–3.22（x86_64/aarch64）使用固定版本 sing-box 1.14.7 的官方 musl 构建。
本仓库的 `assets/` 保存未修改的官方发布压缩包，优先通过支持 IPv6 的 `raw.githubusercontent.com`
下载，失败后才尝试官方 Releases 地址；安装时无需访问 GitHub API。
脚本使用内置的官方 SHA256 校验压缩包后，安装至 `/usr/local/libexec/anytls/sing-box`，不混用新版 Alpine 软件包。
自动生成随机密码、`amd.com` 自签证书，监听 `[::]:端口`，设置独立的 `anytls` OpenRC 服务和开机自启。

以 root 在脚本所在目录执行，端口可选 1–65535：

```sh
sh anytls-alpine.sh install 443
```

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

不传端口会提示输入。自动探测失败、多 IPv6 或需要指定入口地址时，手动传入公网 IPv6（不加方括号）：

```sh
sh anytls-alpine.sh install 8443 2001:db8::1234
```

上述地址是文档示例，需替换为服务器实际地址。安装完成会输出 `anytls://` 链接，IPv6 自动加方括号。
客户端需要支持 AnyTLS、能够连接服务器 IPv6，并设置 SNI 为 `amd.com`、跳过证书校验为开启。
链接包含 `sni=amd.com&insecure=1`；若客户端未识别参数，请手动配置这两项。
这是一张本机生成的自签证书，并非 AMD 签发的证书，也不会转发 TLS 握手到 AMD。
自签证书有效期为 10 年；跳过校验无法验证服务器身份，请妥善保管节点链接和密码。

主机防火墙与云安全组需放行所选端口的 **IPv6 TCP 入站**；脚本不会修改防火墙。
纯 IPv6 服务器的出站能力取决于现有网络，访问仅有 IPv4 的目标需要可用的 NAT64/DNS64 或其他 IPv4 出口。

```sh
sh anytls-alpine.sh show                  # 查看节点链接
sh anytls-alpine.sh show 2001:db8::1234   # 临时用指定地址输出链接
sh anytls-alpine.sh set-port 9443         # 修改端口，失败恢复原配置
sh anytls-alpine.sh status
sh anytls-alpine.sh restart
tail -n 50 /var/log/anytls.log
```

配置、证书及探测到的地址保存在 `/etc/anytls/`。公网 IPv6 变化后可用 `show 新IPv6` 输出链接；
需要持久更新时，以 root 修改 `/etc/anytls/public-ipv6`。重复安装不会覆盖已有目录或服务。
安装失败后保留现场供排查；确认不需保留后再自行移走残留配置和服务文件重试。

参考：[sing-box AnyTLS 入站](https://sing-box.sagernet.org/configuration/inbound/anytls/)、
[TLS 配置](https://sing-box.sagernet.org/configuration/shared/tls/)、
[Alpine 3.23 sing-box 软件包](https://pkgs.alpinelinux.org/package/v3.23/community/x86_64/sing-box)。
