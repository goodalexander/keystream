# KeyStream — Lightweight Open-Source macOS Push-to-Talk Dictation Specification

**Status:** Pre-Implementation Specification · **License:** MIT · **Target:** macOS 14.0+ (Apple Silicon `arm64`) · **Language (v1):** English  
**Scope Estimate:** Minimal v1 utility (~1,500–2,500 lines of native Swift + one prebuilt C/ONNX streaming library)

---

## 1. Purpose and Non-Goals

KeyStream is a minimal, MIT-licensed macOS menu-bar utility for push-to-talk dictation into any application. The user holds a single modifier key, watches spoken words stream across a floating caption bar at the bottom of the active display, and releases the key. KeyStream copies the finalized plain-text transcript to the local macOS clipboard and displays a brief confirmation pill (`Copied (N words) · ⌘V`) so the user can paste into any terminal, browser, chat client, or editor with `⌘V`.

All audio capture and speech recognition execute locally on Apple Silicon. Cloud transcription gateways (including Vercel AI Gateway, whose Zero Data Retention policy explicitly excludes transcription, speech, and realtime models) and default realtime APIs (such as OpenAI `/v1/realtime`, which retains abuse-monitoring logs for 30 days without an enterprise ZDR contract) cannot guarantee zero third-party retention for live streaming voice. Local inference eliminates API keys, per-minute billing, network latency, and third-party exposure of spoken prompts.

### Explicitly Out of Scope for v1
- **Cloud transcription or LLM text rewriting.** Output is fast, verbatim, punctuated speech-to-text from a single local model. Post-processing cleanup is deferred past v1.
- **Synthetic keystroke injection (Auto-Paste).** KeyStream writes to the clipboard and relies on user `⌘V`. Avoiding simulated keystrokes eliminates macOS Accessibility permission, terminal paste quirks, and clipboard-restore race conditions.
- **Multiple ASR engines or model-tier matrices.** v1 ships one local engine (`Moonshine v2 Small`, MIT) behind a thin Swift protocol so alternative engines (Moonshine Medium, FluidAudio Parakeet, Apple `SpeechAnalyzer`) can be added in v1.1 without complicating v1.
- **Non-English languages, continuous wake-word listening, speaker diarization, file batching, auto-updaters, or Intel/Windows/Linux builds.**

---

## 2. User-Facing Behavior and Side-Effect Contract

KeyStream has two UI surfaces: a monochrome menu-bar icon (no Dock icon) and a passive, click-through bottom caption bar. Exact numeric timings and limits are defined once in [Section 3](#3-authoritative-constants-and-resource-targets).

### 2.1 Side-Effect Boundary

| User Action | Expected Behavior & Exact Side Effects |
| :--- | :--- |
| **First launch (unconfigured)** | Opens a 3-step onboarding sheet (Microphone permission, Input Monitoring permission, 1-press PTT key bind + model download). Never requests Accessibility permission. |
| **Subsequent launches** | Adds the menu-bar icon and installs a read-only keyboard tap. Opens no window, loads no model weights, and opens no microphone stream. |
| **Explicit model download** | Downloads the pinned `Moonshine v2 Small` archive (~120 MB) over HTTPS into Application Support, verifies its bundled SHA-256 digest, and moves it atomically into place. Zero network traffic occurs afterward. |
| **Brief PTT tap or fast shortcut** (released or paired with another key/click within the shortcut guard) | No side effects: microphone stays closed, model does not load, caption bar does not appear, clipboard is untouched. |
| **Holding PTT past the shortcut guard** | Opens the microphone (macOS shows its orange microphone indicator), displays the click-through bottom caption bar without taking focus, and streams live words. |
| **Slow modifier shortcut or modifier-click** (second key or mouse click before any word is recognized) | Cancels dictation silently, closes the microphone, hides the caption bar, and leaves the clipboard untouched. **Trade-off disclosure:** Because the shortcut guard has already elapsed, the macOS orange microphone indicator may flash briefly. |
| **Pressing `Esc` while dictating** | Stops the microphone, discards buffered audio, hides the caption bar, and leaves the clipboard untouched. **Trade-off disclosure:** Because KeyStream uses a listen-only event tap (no Accessibility permission), `Esc` is also delivered to the focused application (e.g., exiting Vim insert mode or closing a dialog). |
| **Releasing PTT after speaking** | Closes the microphone, finalizes trailing words, normalizes whitespace, writes plain text to the local macOS clipboard (blocked from Universal Clipboard sync by default), appends to a memory-only list of recent session transcripts, and displays `Copied (N words) · ⌘V`. |
| **Releasing PTT after silence only** | Closes the microphone, shows `No speech detected`, and leaves the existing clipboard untouched. |
| **Clicking a recent item in Menu Bar** | Copies that memory-only transcript onto the local macOS clipboard. |
| **Quitting KeyStream** | Unloads the speech model, clears memory-only session history, and exits. KeyStream writes zero audio or transcript files to disk. |

### 2.2 Controls and Visible States

- **Menu Bar Menu:**
  - Status header (`Ready`, `Paused · Secure Input active`, or `Permission needed`).
  - **Recent Session Transcripts** (memory-only FIFO list; click to re-copy; *Clear History*).
  - **Push-to-Talk Key:** Interactive *"Press Key to Bind…"* (binds whichever single modifier the user physically presses: `Right Control`, `Right Option`, `Right Command`, or `Fn/Globe`). Onboarding never assumes an external keyboard has a physical Right Control key (Apple MacBooks and Apple Magic Keyboards omit it); users with physical Right Control or Karabiner-Elements press it once to bind it, while skipped setup defaults to `Right Option`. Selecting `Fn/Globe` shows a required reminder to set *System Settings → Keyboard → Press 🌐 key to → Do Nothing*.
  - **Microphone Input:** *Prefer Built-In Mic When Bluetooth Output Active* (default, preventing AirPods/Bluetooth headsets from dropping into 8 kHz HFP call mode), *System Default*, or a specific connected device.
  - **Clipboard Privacy:** *Local Mac Only* (on by default; blocks Universal Clipboard sync) and *Conceal From Clipboard Managers* (off by default; adds `org.nspasteboard.ConcealedType` so compliant clipboard managers skip logging).
  - **Idle Unload Timeout**, **Launch at Login**, **Permissions Check**, and **Quit**.
- **Caption Bar Visual & Accessibility Rules:**
  - Anchors horizontally centered above the Dock on the screen containing the focused window (falling back to the pointer display), passing all clicks through (`ignoresMouseEvents = true`) and never stealing focus.
  - Renders up to two auto-scrolling lines: finalized segments at full contrast, active provisional phrase dimmed, a live mic-level pulse on the left, and a muted `Esc cancels (passes through)` hint on the right.
  - Respects macOS **Reduce Motion** (opacity cross-fade instead of slide), **Increase Contrast** (crisp border), and system font scaling; menu bar and onboarding controls carry standard AppKit/SwiftUI accessibility labels.
  - Errors (`Microphone unavailable`, `No microphone signal`, `Microphone disconnected`, `Transcription timed out`, `Engine error`) render in a distinct amber pill and are never disguised as `No speech detected`.

### 2.3 Privacy Boundaries (Honest Scope)
- **What KeyStream guarantees:** Zero network traffic during dictation; zero audio files, transcript databases, or custom log files written to disk; zero Accessibility permissions; no keystroke logging; operational counters emit only non-content metadata via macOS `os.Logger` with `.private` redaction.
- **What macOS and third-party tools can still observe:** While KeyStream overwrites its own unmanaged PCM ring buffer at session end, transient audio copies inside CoreAudio/`AVAudioConverter` and ONNX Runtime buffers plus Swift `String` transcript values reside in standard process memory until reclaimed or app exit. Writing finalized text to `NSPasteboard.general` exposes it to locally installed third-party clipboard managers unless *Conceal From Clipboard Managers* is enabled and honored by that manager.

---

## 3. Authoritative Constants and Resource Targets

Every timing, limit, and hardware gate is defined once below. Performance and memory numbers are **pre-implementation targets** to be calibrated and verified on reference M1 and M3 hardware in Spike 1 before v1.0 release.

| Constant / Budget | Value / Target | Rule / Fallback |
| :--- | :--- | :--- |
| `shortcutGuardMs` | **80 ms** (configurable `60–200 ms`) | Neither `AVAudioEngine.start()` nor `engine.warmUp()` runs during `0..shortcutGuardMs`. Keeps total key-down to capture (~105–125 ms on built-in/wired mic) inside typical human press-to-speech onset (~150–250 ms) while filtering fast taps and rapid shortcuts. |
| `lateShortcutMs` | **600 ms** after `Recording` entry | Secondary key or mouse click while zero words have been emitted cancels cleanly to `Cancelled → Idle`. `scrollWheel` is excluded so trackpad momentum never causes false cancels. |
| `safetyCapSec` | **600 s** (amber countdown at **570 s**) | Auto-transitions to `Finalizing` to guard against stuck keys. |
| `watchdogIntervalMs` | **250 ms** (only in `Armed` / `Recording`) | Polls `CGEventSource.keyState` to recover from missed key-up events. |
| `zeroSignalSec` | **2.0 s** of continuous exact-zero PCM | Transitions to `ErrorToast` (`No microphone signal`). |
| `flushDeadlineMs` | **1,500 ms** (warm) / **3,000 ms** (cold-wake drain) | Commits salvageable text as `Copied (N words, partial) · ⌘V`, or transitions to `ErrorToast` (`Transcription timed out`) if no text exists. |
| `toastDurationMs` | Copied **1,800 ms** · Empty **1,200 ms** · Error/Permission **2,500 ms** | Any fresh `pttDown` immediately interrupts an active toast. |
| `wakeSettleMs` | **1,500 ms** | Proactive background `AVAudioEngine` rebuild + `prepare()` after `didWake` or audio route change. |
| `idleUnloadSec` | **300 s** default (`120 s` / `300 s` / `900 s` / `Never`) | Calls `engine.unload()` after inactivity; also evicts immediately when idle on macOS memory pressure `.warning`/`.critical`. |
| `sessionHistoryCap` | **10 entries**, max **16 KB** each | RAM-only FIFO; cleared in `applicationWillTerminate`. |
| `pcmFormat` | **16 kHz, 1-ch Float32 PCM**, **80 ms** frames (1,280 samples) | Converted on audio tap queue; 30 s circular ring buffer (~1.92 MB). |
| `tapCallbackCeiling` | **< 0.5 ms** per callback | Zero blocking work on the `CGEventTap` thread; yields into a bounded FIFO `AsyncStream`. |
| Signed `.app` size (`arm64`) | **≤ 25 MB** (excl. downloaded model) | Measured via `du -sm KeyStream.app` in release build (minimal ORT static build + `moonshine-voice`). |
| Idle / Active RAM | **≤ 35 MB** idle (evicted) · **≤ 350 MB** active | Measured via `footprint` on M1/M3; ≤ +5 MB drift across **200 consecutive sessions**. |
| Warm TTFT / Release latency | **≤ 200 ms** warm TTFT · **≤ 250 ms** release-to-clipboard (built-in/wired mic) | Cold-wake first token target **≤ 700 ms**. Bluetooth HFP input switches (200–600 ms) are avoided by default and excluded if user overrides mic preference. |

---

## 4. Technical Architecture and Contracts

### 4.1 Local Streaming ASR Choice (`Moonshine v2 Small`)
- **Engine:** `moonshine-ai/moonshine` (**Moonshine v2 Small**, 123M parameters, **MIT license** for code and English streaming weights, ~120 MB quantized `.ort` archive).
- **Why Moonshine v2 Small over alternatives for v1:**
  - True causal sliding-window streaming (80 ms chunks, built-in punctuation and capitalization) without Whisper's 30-second re-decoding jitter or Sherpa-ONNX's separate punctuation model.
  - Works across **macOS 14, 15, and 26** (unlike Apple `SpeechAnalyzer`, which requires macOS 26+).
  - Significantly smaller disk and RAM footprint than FluidAudio Parakeet (~650 MB CoreML / ~1 GB active) or Kyutai/Voxtral (1.5–6 GB).
  - Upstream reference figures (`arXiv:2602.12241`, Feb 2026: 7.84% Open ASR average WER, ~148 ms Apple Silicon TTFT) are treated as preliminary planning estimates until verified on M1/M3 hardware in Spike 1.
- **Long-Hold Segmentation (up to 600 s):** `MoonshineEngine` consumes `moonshine-voice` incremental line callbacks (`lineStarted`, `lineTextChanged`, `lineCompleted`). Completed lines append to `confirmedSegments: [String]`; the open line streams as `volatileText`. On finalization, all segments join with single spaces, keeping latency and memory bounded across a 10-minute unbroken hold.
- **Text Normalization Contract:** On finalization, join confirmed segments and final flushed text with single ASCII spaces, replace internal newlines/tabs/runs of whitespace with a single ASCII space (`0x20`), trim leading/trailing whitespace, and preserve model punctuation and capitalization verbatim. If the normalized string is empty, emit empty result (`EmptyToast`).
- **Model Hosting & Integrity:** Pinned `.ort` model archives are hosted on KeyStream's GitHub Releases (reproducible mirror of upstream MIT weights). `ModelManifest.swift` embeds the exact URL, byte length, and SHA-256 digest; `ModelManager` downloads to a temporary staging file, verifies SHA-256, and atomically moves into `~/Library/Application Support/KeyStream/Models/`. Unverified files are deleted immediately.

### 4.2 Native macOS Components (Swift 6 + AppKit + SwiftUI HUD)
1. **`AppDelegate` (`LSUIElement = true`):** Owns `NSStatusItem`, onboarding sheet, `NSWorkspace` sleep/wake observers, `DispatchSource.makeMemoryPressureSource`, and a 5 s idle `IsSecureEventInputEnabled()` monitor.
2. **`HotkeyMonitor` (`CGEventTap`):**
   - Creates a **listen-only** session tap (`options: .listenOnly`) with `eventsOfInterest` covering `.flagsChanged`, `.keyDown`, `.leftMouseDown`, `.rightMouseDown`, and `.otherMouseDown` (explicitly excluding `.scrollWheel`).
   - Handles unmaskable `.tapDisabledByTimeout` and `.tapDisabledByUserInput` events inside the callback by calling `CGEvent.tapEnable(tap: tap, enable: true)` immediately and logging a counter.
   - Identifies physical **Right Control** via **both** `keyCode == 62` (`kVK_RightControl`, `0x3E`) **and** `NX_DEVICERCTLKEYMASK` (`0x00002000`) in `event.flags.rawValue` (distinct from Left Control `0x3B` / `0x00000001`), alongside Right Option (`0x3D` / `0x00000040`), Right Command (`0x36` / `0x00000010`), and Fn/Globe (`0x3F` / `.maskSecondaryFn`).
   - Preserves strict FIFO event ordering by calling `continuation.yield(event)` into a bounded `AsyncStream<InputEvent>` (never spawning unordered `Task`s per event).
3. **`DictationCoordinator` (Swift `actor`):** Consumes `AsyncStream<InputEvent>` serially; owns state transitions, monotonic `sessionID: UInt64`, timers, audio draining, and clipboard dispatch.
4. **`AudioCaptureService` (`AVAudioEngine` + `LockedPCMRingBuffer`):**
   - Keeps a **prepared, stopped** `AVAudioEngine` graph (`engine.prepare()`, `isRunning == false`) so idle mic usage is zero while starting capture at `shortcutGuardMs` stays fast.
   - Inspects CoreAudio default output transport (`kAudioDevicePropertyTransportType`) before preparing; when Bluetooth A2DP output is active and default preference is enabled, pins the built-in mic UID via `auAudioUnit.setDeviceID(...)` without modifying macOS system preferences.
   - Writes 16 kHz mono Float32 PCM frames into an unmanaged ring buffer (`UnsafeMutableBufferPointer<Float>`, 30 s capacity, synchronized via `OSAllocatedUnfairLock`) and wipes it via C11 `memset_s` only on terminal session cleanup (`Finalizing` exit, `Cancelled`, or `ErrorToast`).
5. **`StreamingASREngine` Protocol:**
   ```swift
   public struct PartialTranscript: Sendable, Equatable {
       public let sessionID: UInt64
       public let confirmedText: String
       public let volatileText: String
   }

   public protocol StreamingASREngine: Actor {
       var isLoaded: Bool { get }
       func warmUp() async throws
       func beginSession(id: UInt64, ringBuffer: LockedPCMRingBuffer) async throws -> AsyncStream<PartialTranscript>
       func notifyAudioAvailable(sessionID: UInt64) async
       func finishSession(id: UInt64) async throws -> String
       func cancelSession(id: UInt64) async
       func unload() async
   }
   ```
   `MoonshineEngine` reads contiguous `UnsafeBufferPointer<Float>` slices directly from `LockedPCMRingBuffer` into the `moonshine-voice` C API without copying PCM into Swift `[Float]` arrays.
6. **`CaptionPanelController` (`NSPanel` + SwiftUI `NSHostingView`):**
   - Non-activating floating panel: `styleMask = [.borderless, .nonactivatingPanel]`, `isFloatingPanel = true`, `becomesKeyOnlyIfNeeded = true`, `hidesOnDeactivate = false`, `level = .statusBar`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]`, `ignoresMouseEvents = true`. Shown strictly via `orderFrontRegardless()`.
7. **`ClipboardService` (`NSPasteboard.general`):**
   - Writes using `pasteboard.prepareForNewContents(with: .currentHostOnly)` + `pasteboard.setString(text, forType: .string)`. Adds `org.nspasteboard.ConcealedType` if enabled by the user.

### 4.3 Authoritative State Transition Table

Any `(State, Event)` pair not listed below is an explicit no-op.

| Current State | Event | Guard / Condition | Next State | Guaranteed Action |
| :--- | :--- | :--- | :--- | :--- |
| `Idle` | `pttDown` | Sole PTT modifier pressed; Input Monitoring active; Mic denied | `Armed` (→ `PermissionToast` at `shortcutGuardMs`) | Start `shortcutGuardMs` timer (so fast shortcuts stay silent); if still held at expiry, show `PermissionToast` (`2.5 s` → `Idle`); mic closed; clipboard untouched. |
| `Idle` | `pttDown` | Sole PTT modifier pressed; Mic & Input Monitoring granted; model installed | `Armed` | Increment `sessionID`; start `shortcutGuardMs` timer & `250 ms` key-up watchdog; mic remains stopped; model does not load yet. |
| `Idle` | `pttDown` | Model not downloaded | `Armed` (→ `PermissionToast` at `shortcutGuardMs`) | Show `Download speech model in Menu Bar`; mic closed; clipboard untouched. |
| `Idle` / Toast | `pttUp` | Release after `safetyCapSec` auto-finalize or cancel | Unchanged | Ignore; require a fresh `pttDown` to arm. |
| `Armed` | `pttUp` / `watchdogKeyUp` / `otherKeyDown` / `otherModifierDown` / `mouseDown` / `willSleep` | Any abort before `shortcutGuardMs` | `Idle` | Cancel timers; zero mic opened, zero model loaded, zero HUD shown, clipboard untouched. (On `willSleep`, mark audio graph dirty.) |
| `Armed` | `guardElapsed` | PTT still held; Mic granted | `Recording` | Begin `engine.warmUp()` if unloaded; start prepared `AVAudioEngine` (or show `Waking audio…` if mid-wake settle); show HUD; start `safetyCapSec` timer & `lateShortcutMs` window. |
| `Recording` | `otherKeyDown` / `otherModifierDown` / `mouseDown` | Elapsed ≤ `lateShortcutMs` **and** zero text emitted | `Cancelled` (→ `Idle`) | Stop mic ≤ 50 ms; `engine.cancelSession`; `memset_s` PCM ring buffer; hide HUD (no toast); clipboard untouched. |
| `Recording` | `otherKeyDown` / `mouseDown` | Elapsed > `lateShortcutMs` **or** text emitted (non-Escape) | `Recording` | Ignore stray input so active dictation is not lost. |
| `Recording` | `escDown` | Escape pressed | `Cancelled` (→ `Idle`) | Stop mic ≤ 50 ms; `engine.cancelSession`; `memset_s` PCM ring buffer; hide HUD (< 100 ms); clipboard untouched. (`Esc` also reaches active app.) |
| `Recording` | `willSleep` | System sleeping | `Cancelled` (→ `Idle`) | Stop mic ≤ 50 ms; cancel engine; `memset_s` PCM buffer; discard audio graph; hide HUD; clipboard untouched. |
| `Recording` | `engineError` / `audioZeroSignal` / `audioDeviceDisconnected` | Runtime audio or ASR failure | `ErrorToast` (`2.5 s` → `Idle`) | Stop mic ≤ 50 ms; cancel engine; `memset_s` PCM buffer; reset failing subsystem (switching to fallback mic if unplugged); show explicit error pill; clipboard untouched. |
| `Recording` | `pttUp` / `watchdogKeyUp` / `safetyCapElapsed` | Release, recovered key-up, or 10-min cap | `Finalizing` | Stop mic ≤ 50 ms; stop watchdog & safety timer; **retain PCM ring buffer until drain finishes**; call `engine.finishSession` with `flushDeadlineMs`. |
| `Finalizing` | `pttDown` | Key pressed before flush completes | `Finalizing` | Ignore until finalization completes (subsequent press during toast arms immediately). |
| `Finalizing` | `willSleep` | System sleeping mid-flush | `Cancelled` (→ `Idle`) | Cancel engine; `memset_s` PCM buffer; discard audio graph; hide HUD; clipboard untouched. |
| `Finalizing` | `finalTextReady` | Normalized text non-empty | `CopiedToast` (`1.8 s` → `Idle`) | Write local clipboard; append to RAM history; `memset_s` PCM buffer; show `Copied (N words) · ⌘V`. |
| `Finalizing` | `finalTextReady` | Normalized text empty | `EmptyToast` (`1.2 s` → `Idle`) | `memset_s` PCM buffer; show `No speech detected`; clipboard untouched. |
| `Finalizing` | `flushDeadlineElapsed` | Engine exceeded `flushDeadlineMs` | `CopiedToast` (if salvageable text non-empty) else `ErrorToast` | Log `flush_timeout`; if salvageable text exists, normalize, write clipboard, and show `Copied (N words, partial) · ⌘V`; if none exists, show `Transcription timed out` (never `No speech detected`); `memset_s` PCM buffer; reset engine asynchronously. |
| `Finalizing` | `engineError` | Flush failed with no salvageable text | `ErrorToast` (`2.5 s` → `Idle`) | `memset_s` PCM buffer; reset engine; show error pill; clipboard untouched. |
| Any Toast | `pttDown` | Sole PTT modifier pressed | `Armed` | Dismiss toast; increment `sessionID` (invalidating old toast timer); enter `Armed`. |

### 4.4 Non-Negotiable Invariants
1. **Stale-Session Isolation:** Every audio notification, `PartialTranscript`, `finishSession` result, and timer carries `sessionID`; mismatches with `activeSessionID` are discarded.
2. **Zero-Side-Effect Guard:** Neither `AVAudioEngine.start()` nor `engine.warmUp()` runs in `Idle` or `Armed`.
3. **Strict Clipboard Boundary:** `NSPasteboard.general` is modified *only* by `Finalizing → CopiedToast` (non-empty text) or an explicit user click on a Menu Bar session-history item.
4. **Focus Invariance:** No state transition modifies `NSWorkspace.shared.frontmostApplication` or steals key-window focus.
5. **Deterministic Mic Closure & Buffer Wipe:** Exiting `Recording` stops `AVAudioEngine` within 50 ms; exiting `Finalizing`, `Cancelled`, or `ErrorToast` unconditionally runs `memset_s` on `LockedPCMRingBuffer` after draining or cancellation completes.

---

## 5. Risks, Platform Constraints, and Week-1 Spikes

### 5.1 Risk Register

| ID | Severity | Risk / macOS Platform Constraint | Mitigation |
| :--- | :--- | :--- | :--- |
| **R1** | **High** | **Terminal / iTerm2 Secure Keyboard Entry:** macOS blocks all `CGEventTap` events globally while Secure Keyboard Entry or a password field is active, making the PTT key appear dead in terminals—a headline use case. | Poll `IsSecureEventInputEnabled()` every 5 s while idle; flip menu bar icon to a clear paused badge with one-line explanation (*"Secure Input active — disable Secure Keyboard Entry in Terminal/iTerm2 to dictate there"*). |
| **R2** | **High** | **Opening-word clipping vs. slow shortcuts:** An 80 ms guard plus ~35 ms mic start (~115 ms total) avoids most first-syllable clipping, but slower shortcuts (> 80 ms before second key) briefly flash the orange mic dot before auto-cancelling. | Calibrate `shortcutGuardMs` empirically in Spike 2 across real terminal/browser shortcuts and rapid speech onsets; allow user tuning (`60–200 ms`) and recommend a dedicated key (`Right Control`) over overloaded `Right Command`. |
| **R3** | **High** | **Lost key-up events & `CGEventTap` timeout:** macOS disables slow taps and can drop key-up if Secure Input engages mid-hold. | `< 0.5 ms` callback + serial `AsyncStream` + unconditional tap re-enable + 250 ms `CGEventSource.keyState` watchdog in `Armed`/`Recording`. |
| **R4** | **High** | **Model supply-chain integrity:** Remote `.ort` weights could be corrupted or tampered with in transit. | Pin release URL + hardcoded SHA-256 checksum inside signed app bundle; reject and delete unverified downloads. |
| **R5** | **Medium** | **Listen-only `Esc` pass-through & `Fn/Globe` conflicts:** Listen-only taps cannot swallow `Esc` or macOS Globe actions. | Disclose `Esc` pass-through in UI (`Esc cancels (passes through)`); require disabling macOS Globe action before binding `Fn/Globe`. |
| **R6** | **Medium** | **Minimal ORT bundle size & M1 cold-wake timing:** Unstripped ONNX Runtime may exceed 25 MB, or cold load on base M1 may exceed 700 ms. | Validate stripped ORT operator build and M1 cold-load timing in Spike 1 before locking v1.0 release gates. |
| **R7** | **Medium** | **Sleep/wake audio stalls & unplugged mics:** `AVAudioEngine` graphs can stall or emit zeros after sleep/wake. | Proactive 1.5 s post-wake rebuild + `prepare()`, 2.0 s zero-signal detector, and idle fallback switching. |

### 5.2 Time-Boxed Pre-Implementation Spikes (2 Days Total)
1. **Spike 1 (Day 1) — `moonshine-voice` Minimal Static Build & M1/M3 Benchmark:** Build an `arm64` CLI linking `moonshine-voice` + minimal ORT; measure actual signed `.app` bundle size, warm TTFT, cold-load latency, 600 s continuous-hold stability, post-`unload()` RSS, and accuracy on LibriSpeech + 50 spoken technical prompts. Lock final numeric CI thresholds from measured baselines.
2. **Spike 2 (Day 2) — Prepared `AVAudioEngine` Start, Shortcut Timing & Bluetooth A2DP Check:** Measure `engine.start()` latency from a prepared stopped graph on macOS 14/15, verify zero first-word clipping and shortcut false-trigger rates at `80 ms` vs. `120 ms`, and confirm AirPods stay in A2DP under default built-in mic pinning.

---

## 6. Build, Packaging, and Verification Plan

### 6.1 Repository & Build Layout (`MIT` License)
Because SwiftPM alone cannot emit a signed `LSUIElement` macOS `.app` bundle with `Info.plist` and Hardened Runtime entitlements, core logic lives in SwiftPM library targets imported by a thin Xcode app wrapper built via `xcodebuild`:

```text
keystream/
├── Package.swift                       # Swift 6 library targets (macOS 14.0+, arm64)
├── App/KeyStream.xcodeproj             # Thin LSUIElement app target (Info.plist + entitlements)
├── Sources/
│   ├── KeyStreamApp/                   # @main AppDelegate, MenuBarView, OnboardingView
│   ├── KeyStreamCore/                  # DictationCoordinator, HotkeyMonitor, AudioCaptureService,
│   │                                   # LockedPCMRingBuffer, ClipboardService, ModelManager, SessionHistory
│   ├── KeyStreamHUD/                   # CaptionPanelController (NSPanel), CaptionBarView
│   └── KeyStreamASR/                   # StreamingASREngine protocol, MoonshineEngine
├── Tests/
│   ├── KeyStreamCoreTests/             # Exhaustive state table, FIFO ordering, watchdog, clipboard tests
│   ├── KeyStreamASRTests/              # Normalization, 600 s segmentation, 200-session leak test
│   └── KeyStreamHUDTests/              # Focus invariance & multi-monitor placement tests
└── scripts/
    ├── build-release.sh                # xcodebuild archive, inside-out Developer ID sign, notarytool, staple DMG
    └── bench-streaming.sh              # Reproducible latency, accuracy, and RSS runner
```

- **Distribution (v1):** Signed, notarized, stapled `arm64` `.dmg` on GitHub Releases (Hardened Runtime with `com.apple.security.device.audio-input`, no App Sandbox) + optional Homebrew Cask formula. Manual update checks in v1 (no background auto-updater framework).

### 6.2 Release Acceptance Gate (Required Before v1.0)
1. **Deterministic Unit Tests (`swift test`):** Every row of the Section 4.3 State Transition Table, FIFO event ordering from mock tap callbacks, stale `sessionID` rejection, `memset_s` wipe timing (never before `Finalizing` completes), whitespace normalization, clipboard invariance (allowing only `CopiedToast` and history clicks), and Right Control (`0x3E`/`0x2000`) vs. Left Control (`0x3B`/`0x0001`) discrimination.
2. **Hardware Benchmark & Leak Gate (`scripts/bench-streaming.sh` on M1 & M3):**
   - Accuracy sanity check on 200 LibriSpeech `test-clean`/`test-other` read clips (confirming parity within +1.5 percentage points of Spike 1 baseline) + 50 author-recorded spoken developer prompts (including 2–4 s pauses and 60–120 s continuous holds, zero mid-pause truncation) + 20 silence/ambient-noise clips (≥ 95% empty-output rate).
   - Hard gates: signed `.app` ≤ 25 MB, idle RSS ≤ 35 MB, active RSS ≤ 350 MB, ≤ +5 MB RSS drift over 200 consecutive sessions, and Spike 1-locked warm TTFT / release-latency ceilings.
3. **Manual macOS QA Checklist:** Verify non-activating HUD placement over primary, external, and full-screen Spaces; verify `Right Control + C` and `Right Command + Click` cancel cleanly; verify Bluetooth A2DP preservation; verify sleep/wake recovery, USB mic hot-unplug, Secure Input pause badge (Terminal Secure Keyboard Entry), and clean-account install requiring strictly Microphone + Input Monitoring (`spctl --assess --type execute` passes).
