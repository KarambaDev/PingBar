# PingBar

A native macOS menu bar app for pinging several hosts at once.
Pure Swift (AppKit + SwiftUI), no Python/Node or other runtimes.
Pings go through the system `/sbin/ping -c 1`; a host can also be probed
with an HTTPS HEAD request instead.

## What it shows

One menu bar item per host: signal-strength bars (0–4) plus the average
latency in ms. `…` means no data yet, `∅` means no response.

Colors are **relative** to an adaptive per-session baseline (EMA, α = 0.08):

- 🟢 **green** — latency is close to the session average (window average < 2× baseline);
- 🟠 **orange** — latency grew sharply (> 2× baseline; > 3× is "grew a lot");
- 🔴 **red** — packet loss (≥ 5% over a window of 20 probes).

Clicking an item opens a popover: the host list (average, session baseline,
jitter, loss), adding and removing hosts, and the probe interval (2/5/10/30 s).
Settings are stored in `UserDefaults`.

## Requirements

- macOS 14 or later
- Xcode Command Line Tools (`xcode-select --install`)

## Build

```bash
git clone https://github.com/KarambaDev/PingBar.git
cd PingBar
./build.sh
```

The script compiles with `xcrun swiftc -O` and produces `PingBar.app` with an
ad-hoc signature (`codesign --sign -`).

## Run

```bash
open PingBar.app
```

## Launch at login (LaunchAgent)

The LaunchAgent starts the app from the directory you built it in, so keep
the clone where it is. Run from the repository root:

```bash
sed "s|__APP_DIR__|$PWD|" dev.karamba.pingbar.plist > ~/Library/LaunchAgents/dev.karamba.pingbar.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.karamba.pingbar.plist
```

PingBar then starts automatically after every login (`RunAtLoad`).

Restart it manually:

```bash
launchctl kickstart -k gui/$(id -u)/dev.karamba.pingbar
```

## Uninstall

```bash
launchctl bootout gui/$(id -u)/dev.karamba.pingbar
rm ~/Library/LaunchAgents/dev.karamba.pingbar.plist
defaults delete dev.karamba.pingbar   # saved hosts and interval
```

Then delete the cloned directory.

## License

[MIT](LICENSE)
