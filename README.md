# sing-box 节点搭建脚本

## 生成 Clash 配置

生成 Clash 配置的一键搭建脚本：

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BigFishWuhu/singbox/main/singbox.sh)"
```

## Alpine IPv6 AnyTLS 一键安装

适用于 Alpine Linux 3.19 及以上、OpenRC、已配置公网 IPv6 的服务器。
以 root 执行以下命令，`8443` 可替换为需要的 TCP 端口：

```sh
wget -O anytls-alpine.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/anytls-alpine.sh && sh anytls-alpine.sh install 8443
```

也可以省略 `8443`，安装时交互输入端口。安装完成后自动输出 `anytls://` 导入链接，
并设置 OpenRC 开机自启。SNI 固定为 `amd.com`，使用自签证书，客户端须开启跳过证书校验。
请在主机防火墙和云安全组放行所选端口的 IPv6 TCP 入站。

Alpine 3.19–3.22 使用固定的 sing-box 1.14.7 官方 musl 构建，从支持 IPv6 的
`raw.githubusercontent.com` 下载本仓库保存的原始压缩包，并按内置的官方 SHA256 校验，
无需访问 `api.github.com`；3.23 及以上使用当前 Alpine 分支的软件源。
若服务器连 raw 地址也无法访问，请手动上传脚本和官方二进制后安装。
详细操作、查看链接及修改端口命令见 [AnyTLS 使用说明](ANYTLS.md)。
