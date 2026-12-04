# sing-box 节点搭建脚本

## 生成 Clash 配置

生成 Clash 配置的一键搭建脚本：

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BigFishWuhu/singbox/main/singbox.sh)"
```

## Alpine AnyTLS 一键安装

适用于 Alpine Linux 3.19 及以上、OpenRC。
在 Alpine 服务器的终端中以 root 执行以下一键命令，下载脚本并打开多选菜单。

```sh
wget -O anytls-alpine.sh https://raw.githubusercontent.com/BigFishWuhu/singbox/main/anytls-alpine.sh \
  && sh anytls-alpine.sh install
```

输入编号勾选或取消，输入 `a` 全选，直接回车安装已选节点。每种模式可单独设置端口，已有节点可重装或跳过。
安装完成后输出 `anytls://` 导入链接，并设置 OpenRC 开机自启。SNI 固定为 `amd.com`，使用自签证书，客户端须开启跳过证书校验。

也可以指定单个模式和端口直接安装。

```sh
sh anytls-alpine.sh install --mode v4-v4   8443  # IPv4 入站，IPv4 出站
sh anytls-alpine.sh install --mode v4-auto 8444  # IPv4 入站，双栈出站
sh anytls-alpine.sh install --mode v6-v4   8445  # IPv6 入站，IPv4 出站
sh anytls-alpine.sh install --mode v6-auto 8446  # IPv6 入站，双栈出站
```

请在主机防火墙和云安全组放行对应地址族的 TCP 端口。IPv4 NAT 入口还需映射端口。

Alpine 3.19–3.22 使用固定的 sing-box 1.14.7 官方 musl 构建，从支持 IPv6 的
`raw.githubusercontent.com` 下载本仓库保存的原始压缩包，并按内置的官方 SHA256 校验，
无需访问 `api.github.com`；3.23 及以上使用当前 Alpine 分支的软件源。
若服务器连 raw 地址也无法访问，请手动上传脚本和官方二进制后安装。
详细操作、查看链接及修改端口命令见 [AnyTLS 使用说明](ANYTLS.md)。
