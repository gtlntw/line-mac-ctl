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
```

## Safety Notes

- `send-message` checks the right-pane header via OCR against `--expect-title` (or `--to`) before pasting or pressing Return, aborting if they don't match.
- Use `--dry-run` to paste into the input box without sending.
- Text is entered via clipboard paste (`Cmd+V`) to support Chinese/Unicode reliably; the previous plain-text clipboard value is automatically restored afterward.
- Reading (`list-chats`, `read-chat`) works without bringing LINE to the foreground as long as the window isn't minimized.
