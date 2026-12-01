# 官方 sing-box 构建副本

这里保存 sing-box 1.14.7 的原始 Linux musl 发布压缩包，供只有 IPv6 出口的服务器
通过 `raw.githubusercontent.com` 下载。文件不经过重新打包或修改。

官方来源：<https://github.com/SagerNet/sing-box/releases/tag/v1.14.7>。
以下 SHA256 来自官方 GitHub Release 的资产元数据，安装脚本内置相同的校验值：

```text
eeefe94753321ecf679d5f12e5e7c287889304be50a7185b975a55a6e900fc39  sing-box-1.14.7-linux-amd64-musl.tar.gz
bac1ea2997b5483704d851bc734a88bad97843c026f3458b6440b064ecc2594f  sing-box-1.14.7-linux-arm64-musl.tar.gz
```

更新时需同时更新两种架构的原始压缩包、脚本版本与校验值，验证 Alpine 3.19 上的启动和 AnyTLS 连接。
上游许可证见压缩包内的 `LICENSE`。
