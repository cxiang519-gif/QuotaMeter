## 1.2.0 — 2026-12-02

- **Muse 多账号**：账号数量不限（原为两个），每号独立会话与登录；新增「网页窗登录」来源
  （另有从 Chrome 自动导入、手动粘贴），关窗不掉登录、不开窗也能取额度；账号多了面板可滚动。
- **快捷对话（Muse）**：按账号分组保存常用对话，点按直达（主账号进 Muse 应用、其余进网页窗）；
  网页窗右键可把当前对话加入快捷对话或复制链接。
- **内置网页窗补齐**：文件上传、文件下载（保存面板 + 完成/失败通知）、连接器 OAuth 授权子窗、
  对话内链接分流、空间页面兼容。
- **卡窗口计划模式**：可设开始时间与每日窗口数；修复接口滚动重置时间骗停计划模式的问题。
- **系统面板**：头部三环（GPU / 电池 / 功率）、内存改活动监视器口径、Top 5 后加「系统及其他」行；
  新增网络带（下行/上行速率曲线、链路速率、峰值、累计流量）。
- **外接屏亮度跟随**：锚点分段映射、防抖判定门、平滑动画、额度环下亮度条（仿系统「显示器」模块）。
- **菜单栏**：阶梯自适应改版（仪表盘不再被隐藏、遮挡误报防抖）、图标顺序固定与刘海避让、
  「优先保留额度环」开关与可见性自愈。
- 设置窗可滚动、可缩放；构建瘦身（包体约 1.2 MB）；日志轮转。
- 站点改版适配：订阅接口发现兼容新版页面结构、作废信号识别，改版后可自愈恢复。
- **iOS 版首次开源**（见 `ios/`）：多账号额度环、桌面/锁屏小组件、网页窗登录、下载管理、后台刷新通知。

# Changelog

## 1.1.0 — 2026-11-08

- Trilingual UI: Simplified Chinese, English and Japanese. Follows the
  system language by default; switchable in Settings → General, or from
  the language row at the bottom of either panel.
- Launch at login (Settings → General).
- Compact menu bar mode: hide the reset countdowns, keep icon + percent.
- Low-quota alert threshold is adjustable (Settings → General, percent).
- Check-for-updates button in Settings → General — manual only, opens
  the releases page; nothing checks in the background.
- Long burn-down and reset-credit lines wrap instead of overflowing in
  English and Japanese.

## 1.0.0 — 2026-11-07

First public release.

- Menu bar rings for OpenAI Codex and Muse (muse.ai): remaining percentage
  plus a compact reset countdown; the ring turns orange under 25% and red
  under 10%.
- Codex panel: 5-hour and weekly windows (hovering the menu bar item swaps
  between them), rate-limit reset credits with expiry, local token and cost
  statistics computed from Codex session logs and priced via models.dev,
  a weekly exhaustion forecast, and a once-a-day digest notification.
- Window keeper: optionally sends a tiny "hello" right after a 5-hour (and,
  optionally, weekly) window resets so a fresh window starts immediately.
  Uses the Codex responses API directly (~20 tokens per ping) with a
  `codex exec resume` fallback; skips automatically when weekly remaining
  drops under 10%.
- Muse panel: weekly usage, tokens-left label and banked (top-up) pool
  balance for up to two accounts, with renameable accounts, a primary
  account, optional automatic primary switching, and one-click opening of
  each account in the Muse app or in an isolated, pre-warmed in-app web
  view.
- Conversation shortcuts: user-defined links that open in the ChatGPT app
  via deep links, falling back to the browser.
- System monitor: per-app memory / CPU / energy top-5 lists with share
  bars measured against real totals (energy is normalized to the chip's
  design peak), one-hour sparklines, a pinnable and resizable panel.
  Sampling runs only while the panel is open.
- Notifications: reset credits expiring in 3 days / 1 day, any quota under
  15%, and window reset completion.
