# Native Settings Window, TTS Security & Alert Gate (v0.5.0)

This document specifies the native macOS Settings window, pure state reducer, TTS command/URL hardening, revision-bound trust confirmation, injectable alert sound gate, and integration API for `StageController` wiring.

## Scope & Files

| File | Responsibility |
| --- | --- |
| `stage-app/Sources/OrcaPetStageCore/SettingsReducer.swift` | Pure `SettingsViewState`, `SettingsReducer`, `SettingsStrings` (en/zh minimal copy), `SettingsDiffRedactor`, `SettingsDiagnosticsFormatter`, skin option builder, persistent error collector, and `PendingTTSConfirmation` |
| `stage-app/Sources/OrcaPetStageCore/TTSModels.swift` | Existing `TTSMatcher` / `TTSUtterance` contracts plus `VoiceMode`, `TTSCommandValidator`, `ValidatedTTSCommand`, `TTSResponseSafety`, `TTSSpeechInvocationSource`, `TTSCommandTrustRecord`, `LocalTTSCommandTrustStore`, `InMemoryTTSCommandTrustStore`, and `AlertSoundGate` |
| `stage-app/Sources/OrcaPetStage/SettingsModel.swift` | `@MainActor` `ObservableObject` bridge over `ConfigStore` (single writer), `HookInstaller`, `TTSCommandTrustStoring`, `PetResolver`, `BotRegistry`, injectable `LaunchAtLoginControlling` (`SMAppService.mainApp`), and nearest-neighbor thumbnail cache |
| `stage-app/Sources/OrcaPetStage/SettingsWindow.swift` | Single-window AppKit `NSWindowController` hosting SwiftUI (`NSHostingController`), light/dark semantic colors, keyboard shortcuts (`⌘1`/`⌘2`/`⌘3`, `⌘W`, `Esc`), VoiceOver accessibility, sheets, and `SettingsOffscreenRenderer` |
| `stage-app/Sources/OrcaPetStage/TTSClient.swift` | Hardened `TTSClient` (zero redirects, bounded 256 KiB response, final-URL check) and `TTSSpeaker` (off / lazy `AVSpeechSynthesizer` / loopback POST / locally confirmed direct-argv command; blocks untrusted events) |
| `stage-app/Sources/OrcaPetStage/AlertSoundPlayer.swift` | Existing in-memory PCM WAV synthesizer (MIT parameters adapted from `lokicorvus/crosspet`) delegated through `AlertSoundGate` and injectable `AlertSoundBackend` |
| `stage-app/Tests/OrcaPetStageCoreTests/SettingsTests.swift` | Offline Swift Testing suite covering all pure logic, security, trust binding, redaction, onboarding, and bilingual hygiene invariants |

## Information Architecture (3 Tabs)

1. **Pets (default)**
   - **Single first-screen decision**: Isolated onboarding banner when zero harnesses have verified handshakes (dismissing never mutates config or real bot lists).
   - **7 tool cards** (`Claude Code`, `Codex`, `DeepSeek Harness`, `Antigravity`, `Cursor`, `Gemini CLI`, `OpenCode`), ordered detected/verified-first in an equal-height 2-column `Grid`, pre-skinnable even when undetected. Installed macOS apps load their native icon at runtime via `NSWorkspace.shared.icon(forFile:)`; when no local `.app` is found, `Claude Code`, `Cursor`, `Gemini CLI`, and `OpenCode` render exact SwiftUI vector paths adapted from [`lobehub/lobe-icons`](https://github.com/lobehub/lobe-icons) (`MIT License`, Copyright (c) 2023 LobeHub, [LICENSE](https://github.com/lobehub/lobe-icons/blob/master/LICENSE); `claude-color.svg`, `cursor.svg`, `gemini-color.svg`, `opencode.svg`; third-party trademarks remain the property of their respective owners; Light/Dark contrast-adapted), while remaining tools fall back to distinct vector tiles (`HarnessFallbackIcon`; `/Applications/Gemini.app` is never attributed to `Gemini CLI`). Tool identity stays strictly separated from skin packs (never guesses an LLM model from a tool name).
   - **Restrained action emphasis**: At most one prominent accent button appears on screen (the onboarding action or the first detected unconnected card); overflow `Menu` hides duplicate chevron indicators via `.menuIndicator(.hidden)`.
   - **Orca card** appears only when Orca is detected (or has named bots / verified connection). Its bot list is independently collapsible with a stable count (including 0), retains the collapsed state across refreshes, and keeps the `Split named bots` switch outside the collapsible content so it is always reachable. Pending registration shows inline waiting text. When setup is needed, onboarding places the primary connect action first, with all `Skin` / `换装` actions kept secondary.
   - **Skin picker sheet**: Dynamically lists all packs returned by `PetResolver.availableSkinOptions(for:)` with zero hardcoded count. Tool cards keep the `Skin` / `换装` button as plain text (while pixel thumbnails live inside the skin picker sheet). `Auto` displays the actual resolved pet name (`Auto (<name>)` / `自动（<name>）`), and built-in fallback never exposes `__procedural__`. Clicking a candidate is a transient try-on; only Save writes config and Cancel restores.
   - **Overflow `…` menu**: `Always show` pin toggle, reversible `Stand-in` (`代演`) submenu (shown only when Orca named bots exist or a proxy is already set), `Jump to App` (when focusable), and `Uninstall Hook` (when installed/pending/error).
   - **Integration preview sheet & contextual hints**: Redacted `~/...` target paths and unified diffs, backup notice (`0600`), `Cancel` (`Esc`), `Re-check`, and `Backup & Apply`. Codex displays `/hooks` trust guidance only after hooks are written (`pendingHandshake`) or inside the install preview; matching Codex, DeepSeek Harness always notes `@deepseek-ai/dsh-hooks-codex` inside the install preview sheet, while the main card renders a single-line inline hint only when hooks are installed, waiting for handshake, or in error and no bridge plugin is detected (`bridgeDetected != true`). Cards stay `Waiting` (amber) until a real event verifies the handshake (`isHandshakeVerified == true`).
2. **Behavior (strictly 6 main controls)**
   - Left-aligned via a 2-column `Grid` so all six controls share a single leading edge in both Chinese and English without clipping.
   - **Appear**: `Follow AI apps` / `Always on desktop` (`DisplayMode`).
   - **Alerts**: `When waiting` + `When done`.
   - **Voice**: `Off` / `System` (`AVSpeechSynthesizer`) / `Custom…` (loopback HTTP URL or direct-argv command).
   - **Animation Activity** / **动画活跃度**: segmented picker with `Off (Static)` / 「关闭静止」, `Low` / 「低」, `Medium` / 「中」(default), and `High` / 「高」. Persisted as `animationActivity` (`off | low | medium | high`). Off freezes pets in place (no roaming, hopping, frame animation, or stage effects); Low/Medium/High scale stroll pauses (`1.85×` / `1.25×` / `0.85×`), micro-motion amplitude (`0.50` / `0.72` / `1.0`), and VFX cadence (`0.55` / `0.75` / `1.0`). A live caption under the picker explains the active tier.
   - **Stage Effects** / **舞台特效**: global toggle persisted as `pixelParticlesEnabled` (default `true`) for Stardew-style state emotes, work props, and collaboration bursts, automatically disabled under macOS Reduce Motion. When Animation Activity is Off (Static), the toggle renders off and disabled with the paused caption; selecting Low/Medium/High restores the previously saved toggle state.
   - **Launch at login**: macOS 13+ `SMAppService.mainApp` via injectable `LaunchAtLoginControlling`, surfacing `.requiresApproval`, `.notFound`, and `.managedByLaunchAgent` (toggle shown on and disabled with a concise managed notice) inline.
3. **Advanced (installed packs + 5 compact rows + built-in field docs)**
   - **Installed Pet Packs** is an independently collapsible list with a stable count (including 0) that survives refreshes. Rows use a stable identity (`origin + canonical directory` / managed `managed|canonicalPath` with separate device/inode and manifest digest checks), so same-name packs from different origins never collide. External, preinstalled, model, procedural, custom/stamps and import sources stay read-only with a short bilingual hint. Only direct child packs under `~/.config/orca-pet-stage/pets` owned by the current user are eligible for the single-selection `Move to Trash…` action.
   - **Move to Trash confirmation** lists the pack name, its exact directory name and every confirmed affected binding (tool and offline/online Bot entries from the full `botPets` map via real `PetResolver` resolution). Cancel has zero filesystem/config side effects. Ambiguous raw bindings reject the action until config is made explicit.
   - Open `config.json` (with inline `Field Docs` / `字段说明` button opening the built-in bilingual v2 field reference sheet, plus optional `onOpenConfigDocs` callback to open `docs/config.md`), Open pet assets folder, Copy safe diagnostics (redacted; zero tokens, URLs, commands, or home paths), Uninstall all hooks (confirmation sheet), Reset all state (confirmation sheet).

Hidden smart defaults (`Host Mode`, `Dock`, `Trigger`, `Keep All`, `Code Workspaces`, `Edge Peek`, `Option Passthrough`, `Hide in Fullscreen`, `Interaction Effects`, `Refresh`, `Demo`, sizing/timing knobs) are excluded from the UI and preserved in `config.json`.

Voice/TTS remains an optional extension: built-in `StageHelper say` / `stage_say` persona bubbles render with Voice set to `Off`, and enabling speech never stacks a duplicate subtitle or overrides a suspended persona bubble. See [`docs/stage-v1.1.md`](./stage-v1.1.md) for the full v1.1 persona, VFX, and settings contract.

Errors persist across tab switches and refreshes without auto-dismiss timers until resolved. Pausing/disabling displays a `Resume` banner and never disables controls.

## Security & Trust Model

- **Redaction**: `SettingsDiffRedactor` redacts `/Users/...`, `/home/...`, `C:\Users\...`, `Bearer` headers, common secret prefixes (`sk-`, `ghp_`, `gho_`, `github_pat_`, `xoxb-`, `xoxp-`, `AKIA`), and sensitive JSON values before displaying diffs or copying diagnostics (URLs are also redacted in diagnostics).
- **Custom TTS validation**: `TTSCommandValidator` blocks non-loopback URLs (default), embedded credentials, URL fragments, shell metacharacters (`|`, `&`, `;`, `<`, `>`, `` ` ``, `$`, `(`, `)`), control characters, unterminated quotes, relative executable paths, placeholders in executables, and shell/interpreter/wrapper executables (`sh`, `bash`, `zsh`, `env`, `osascript`, `python3`, `node`, etc.). Execution uses direct `executableURL` + `arguments` without `/usr/bin/env` or any shell.
- **No redirects & bounded polling**: `TTSClient` and `TTSSpeaker` reject all HTTP redirects (`NoRedirectSessionDelegate`), validate final response URLs via `TTSResponseSafety.isAllowedFinalURL`, and cap `/status` payloads at `256 KiB`.
- **Revision-bound local trust (no self-reported hash trust)**: `LocalTTSCommandTrustStore` stores a private `0600` receipt at `~/.local/share/orca-pet-stage/state/tts-command-trust.json` (`O_NOFOLLOW`, rejecting symlinks/hardlinks/writable perms) binding `(commandSHA256, configFileSHA256, inode, device, size)`. Self-reported `ttsCommandConfirmedHash` values inside `config.json` alone never grant trust. Confirming a command verifies `RevisionExpectation.matches(displayedRevision)` inside `ConfigStore.update`; external edits invalidate trust immediately.
- **No untrusted event command execution**: `TTSSpeaker.speak(..., invocationSource:)` refuses to run custom commands when `invocationSource == .untrustedEvent`.
- **Dynamic trust always wins (fail-closed)**: `TTSCommandAuthorization.canExecute(...)` ignores any legacy static `commandConfirmedByUser: true` flag and fails closed when `trustValidator` is `nil` or returns `false`. `TTSSpeaker` checks authorization in `isConfigured`, before enqueueing in `speak(...)`, and again immediately before invoking `commandExecutor` on its background queue (verifying active mode, command identity, and live disk revision + local receipt).
- **Managed pack deletion is a reversible Trash transaction**: The confirmed row locks the actual pack directory (`flock` + in-process canonical-path serialization), revalidates root/direct-child containment, current-UID ownership, non-symlink + non-hardlinked independent file tree, device/inode, manifest digest/id, and directory entry identity before calling an injectable `trashItem`. It never calls `removeItem`. The entire pack folder (including original files) moves as one unit and the returned Trash location is retained. Config is updated with a snapshot-revision CAS (`RevisionExpectation.matches`) clearing only the exact confirmed `botPets` raw keys/values — never fuzzy names or aliases. If the config write fails, the pack is moved back from Trash and verified; if that compensating restore cannot complete, the UI keeps the Trash path, original path and recovery instructions visible. If the config snapshot changed before confirmation, deletion is rejected before touching disk. `PetResolver` discovery publication uses monotonic scan generations so a slower older scan can never overwrite a newer result; `StageController` refreshes resolver, thumbnails, selection/residents and visible stage windows after publication.

## Wiring Guide for `StageController`

```swift
// 1. Construct shared stores (single writer)
let trustStore = LocalTTSCommandTrustStore()
let liveTrustValidator = TTSCommandAuthorization.makeLiveTrustValidator(
    configStore: configStore,
    trustStore: trustStore
)
let deps = SettingsDependencies(
    configStore: configStore,
    hookInstaller: hookInstaller,
    trustStore: trustStore,
    petResolver: petResolver,
    botRegistry: botRegistry,
    launchAtLogin: SMAppServiceLaunchAtLoginController(),
    snapshotProvider: { [weak self] in self?.currentSnapshot() },
    onConfigDidChange: { [weak self] cfg, _ in self?.applyUpdatedConfigFromSettings(cfg) },
    onIntegrationDidChange: { [weak self] result in self?.syncIntegrationChange(result) },
    onResumeStage: { [weak self] in self?.handleAction(.resume) },
    onSetOrcaSplitNamedBots: { [weak self] split in self?.handleAction(.setOrcaSplitNamedBots(split: split)) },
    onFocusHost: { [weak self] target, binding in self?.handleAction(.focusHost(target: target, binding: binding)) },
    onResetAllState: { [weak self] in self?.resetAllStageState() }
)
let settingsModel = SettingsModel(dependencies: deps)
let settingsWindow = SettingsWindowController(model: settingsModel)

// 2. Open / focus single window from menu bar or Orca card
settingsWindow.show(tab: .pets, focusHarness: nil)

// 3. Push live snapshot updates
settingsModel.updateSnapshot(snapshot)

// 4. Sync TTSSpeaker with a live thread-safe validator (never rely on static true or file self-reported hashes)
let ttsCfg = settingsModel.effectiveTTSConfiguration()
ttsSpeaker.update(
    speakURLString: ttsCfg.speakURL,
    speakCommand: ttsCfg.trustedCommand,
    allowNonLoopback: config.allowNonLoopbackTts,
    voiceMode: ttsCfg.voiceMode,
    commandConfirmedByUser: false,
    trustValidator: liveTrustValidator
)

// 5. Explicit invocation sources:
//    - Direct user click on a pet: invocationSource: .userClick
//    - Incoming hook / HTTP / external events: ALWAYS pass invocationSource: .untrustedEvent
ttsSpeaker.speak(
    botId: botId,
    text: text,
    language: config.language,
    emotion: emotion,
    invocationSource: .untrustedEvent
)
```

### Offscreen Preview Rendering (for Acceptance Scripts)

```swift
let pngData = SettingsOffscreenRenderer.renderPNG(
    model: settingsModel,
    tab: .pets,            // .pets | .behavior | .advanced
    appearance: .darkAqua, // .aqua | .darkAqua
    size: SettingsWindowController.defaultWindowSize // 760×590
)
```

Use `NoOpLaunchAtLoginController`, `InMemoryTTSCommandTrustStore`, and a silent `AlertSoundBackend` / `SystemSpeechSpeaking` double during automated previews or tests.

## Offline Verification vs. Unverified Scope

- **Verified offline**: `SettingsTests` (`swift test`), Debug & Release builds (`swift build`, `swift build -c release`), and `leaks` check where available (or documented if restricted).
- **Not yet verified (requires `StageController` wiring & live acceptance pass)**: `StageController` end-to-end wiring, live window presentation and VoiceOver traversal, actual `SMAppService.mainApp` registration from a signed `.app` bundle, real `AVSpeechSynthesizer` / `NSSound` audio output, and offscreen PNG screenshots with final artwork packs.

## GitHub References & Reuse Decisions

Queried public GitHub results using generic keywords (`gh search` hit a temporary API rate limit on code search, so public web search on `github.com` was used). Zero third-party dependencies were added to preserve Swift 5.9 / macOS 13+ zero-dependency posture:

- [`sindresorhus/Settings`](https://github.com/sindresorhus/Settings) — Reference for native macOS preferences window layout; **not adopted** (zero-dependency requirement; `NSWindowController` + `NSHostingController` suffices directly).
- [`sindresorhus/LaunchAtLogin-Modern`](https://github.com/sindresorhus/LaunchAtLogin-Modern) — Reference for macOS 13+ `SMAppService.mainApp` integration; **not adopted** (wrapped `ServiceManagement.SMAppService` directly behind `LaunchAtLoginControlling`).
- [`orchetect/SettingsAccess`](https://github.com/orchetect/SettingsAccess) and [`Wouter01/SwiftUI-WindowManagement`](https://github.com/Wouter01/SwiftUI-WindowManagement) — Reviewed programmatic macOS settings window presentation patterns; **not adopted** because AppKit owns the `NSWindow` lifecycle directly.
