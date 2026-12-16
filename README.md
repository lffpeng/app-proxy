# 应用代理

在 Apple 芯片 Mac 上，每个应用有一个开关。打开后，新连接交给 FlClash，关闭后恢复 macOS 当前的网络设置。FlClash 的 TUN 和系统代理都可以关闭。

## 首次安装

需要 macOS 14 或更新版本、能写入 `/Applications` 的账户、Xcode Command Line Tools 和正在运行的 [FlClash](https://github.com/chen08209/FlClash/releases/latest)。缺少开发工具时，在终端运行 `xcode-select --install`，等安装完成再继续。

仓库为私有时，先接受 GitHub 协作邀请。安装 [GitHub CLI](https://cli.github.com/) 并使用获邀账户登录。已配置好 GitHub 访问的用户可直接克隆。

```sh
gh auth login --hostname github.com --git-protocol https
gh auth setup-git --hostname github.com
```

在终端执行以下命令。保留克隆到个人目录的 `app-proxy` 文件夹，后续更新会用到它。

```sh
gh repo clone lffpeng/app-proxy "$HOME/app-proxy"
"$HOME/app-proxy/update.command"
```

如果 Git 连接 GitHub 超时，可在当前终端执行 `export https_proxy=http://127.0.0.1:7890` 后重试。端口请填 FlClash 的实际混合端口。

第一次打开「应用代理」时，按界面提示安装官方 ProxyBridge。首次开关代理时，按 macOS 提示启用网络扩展并允许添加网络配置。应用会自动查找 FlClash 的混合端口或 SOCKS5 端口。

## 以后更新应用代理

在访达里打开克隆的文件夹，**双击 `update.command`**，或在终端执行以下命令。

```sh
"$HOME/app-proxy/update.command"
```

脚本从 GitHub 拉取 `main`，运行回归测试，在 Mac 上编译并校验签名，然后替换并打开 `/Applications/应用代理.app`。上次的开关保存在本机。安装版本与 GitHub 提交一致时，脚本跳过编译。工作区有已跟踪文件的改动或独立提交时，脚本会提示先处理改动。

## 使用与 AGY 更新

- Antigravity 桌面端和 Antigravity CLI（agy）各有一个开关。CLI 会从常用目录和登录终端的 PATH 中查找，多个安装位置共用开关。特殊位置可在「添加应用」中选择 agy 可执行文件。
- 正常更新 AGY 即可。应用代理在后台每 4 秒检查安装路径、可执行文件、辅助程序目录和软链接。更新时文件暂时消失，会保留原规则最多约 12 秒。若程序仍缺失，界面会提示名称，检测到程序后自动恢复。桌面端移位时，找到唯一匹配的应用会迁移原选择。
- 切换代理或刷新规则时，已有连接可能需要重连。AGY 更新后，请重开仍在运行旧版本的终端会话。可用 `agy --version` 查看版本，用 `agy models` 检查当前账号能否获取模型。
- 保持 FlClash 和应用代理运行。关闭窗口后规则继续生效，完全退出会停止代理会话。重新打开会恢复选择。ProxyBridge 意外退出时，一分钟内最多自动重连三次。

对已开启的 Antigravity 桌面版和 CLI，本机回环转发服务从 TCP 443 的 TLS 握手中读取服务器名称（SNI），把域名交给 FlClash，并原样转发加密流量。握手中没有可用域名时按原始地址转发。首次握手在收到服务端数据前断开时，最多重试一次。应用仍需先完成本机域名查询。具体网络出口由 FlClash 的规则决定。

## 开发

在仓库里运行 `./test.sh` 测试覆盖升级、路径迁移、软链接变化和 TLS 域名解析。运行 `./build.sh` 在当前目录生成使用本机临时签名的 Apple 芯片应用。需要内附 ProxyBridge 时，可通过环境变量 `APP_PROXY_BRIDGE_PACKAGE` 指定官方安装器，构建脚本会核对 SHA-256。

- [ProxyBridge 4.1.3 官方发布页](https://github.com/InterceptSuite/ProxyBridge/releases/tag/v4.1.3_Macos)
- [Apple 的透明代理扩展部署说明](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment#Deploying-a-transparent-proxy-provider)
