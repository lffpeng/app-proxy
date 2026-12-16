# 应用代理

面向 Apple 芯片 Mac，要求 macOS 14 或更新版本。从 Finder 打开「应用代理」。每个应用有一个开关。打开后，该应用的新连接会交给 FlClash。关闭后，连接恢复使用 macOS 当前的网络设置。

- 应用会检测 FlClash 的混合端口或 SOCKS5 端口并检查是否可用。FlClash 的 TUN 和系统代理都可以关闭，保持 FlClash 运行即可。
- 安装的 Antigravity 桌面版和 **Antigravity CLI（agy）** 会各显示一行。CLI 自动从常用目录和终端 PATH 中查找，也可以通过「添加应用」手动选择 agy 可执行文件。多个安装位置共用 CLI 开关。
- 运行期间会定期检查 Antigravity 和 agy 的安装路径、软链接和文件替换。检测到变化后会自动刷新已开启的规则。ProxyBridge 意外退出时，一分钟内最多自动重连三次。
- 第一次使用时，按界面提示安装随包提供的官方 ProxyBridge，再按 macOS 提示启用它的网络扩展并允许添加网络配置。
- 关闭窗口后，代理规则继续生效。完全退出「应用代理」会停止本次会话。打开时会恢复上次保存的选择。

切换会刷新 ProxyBridge 会话，部分现有代理连接可能需要重连。代理收到连接之后，仍由 FlClash 决定用哪个出口。应用包之外的独立服务有各自的代理设置。

对已开启的 Antigravity 桌面版和 CLI，应用代理会通过仅监听本机回环地址的转发服务，从 TCP 443 的 TLS 握手中读取服务器名称（SNI），把域名交给 FlClash 解析，原样转发加密流量。若握手中没有可用域名，会按原始地址转发。首次握手在收到服务端数据前断开时，最多重试一次。应用仍需先完成本机域名查询，系统 DNS 完全不可用时可能在建立连接前报错。

## 构建

安装 Xcode Command Line Tools 后，在此目录运行 `./build.sh` 构建 Apple 芯片版。设置环境变量 `APP_PROXY_BRIDGE_PACKAGE` 并指向官方的 4.1.3 安装包，即可将安装器一起打包。构建默认使用本机临时签名，转发包里的应用代理尚未提交 Apple 公证。

- [ProxyBridge 4.1.3 官方发布页](https://github.com/InterceptSuite/ProxyBridge/releases/tag/v4.1.3_Macos)
- [Apple 的透明代理扩展部署说明](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment#Deploying-a-transparent-proxy-provider)

## 回归测试

在项目目录用 zsh 运行以下命令，检查 CLI 更新、软链接变化、独立开关和 TLS 域名解析。测试在临时目录内模拟升级。

```sh
test_dir=$(mktemp -d)
swiftc -target arm64-apple-macosx14.0 Sources/{ProxyRouting,FlClash,ListedApp,ClientHello,HostnameRelay}.swift Tests/AntigravityRegression.swift -o "$test_dir/AntigravityRegression"
"$test_dir/AntigravityRegression"
```
