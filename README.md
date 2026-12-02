# QuotaMeter（额度环）

简体中文 · [English](README.en.md) · [日本語](README.ja.md)

**Muse 多账号额度管理工具**：同时管理多个 Muse / muse.ai 账号和 OpenAI Codex 账号的额度。
macOS 菜单栏常驻圆环显示每个账号的剩余用量与重置倒计时，附带 iOS 版（多账号额度环 + 桌面/锁屏小组件）。

有多个 Muse 账号、想在一个地方看清每个号还剩多少额度、哪个号先用、什么时候重置——这就是 QuotaMeter 解决的问题：
多账号统一监控、主账号自动切换、每号独立登录互不串号，不用再逐个打开网页查额度。

[English summary](#english-summary) · [下载](#下载) · [功能](#功能) · [常见问题](#常见问题)

## 下载

**macOS 版**：到 [Releases](https://github.com/cxiang519-gif/QuotaMeter/releases) 下载最新版
`QuotaMeter-x.y.z.zip`，解压后把应用拖进「应用程序」文件夹。应用为自签名、尚未公证，
首次打开需在 系统设置 → 隐私与安全性 点一次「仍要打开」。要求 macOS 14 或更高。

**iOS 版**：不经 App Store 分发，提供源码自签安装：用 Xcode 打开 `ios/QMApp.xcodeproj` 构建，
或运行 `ios/build.sh` 生成 IPA，再用 AltStore 等自签工具装到自己的 iPhone（免费签名需每周续签一次）。
要求 iOS 17 或更高。

<img src="docs/images/menubar.png" width="374" alt="菜单栏额度环">
<img src="docs/images/claude-panel.png" width="280" alt="Muse 多账号面板">
<img src="docs/images/codex-panel.png" width="290" alt="Codex 面板">
<img src="docs/images/system-panel.png" width="725" alt="系统资源面板">

## 功能

### Muse 多账号管理（核心功能）

- **任意多个 Muse 账号统一管理**：账号数量不限，每个号在菜单栏有自己的额度环
  （剩余百分比 + 重置倒计时，环上彩色角标区分账号），面板里逐号列出周额度、会话额度与额外池余额。
- **主账号与自动切换**：设一个主账号；主号额度低于阈值时，可自动切换到最健康的另一个账号。
- **每号独立登录、互不串号**：每个账号有自己隔离的内置网页窗会话（WKWebView 独立数据仓），
  多开多个账号同时在线，不会互相顶号。登录方式三种：网页窗登录（在应用内网页里登一次即可）、
  从 Chrome 自动导入 Cookie、手动粘贴 Cookie；会话被服务端轮换失效时有自愈重试。
- **不开窗也能看额度**：账号登录过一次后，后台凭镜像会话直接取数，不需要把网页窗开着。
- **每号内置网页窗**：点账号即可打开该号的 muse.ai 网页窗（已登录状态），支持文件上传、
  文件下载（保存面板 + 完成通知）、连接器 OAuth 授权弹窗、对话内链接分流打开。
- **快捷对话**：把常用对话按账号存进面板，点一下直达（主账号可直接在 Muse 应用里打开，
  其余账号在自己的网页窗里打开）；在网页窗里右键即可「把当前对话加入快捷对话」或复制链接。
- 额度用完、每周重置、额外池余额等关键变化有系统通知。

### OpenAI Codex

- 五小时与每周两个额度窗口，菜单栏圆环悬停切换，面板双条展示。
- 重置券（rate-limit reset credits）数量与到期日，过期前 3 天、1 天提醒。
- Token 量与费用统计：本地读取 Codex 会话日志估算（价格目录来自 models.dev），数据不出本机。
- 按近期消耗速度预测周额度耗尽时间；每日小结通知（时间自选）。
- **卡窗口**：五小时窗口重置后自动发出一句极小的问候，让新窗口立即开始计时；
  计划模式可设定每天锚定窗口的时间与数量。周窗口有独立开关，周额度过低时自动跳过。

### 系统资源面板

- 按应用分组的内存 / CPU / 能耗 Top 5（附「系统及其他」汇总行），整机一小时曲线。
- **网络监控**：下行 / 上行实时速率曲线、链路协商速率、峰值与累计流量。
- 面板可钉住、可缩放；所有采样只在面板打开时运行，关掉即停。

### 其他

- 外接显示器亮度自动跟随内建屏（带防抖判定与锚点映射，跟随变化时额度环下方滑出亮度条）。
- 菜单栏空间自适应：刘海屏空间不足时自动收缩形态（阶梯），也可开「优先保留额度环」永不让位。
- 三语界面：简体中文 / English / 日本語，跟随系统或手动切换。
- 开机自启、极简模式（只留图标与百分比）、低额提醒阈值可调、手动检查更新。
- 小而美：单个 Swift 程序、无第三方依赖、自签名包体约 1.2 MB；无后台轮询，
  取数与采样都只在需要的时刻发生。

### iOS 版

- 多个 Muse 账号的额度环、重置倒计时与额外池显示，账号可增删、改名、排序。
- **主屏幕小组件**（分段环样式，多账号一览）与**锁屏小组件**（圆形 / 矩形）。
- 每号独立网页窗登录，会话保存在本机；登录态另有 iCloud 钥匙串备份，
  删除重装后可恢复账号名单与登录。
- 完整的下载管理：进度显示、下载列表、断点续传、页面内生成的文件（blob）也能下载；
  点视频自动进系统全屏播放器。
- 后台刷新（系统调度）＋本地通知：额度重置、剩余过低时提醒。
- iOS 版目前只支持 Muse 账号（Codex 不在 iOS 版范围内）。

## 从源码构建

**macOS**：装好 Xcode 命令行工具后，在仓库根目录运行 `./build.sh`（生成 `QuotaMeter.app`），
或 `./build.sh --install` 直接装到「应用程序」并启动。

**iOS**：用 Xcode 打开 `ios/QMApp.xcodeproj` 构建，或运行 `ios/build.sh` 生成 IPA 后自签安装。
工程不包含任何证书、描述文件或个人配置，签名请用自己的 Apple ID / 自签工具完成。

## 常见问题

**有好几个 Muse 账号，怎么统一看每个号的额度？**
把账号逐个加进 QuotaMeter（设置里添加账号，各自在网页窗里登录一次），
之后菜单栏圆环和面板会一直显示每个号的剩余百分比与重置倒计时，不用再逐个登网页查。

**多个 Muse 账号同时登录会不会串号？**
不会。每个账号使用独立隔离的网页会话（独立数据仓），多开互不影响；
取数也按账号各自的会话进行。

**主账号额度用完了怎么办？**
开启自动切换后，QuotaMeter 会在主号低于阈值时把主账号切到剩余最健康的另一个号；
也可以在面板里一键手动设为主账号。

**Codex 的 5 小时窗口总是浪费掉一段，怎么让窗口一重置就开始计时？**
打开「卡窗口」：窗口重置的瞬间应用会自动发出一句极小的问候触发新窗口计时；
计划模式还能指定每天在固定时间锚定窗口。

**iOS 上能看 Muse 额度吗？**
可以。iOS 版支持多账号额度环与桌面/锁屏小组件，自签安装（AltStore 等），需要每周续签一次。

**数据会上传吗？**
不会。额度取数只与 muse.ai / OpenAI 官方接口通信；Codex 的 token 统计在本机读日志计算。
登录会话只保存在本机（iOS 版另有 iCloud 钥匙串备份，存在你自己的 iCloud 里）。

## English Summary

QuotaMeter is a multi-account quota manager for **Muse (muse.ai)** and **OpenAI Codex**.
The macOS menu bar app shows one ring per account — remaining usage and reset countdown —
for an unlimited number of Muse accounts, each with its own isolated in-app web session
(no account cross-talk), automatic primary-account switching, per-account quick links to
conversations, and a built-in web window per account. It also tracks Codex 5-hour/weekly
windows, reset credits with expiry alerts, local token/cost statistics, and a window keeper
that starts a fresh 5-hour window the moment it resets. A system panel shows per-app
memory/CPU/energy top-5 and live network throughput. The iOS companion app provides
multi-account Muse quota rings plus home-screen and lock-screen widgets, installed by
self-signing (e.g. AltStore). Single-file Swift, no third-party dependencies, sampling only
while the panel is open.

Keywords: Muse multi-account manager, manage multiple Muse accounts, Muse quota
tracker, muse.ai usage limit monitor, Codex rate limit menu bar, Claude 多账号， Muse 多开，
额度监控， 额度管理.

## 许可

见 [LICENSE](LICENSE)。第三方声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
