# QuotaMeter

**A multi-account quota manager for Muse**: track the quotas of multiple Muse / muse.ai
accounts and your OpenAI Codex account in one place. Rings in the macOS menu bar show each
account's remaining usage and reset countdown, with usage statistics, a daily digest, desktop
widgets and an isolated built-in web window per account. An iOS companion app provides
multi-account quota rings plus home-screen and lock-screen widgets.

If you have several Muse accounts and want to see at a glance how much quota each one has left,
which one to use first, and when each resets — that is the problem QuotaMeter solves:
unified multi-account monitoring, automatic primary-account switching, and per-account isolated
logins with no cross-talk, so you no longer have to open each account's web page to check.

[简体中文](README.md) · [日本語](README.ja.md) · [Download](#download) · [Features](#features) · [FAQ](#faq)

> **⚠️ Desktop widget signing limitation (macOS public build)**
> The public build is ad-hoc signed, and macOS ignores the bundled desktop widget
> (WidgetKit does not register ad-hoc-signed extensions), so the widget will not appear
> in the widget gallery when you install the downloaded build. This is not a bug:
> rebuild/re-sign from source with your own Apple development certificate and the widget
> works. All main-app features are unaffected.

> **Cost figures are estimates, not bills**: the Muse server only exposes usage percentages,
> not token counts. Muse amounts shown in the app are estimated ranges derived from the
> public weekly totals and API prices (marked with "≈"), useful only for comparing the
> relative consumption of accounts — never treat them as an actual bill or amount due.

## Download

**macOS (v1.3.0)**: download the latest `QuotaMeter-x.y.z.zip` from
[Releases](https://github.com/cxiang519-gif/QuotaMeter/releases), unzip it and drag the app
into your Applications folder. The app is self-signed and not notarized; on first launch,
click "Open Anyway" once in System Settings → Privacy & Security. Requires macOS 14 or later.
See the signing note above about widgets in the public build.

**iOS (source v0.11.1)**: not distributed via the App Store and no pre-signed IPA is provided.
Install by self-signing the source: build `ios/QMApp.xcodeproj` in Xcode, or run
`ios/build.sh` to produce an IPA and install it with a self-signing tool such as AltStore
(free signing needs weekly renewal). Requires iOS 17 or later; widgets need an Xcode build
signed with your own certificate.

## Screenshots

![Usage statistics: daily estimated cost stacked by account over 30 days](docs/images/usage-30d.png)

![Account breakdown: today's per-account consumption, remaining quota and reset countdowns](docs/images/account-breakdown.png)

![Desktop widget (large): remaining quota for five accounts and last 7 days of estimated cost](docs/images/widget-large.png)

Note: account names in the screenshots are examples (Account 1–5); amounts are estimated
ranges derived from public weekly totals and API prices, not bills.

## Features

### Muse multi-account management (core)

- **Unlimited Muse accounts in one place**: each account gets its own menu-bar ring
  (remaining percentage + reset countdown, color-coded badge per account); the panel lists
  weekly quota, session quota and extra-pool balance per account.
- **Primary account with automatic switching**: pick a primary account; when it drops below
  a threshold, QuotaMeter can switch the primary to the healthiest other account.
- **Isolated logins, no cross-talk**: every account has its own isolated built-in web session
  (separate WKWebView data store), so many accounts stay signed in at once without kicking
  each other out. Three sign-in methods: in-app web-window login, automatic cookie import
  from Chrome, or manual cookie paste; sessions invalidated by server-side rotation retry
  and self-heal.
- **Quota without opening windows**: once an account has signed in, quota is fetched in the
  background from the mirrored session — no web window needs to stay open.
- **Session expiry reminder**: a reminder on day 6 of the roughly 7-day session lifetime,
  tap to go straight to re-login; signed-out messages are split by cause.
- **Conversation shortcuts**: save frequent conversations per account in the panel and jump
  straight to them (primary account opens in the Muse app, others in their own web window);
  right-click in a web window to add the current conversation or copy its link.
- System notifications for key changes: quota exhausted, weekly reset, extra-pool balance.

### Usage statistics and daily digest (new in 1.3.0)

- **Usage page**: per-account consumption and estimated cost (shown as a range) for
  today / 7 / 30 days, live remaining quota and reset countdowns, stacked bar charts you
  can tap for per-account detail, one-click refresh.
- **Daily digest**: multi-line summary (total / Codex / each account's usage today and
  remaining quota); tapping the notification opens the history list; 30 days of history,
  viewable in Settings.
- **Redesigned Settings window**: sidebar layout (General / Usage / Daily Digest / Accounts);
  panels now show status and quick actions only, all settings live in the Settings window.

### Desktop widgets (macOS, new in 1.3.0)

- Three sizes: small (primary-account ring + today's estimated cost), medium (five account
  bars), large (adds a 7-day estimated-cost chart).
- Tap to open the Usage page, tap an account row to open the Accounts page, in-widget
  refresh button.
- **⚠️ Signing limitation**: the public build is ad-hoc signed and macOS ignores its widget;
  re-sign with your own Apple development certificate to use it. The main app is unaffected.

### Built-in web window per account

- Click an account to open its muse.ai web window (already signed in), with file upload,
  file download (save panel + completion notification), connector OAuth popups, and
  in-conversation link routing.
- **Floating navigation capsule**: back / forward / reload appear only after leaving the
  main site; quota auto-refreshes after login; microphone permission for voice chat.
- **Self-recovery**: blank / black / error / "timed out" / plain-text error pages reload
  automatically with backoff (without clearing your login); windows reload after coming
  back online; Cmd+Shift+R hard-reloads, Cmd+Option+R clears cache and reopens.
- **Optional keep-alive**: closing a window releases it by default to save memory; enable
  "keep conversations after close" in Settings to return instantly (up to 5 windows).

### OpenAI Codex

- 5-hour and weekly windows; hover the menu-bar ring to switch, dual bars in the panel.
- Rate-limit reset credits: count and expiry dates, reminders 3 days and 1 day before expiry.
- Token and cost statistics estimated locally from Codex session logs (price catalog from
  models.dev); data never leaves your machine.
- Weekly exhaustion forecast from recent burn rate; daily digest notification (your choice
  of time).
- **Window keeper**: sends a tiny greeting the moment the 5-hour window resets so the new
  window starts timing immediately; plan mode anchors a set number of windows per day at a
  chosen start time. The weekly window has its own toggle and is skipped automatically when
  weekly quota is too low.

### Menu bar and system panel

- Show/hide toggles for the Muse and Codex menu-bar icons (at least one always stays);
  pool mode shows the weekly-recovery countdown.
- Per-app memory / CPU / energy top 5 (plus a "System & other" summary row), one-hour
  whole-machine chart; external-drive indicator lamps (event-driven, zero polling).
- **Network monitor**: live down/up throughput chart, link speed, peak and cumulative traffic.
- The panel can be pinned and resized; all sampling runs only while the panel is open.

### More

- External-display brightness follows the built-in screen automatically (debounced detection
  and anchor mapping; a brightness bar slides out under the rings while adjusting).
- Adaptive menu-bar footprint: shrinks in steps when space is tight on notched screens, or
  enable "always keep the quota rings" to never give up space.
- Trilingual UI: Simplified Chinese / English / Japanese, following the system or set manually.
- Launch at login, compact mode (icon + percentage only), adjustable low-quota alert
  threshold, manual update check.
- Small and light: a single Swift program, no third-party dependencies; no background
  polling — fetching and sampling happen only when needed.

### iOS app (source v0.11.1)

- Multi-account Muse quota rings, reset countdowns and extra-pool display; accounts can be
  added, renamed and reordered; usage page and daily digest.
- **Home-screen widget** (segmented rings, all accounts at a glance) and **lock-screen
  widgets** (circular / rectangular).
- Per-account isolated web-window login, sessions stored on device; login state is also
  backed up to your iCloud Keychain, so accounts and logins can be restored after reinstall.
- Inline media playback in web windows, external links in a Safari sheet, iframe blank-page
  protection for Spaces; full download manager (progress, list, resume, blob downloads);
  videos open in the system fullscreen player.
- Background refresh (system-scheduled, timing not guaranteed) plus local notifications with
  action buttons for resets and low quota. Real-time push for new messages is not possible
  (no server push channel).
- iOS supports Muse accounts only (Codex is out of scope on iOS); self-signing route,
  iOS 17 minimum, no pre-signed build.

## Build from source

**macOS**: with the Xcode command-line tools installed, run `./build.sh` in the repo root
(produces `QuotaMeter.app`), or `./build.sh --install` to install into Applications and launch.
Without a local signing configuration the build is ad-hoc signed and the desktop widget will
be ignored by the system (see the signing note above); sign with your own Apple development
certificate to use the widget.

**iOS**: build `ios/QMApp.xcodeproj` in Xcode, or run `ios/build.sh` to produce an IPA and
self-sign it. The project contains no certificates, provisioning profiles or personal
configuration; sign with your own Apple ID / self-signing tool.

## FAQ

**I have several Muse accounts. How do I see all their quotas in one place?**
Add each account to QuotaMeter (Settings → add account, sign in once in its web window).
The menu-bar rings and panel then always show each account's remaining percentage and reset
countdown — no need to open each account's web page.

**Will multiple signed-in Muse accounts interfere with each other?**
No. Each account uses an isolated web session (separate data store), and quota fetching uses
each account's own session.

**What happens when my primary account runs out?**
With automatic switching on, QuotaMeter moves the primary to the healthiest remaining account
when the current one drops below your threshold; you can also set the primary manually in
the panel with one click.

**Why can't I find the desktop widget in the downloaded build?**
The public build is ad-hoc signed, and macOS ignores widget extensions with ad-hoc
signatures — that is a system signing rule, not a bug. Rebuild/re-sign from source with your
own Apple development certificate and the widget becomes available; the main app is unaffected.

**How accurate are the amounts on the Usage page?**
They are estimates. The Muse server only exposes usage percentages, not token counts, so
amounts are ranges derived from public weekly totals and API prices (marked "≈") — good for
comparing accounts' relative consumption, not a bill.

**My Codex 5-hour window keeps wasting its first stretch. How do I start it the moment it resets?**
Turn on the window keeper: the instant the window resets, the app sends a tiny greeting that
starts the new window's clock; plan mode can also anchor windows at a fixed time each day.

**Can I see Muse quota on iOS?**
Yes. The iOS app supports multi-account quota rings and home/lock-screen widgets, installed
by self-signing (e.g. AltStore) with weekly renewal.

**Is any data uploaded?**
No. Quota fetching talks only to the official muse.ai / OpenAI endpoints; Codex token
statistics are computed locally from logs. Login sessions stay on your device (on iOS they
are also backed up to your own iCloud Keychain).

## Disclaimer

QuotaMeter is an unofficial third-party tool and is not affiliated with or endorsed by
Anthropic or OpenAI; Muse, muse.ai, Codex and related names and trademarks belong to
their respective owners. Quota data comes from endpoints the services expose to signed-in
users; those interfaces and page structures may change at any time, and features may break
temporarily or permanently as a result. Please follow each service's terms of use; you use
this software at your own risk. Muse amounts shown in the app are derived estimates (see
above) and Codex costs are local-log estimates; neither is a basis for billing. The software
is provided "as is", without warranty of any kind; see the license file for details.

## License

See [LICENSE](LICENSE). Third-party notices: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Keywords: Muse multi-account manager, manage multiple Muse accounts, Muse quota
tracker, muse.ai usage limit monitor, Codex rate limit menu bar, Claude 多账号， Muse 多开，
额度监控， 额度管理.
