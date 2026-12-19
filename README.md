# KeyStream

**Ultra-lightweight, 100% local, open-source macOS push-to-talk streaming dictation.**

Hold a single modifier key (**Right Control**, **Right Option**, **Right Command**, or **Fn/Globe**), watch your speech stream live across a minimal floating caption bar at the bottom of your screen, and release. KeyStream copies the finalized transcript to your local clipboard and shows **`Copied (N words) · ⌘V`** so you can paste anywhere without leaving your terminal, browser, or editor.

- **Zero cloud calls & zero AI-lab data sharing:** Runs **Moonshine v2 Small Streaming** (123M, MIT license) completely on-device on Apple Silicon via `moonshine-swift`.
- **Zero Accessibility permission:** Uses a listen-only `CGEventTap` + local clipboard handoff, requiring strictly **Microphone** and **Input Monitoring**.
- **Native Swift 6 + AppKit (`LSUIElement`):** No Electron, no WebView, no Dock icon, non-activating click-through HUD over full-screen Spaces, Bluetooth A2DP mic protection, sleep/wake recovery, and idle model eviction.

---

## Requirements

- macOS 14.0+ on Apple Silicon (`arm64`)
- Xcode 16.3+ / Swift 6.1+ (to build from source)

---

## Build & Run From Source

```bash
git clone https://github.com/goodalexander/keystream.git
cd keystream
swift test
./scripts/build-app.sh
open dist/KeyStream.app
```

For a signed + notarized Developer ID build:

```bash
SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_KEYCHAIN_PROFILE="your-notary-profile" \
./scripts/build-app.sh
```

---

## First-Run Setup

1. Grant **Microphone** permission.
2. Grant **Input Monitoring** permission (**Accessibility** is never requested).
3. Press your preferred push-to-talk modifier key once to bind it (`Right Control` on external keyboards / Karabiner, or `Right Option` / `Right Command` on built-in MacBook keyboards).
4. Click **Download Model** once to download Moonshine v2 Small (~136 MB) into `~/Library/Application Support/KeyStream/Models`. After that, KeyStream works 100% offline.

> **Note for Terminal / iTerm2 users:** If macOS **Secure Keyboard Entry** is enabled in Terminal or iTerm2, macOS blocks all global `CGEventTap` listeners. KeyStream detects this automatically and shows a paused icon in the menu bar; disable Secure Keyboard Entry to dictate inside your terminal.

---

## Documentation

- Full engineering specification: [`docs/spec.md`](docs/spec.md)
- License: [`LICENSE`](LICENSE) (MIT)
