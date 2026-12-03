# sing-box 节点搭建脚本

## 生成 Clash 配置

生成 Clash 配置的一键搭建脚本：

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BigFishWuhu/singbox/main/singbox.sh)"
```

## Alpine AnyTLS 一键安装

适用于 Alpine Linux 3.19 及以上、OpenRC。
以 root 执行以下命令，`8443` 可替换为需要的 TCP 端口：

```sh
wget -O anytls-alpine.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/anytls-alpine.sh && sh anytls-alpine.sh install 8443
```

也可以省略 `8443`，安装时交互输入端口。安装完成后自动输出 `anytls://` 导入链接，
并设置 OpenRC 开机自启。SNI 固定为 `amd.com`，使用自签证书，客户端须开启跳过证书校验。

脚本默认使用 IPv6 入口和现有系统出口。服务器已有可用的 IPv4 出口时，可以指定仅 IPv4 出站：

```sh
sh anytls-alpine.sh install --mode v6-v4 8443  # IPv6 入站，IPv4 出站
sh anytls-alpine.sh install --mode v4-v4 9443  # IPv4 入站，IPv4 出站
```

请在主机防火墙和云安全组放行对应地址族的 TCP 端口。IPv4 NAT 入口还需映射端口。

Alpine 3.19–3.22 使用固定的 sing-box 1.14.7 官方 musl 构建，从支持 IPv6 的
`raw.githubusercontent.com` 下载本仓库保存的原始压缩包，并按内置的官方 SHA256 校验，
无需访问 `api.github.com`；3.23 及以上使用当前 Alpine 分支的软件源。
若服务器连 raw 地址也无法访问，请手动上传脚本和官方二进制后安装。
详细操作、查看链接及修改端口命令见 [AnyTLS 使用说明](ANYTLS.md)。
