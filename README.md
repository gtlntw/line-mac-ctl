# line-mac-ctl

Hybrid **macOS Accessibility (`AXUIElement`) + ScreenCaptureKit + on-device Apple Vision OCR** CLI controller for the official personal **LINE for macOS** desktop app (`jp.naver.line.mac`).

No unofficial LINE API clients, no QR session sharing, and no screenshots saved to disk.

## Permissions Required

Grant your terminal (or host app running `line-ctl`) both permissions in **System Settings → Privacy & Security**:
1. **Accessibility** — required to inspect LINE's window geometry, click rows, scroll, and paste/send text.
2. **Screen & System Audio Recording** — required to capture LINE's window in memory via `ScreenCaptureKit` for local Vision OCR (`zh-Hant`, `zh-Hans`, `en-US`, `ja-JP`).

## Build

```bash
chmod +x build.sh && ./build.sh
```

## Subcommands

All subcommands (except `dump-ax` and `--help`) emit JSON on stdout and JSON errors on stderr with exit code `1`.

```bash
./line-ctl status
./line-ctl dump-ax
./line-ctl list-chats
./line-ctl read-chat
./line-ctl open-chat "<query>"
./line-ctl open-chat --index 0
./line-ctl send-message "Hello" --to "<chat>" --dry-run
./line-ctl send-message "Hello" --to "<chat>" --expect-title "<substr>"
./line-ctl scroll list down --amount 6
./line-ctl scroll chat up --amount 6
./line-ctl daemon
./line-ctl daemon-status
./line-ctl daemon-stop
```

## Daemon Mode (Lower Latency)

Running `./line-ctl daemon` starts a persistent local process listening only on a user-only Unix domain socket (`~/.cache/line-mac-ctl/line-ctl.sock`, permissions `0600` — no network ports).

- Caches LINE's `CGWindowID` and `SCContentFilter` in memory only (automatically invalidated if LINE closes/reopens).
- Keeps ScreenCaptureKit and Apple's Vision framework warm across commands.
- Regular CLI commands automatically detect and route through the running daemon, falling back to direct execution if it isn't running.
- `read-chat` uses a single Vision OCR pass over the right pane and partitions header/messages/composer by vertical position.

## Auto-Start at Login (macOS LaunchAgent)

To keep the daemon running automatically after restarting your Mac:

```bash
./install-launchagent.sh
```

This generates `~/Library/LaunchAgents/com.line-mac-ctl.daemon.plist`, validates it with `plutil -lint`, and loads it into your GUI login session (`Aqua`) with `RunAtLoad` and `KeepAlive`. Logs go to `~/.cache/line-mac-ctl/daemon.log` and `daemon.err.log`.

> **Permissions note:** When running standalone under `launchd`, macOS TCC does **not** inherit permissions from your terminal or editor. Grant **Accessibility** and **Screen & System Audio Recording** directly to the compiled `line-ctl` binary once, then restart the agent:
> ```bash
> launchctl kickstart -k "gui/$(id -u)/com.line-mac-ctl.daemon"
> ```

To disable and remove the LaunchAgent:

```bash
./uninstall-launchagent.sh
```

## Safety Notes

- `send-message` checks the right-pane header via OCR against `--expect-title` (or `--to`) before pasting or pressing Return, aborting if they don't match.
- Use `--dry-run` to paste into the input box without sending.
- Text is entered via clipboard paste (`Cmd+V`) to support Chinese/Unicode reliably; the previous plain-text clipboard value is automatically restored afterward.
- Reading (`list-chats`, `read-chat`) works without bringing LINE to the foreground as long as the window isn't minimized.
