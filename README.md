# sb — sing-box 一键管理脚本

在 VPS 上一键部署 **VLESS + Reality (Vision, 无域名)**、**Hysteria2**、**TUIC**、**AnyTLS**，并导出给 Android 官方客户端 SFA 或第三方客户端使用。

## 安装

仓库: https://github.com/dayuvslly/sb

用 root 执行（一键复制）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/dayuvslly/sb/main/sb.sh)
```

安装完成后，输入 `sb` 打开菜单。

没有 `curl` 或网络访问 GitHub 较慢时，可以先下载再运行：

```bash
wget -O sb.sh https://raw.githubusercontent.com/dayuvslly/sb/main/sb.sh && bash sb.sh
```

## 更新

```bash
sb self-update    # 更新脚本
sb update         # 更新 sing-box 内核（自动备份、校验、失败回滚）
```

## 功能

- 添加 / 更改 / 删除 Reality、Hysteria2、TUIC、AnyTLS，端口默认随机高位端口
- Reality 伪装域名按 VPS 所在地区实时测速挑选（TLS1.3 + H2 + X25519）
- 升级内核前自动备份，新内核不兼容时自动回滚；`sb backup` / `sb restore`
- 自动开启 BBR + FQ
- 支持 IPv4 / IPv6 / 域名作为连接地址
- 导出方式：
  - `sb file`：生成 `sfa.json`，并显示 SSH 下载到桌面的命令
  - `sb sz`：通过 Xshell / MobaXterm / SecureCRT 直接发到桌面
  - `sb print`：在终端打印 JSON
  - `sb qr`：SFA 扫码导入（一次性 URL 二维码）
  - `sb info`：`vless://`、`hy2://`、`tuic://`、`anytls://` 分享链接和二维码（第三方客户端）
- `sb doctor` 自检，`sb update` 更新内核，`sb self-update` 更新脚本

## 常用命令

```
sb                 打开菜单
sb add reality     添加 Reality
sb add hy2         添加 Hysteria2
sb add tuic        添加 TUIC
sb add anytls      添加 AnyTLS
sb info            查看配置 / 链接 / 二维码
sb file            导出 sfa.json
sb host            设置连接地址
sb doctor          自检
sb uninstall       卸载
```

## 说明

- 需要 root、systemd，支持 Debian / Ubuntu / CentOS / RHEL 系。
- sing-box 内核通过官方安装脚本 `https://sing-box.app/install.sh` 安装。
- Hysteria2 默认使用自签证书，客户端需开启 `insecure`；也可以在添加时填写自己的证书路径。
- 客户端模板默认面向 sing-box 1.14 及以上版本；旧版 SFA 在「工具」菜单里切换为兼容模板。
- 自签证书下，SFA 配置使用证书指纹固定；第三方客户端的分享链接需要开启「跳过证书验证」。
- 云厂商的安全组需要手动放行脚本提示的端口。

## 许可

MIT
