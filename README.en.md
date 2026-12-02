# QuotaMeter

[简体中文](README.md) · English · [日本語](README.ja.md)

**Multi-account quota manager for Muse (muse.ai) and OpenAI Codex.**
A macOS menu bar app that shows one ring per account — remaining usage and a
compact reset countdown — for as many Muse accounts as you have, plus an
iOS companion app with home-screen and lock-screen widgets.

If you juggle several Muse accounts and want every account's remaining
quota, reset time, and top-up balance in one place — without signing in and
out of web pages — this is the tool: unified multi-account monitoring,
automatic primary-account switching, and a fully isolated signed-in session
per account.

## Download

**macOS**: get `QuotaMeter-1.2.0.zip` from the
[v1.2.0 release page](https://github.com/cxiang519-gif/QuotaMeter/releases/tag/v1.2.0),
unzip, and move the app into your Applications folder. The build is ad-hoc
signed and not notarized yet, so the first launch needs one trip to
System Settings → Privacy & Security → "Open Anyway". Requires macOS 14+.

**iOS**: not distributed through the App Store. Build `ios/QMApp.xcodeproj`
in Xcode, or run `ios/build.sh` to produce an IPA and self-sign it onto your
own iPhone (e.g. with AltStore; free signing needs a weekly refresh).
Requires iOS 17+.

<img src="docs/images/menubar.png" width="374" alt="Menu bar items">
<img src="docs/images/claude-panel.png" width="280" alt="Muse multi-account panel">
<img src="docs/images/codex-panel.png" width="290" alt="Codex panel">
<img src="docs/images/system-panel.png" width="725" alt="System panel">

## Features

### Muse multi-account management (core)

- **Unlimited Muse accounts, one ring each**: remaining percentage and
  reset countdown in the menu bar (color-badged per account); the panel lists
  every account's weekly usage, session usage, and top-up pool balance.
- **Primary account with automatic switching**: when the primary runs below
  your threshold, the healthiest other account takes over (or switch manually
  in one click).
- **Isolated per-account sessions — no cross-talk**: every account gets its
  own in-app web session (separate WKWebView data store), so many accounts
  stay signed in at once. Three sign-in methods: in-app web-window login
  (recommended), automatic cookie import from Chrome, or manual cookie paste.
  Sessions that the server rotates are healed automatically.
- **Quota without opening any window**: after one sign-in, usage is fetched
  in the background from the mirrored session.
- **A built-in web window per account**: opens that account's muse.ai
  already signed in, with file uploads, downloads (save panel + completion
  notifications), connector OAuth popups, and in-conversation link handling.
- **Quick conversations**: save favorite conversations per account in the
  panel and jump straight in (the primary account opens in the Muse app,
  others in their own web window). Right-click in a web window to add the
  current conversation or copy its link.
- Notifications for quota exhaustion, weekly resets, and pool changes.

### OpenAI Codex

- 5-hour and weekly rate-limit windows; hovering the menu bar item swaps
  between them, the panel shows both with bars.
- Rate-limit reset credits with expiry dates, notified 3 days and 1 day ahead.
- Token and cost statistics computed locally from Codex session logs
  (`~/.codex/sessions`), priced with the [models.dev](https://models.dev)
  catalog. Data never leaves your machine.
- Weekly exhaustion forecast from your recent burn rate, and a daily digest
  notification at an hour you choose.
- **Window keeper**: right after a 5-hour window resets, a tiny "hello" is
  sent so a fresh window starts immediately; a scheduled mode can anchor a
  set number of windows per day. The weekly window has its own switch, and
  the ping is skipped when weekly remaining is low.

### System monitor

- Per-app **memory / CPU / energy** top-5 lists (grouped by app, with a
  "System & others" roll-up row) and one-hour whole-machine sparklines.
- **Network band**: live download/upload rate curves, negotiated link rate,
  peak rates, and cumulative traffic.
- The panel can be pinned and resized. Sampling runs **only while the panel
  is open**.

### Other

- External-display brightness automatically follows the built-in display
  (debounced, anchor-mapped, with a Control-Center-style brightness strip).
- Menu bar space adaptation for notched screens, with an optional
  "always keep the quota rings" priority mode.
- Trilingual UI: Simplified Chinese / English / Japanese.
- Launch at login, minimal mode (icon + percent only), adjustable low-quota
  alert threshold, manual update check.
- Small by design: a single Swift program, no third-party dependencies,
  ~1.2 MB ad-hoc signed bundle, no background polling — fetching and
  sampling happen only when needed.

### iOS app

- Quota rings, reset countdowns, and top-up balances for multiple Muse
  accounts; accounts can be added, renamed, reordered, and deleted.
- **Home-screen widgets** (segmented-ring style) and **lock-screen widgets**
  (circular / rectangular).
- Per-account web-window sign-in; sessions are kept on device and backed up
  to iCloud Keychain, so a delete + reinstall restores your accounts.
- Full download manager: progress, a downloads list, resume, and support
  for page-generated (blob) files; videos open in the system fullscreen
  player.
- Background refresh (system-scheduled) with local notifications for resets
  and low quota. The iOS app covers Muse accounts only (no Codex).

## Build from source

**macOS**: with the Xcode Command Line Tools installed, run `./build.sh`
(builds `QuotaMeter.app`) or `./build.sh --install` (installs to
Applications and launches).

**iOS**: open `ios/QMApp.xcodeproj` in Xcode, or run `ios/build.sh`.
The project contains no certificates, provisioning profiles, or personal
configuration — sign with your own Apple ID / self-signing tool.

## Setup

### Codex
Nothing to do — if the Codex CLI works on your machine, the ring lights up.

### Muse (muse.ai)
Add an account in **Settings…**, then sign in once inside that account's
web window (open it from the panel). That is all — the session is mirrored
for background fetching and survives window closes and app restarts.

Alternatives, selectable per account as the cookie source:

- **Automatic (Chrome)**: imports the account's muse.ai cookies from a
  Chrome profile you pick.
- **Manual paste**: in Chrome, open DevTools (`⌥⌘I`) → **Network** → reload
  muse.ai → click any request → copy the full **Cookie** request header and
  paste it into the account's Cookie field in Settings.

Cookies live only in the app's `UserDefaults` on your Mac and are sent only
to `muse.ai`. They are never logged.

## Privacy

Everything is computed and stored on your Mac. There is no telemetry, no
analytics, and no server of ours. Network traffic goes only to `muse.ai`,
`chatgpt.com` (with your own credentials), and `models.dev` (public price
catalog, cached for 24h).

## How it works

- **Muse**: `POST https://muse.ai/` server action with your cookie;
  percent-based usage, top-up balance, reset time. Adapted protocol,
  reimplemented — see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- **Codex**: `GET chatgpt.com/backend-api/wham/usage` and
  `/wham/rate-limit-reset-credits` with the Codex CLI OAuth token.
- **Stats**: local session-log scan (`token_count` events), per-file caching
  so unchanged logs are never rescanned.
- **System monitor**: `proc_pid_rusage` footprints and energy accounting,
  plus `getifaddrs` network counters, sampled at 4-second intervals only
  while the panel is open.

## Disclaimer

Unofficial tool. Not affiliated with Meta or OpenAI. It talks to
undocumented endpoints using **your own** credentials, locally:

- muse.ai — the `fetchSubscriptionAction` server action
- chatgpt.com — `/wham/usage`, `/wham/rate-limit-reset-credits`, and
  `/backend-api/codex/responses` (the window-keeper ping)

These are not public APIs. They can change, break, or stop working at any
time, and using them may be subject to each service's terms. Use at your
own risk. The optional window-keeper ping posts a real (tiny) message
through your own Codex account — that is exactly what it is for, and it is
off by default.

## Localization

The UI is available in Simplified Chinese, English and Japanese. It
follows your system language by default; you can switch it in
**Settings… → General** (the app relaunches to apply). Translations live
in `Sources/l10n.swift` — PRs for more languages are welcome.

## License

[MIT](LICENSE). Third-party credits: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
