# Native Menu Bar, Context Menu, Single Instance & Login Item (`v0.5.0`)

This document describes the v0.5.0 status-bar menu, unified right-click context menu model, single-instance lock, reopen/window-close policy, and `SMAppService.mainApp` login-item controller.

## Components & Files

| File | Responsibility |
| --- | --- |
| `stage-app/Sources/OrcaPetStageCore/InteractionCore.swift` | Preserves all legacy drag/click/cooldown/phrase/passthrough/geometry/menu helpers; adds pure-Core `UnifiedMenuModel`, `MenuBuildOptions`, `MenuSkinChoice`, `UnifiedMenuEntry`, `StatusItemSummary`, `StatusMenuIconRenderer`, `SingleInstanceLock`, `AppReopenSignal`, `AppLifecycleCoordinator`, and `LoginControllerCore` |
| `stage-app/Sources/OrcaPetStage/StatusMenu.swift` | Main-thread AppKit adapter (`StatusItemPresenting`, `SystemStatusItemHost`, `StatusMenuController`) holding `NSStatusItem` and root `NSMenu` strongly, rendering the pixel avatar (`asking` amber + `!` + accessibility), and materializing both status-bar and pet right-click menus from `UnifiedMenuModel` |
| `stage-app/Sources/OrcaPetStage/LoginController.swift` | Main-thread `SMAppService.mainApp` wrapper (`SystemLoginItemService`, `LoginController`) reflecting real OS status and approval state, refreshing on `didBecomeActiveNotification`, never registering/unregistering on launch or quit |
| `stage-app/Sources/OrcaPetStage/main.swift` | Acquires `SingleInstanceLock` before starting AppKit/HTTP, forwards only interactive or explicit-intent second-instance launches via UID-scoped `AppReopenSignal`, keeps `.accessory` policy, handles `applicationShouldHandleReopen` (with 5-second startup grace period) and `orcapet://settings`, keeps Settings alive on close, stops cleanly on `⌘Q` / `SIGTERM` / `SIGINT` without respawning |
| `stage-app/Tests/OrcaPetStageCoreTests/MenuTests.swift` | Offline Swift Testing suite covering menu ordering, session caps, overflow to Settings, sanitization, reversible hide/show/pin, Orca split/merge, icon pixel checks, lock security, reopen/lifecycle coordinator, and fake login-item state machine |

## Core Guarantees & Safety Rules

1. **Strong `NSStatusItem` retention**: `StatusMenuController` strongly retains `StatusItemPresenting` (`SystemStatusItemHost`, which retains `NSStatusItem`) and `rootMenu: NSMenu` until `uninstall()` / `deinit`.
2. **Persistent pixel avatar & `asking` alert**:
   - `StatusMenuIconRenderer` generates a 16×16 (`32×32` px at 2×) geometric status bar icon displayed at `18×18` pt with zero external artwork files.
   - `.normal` and `.paused` use `NSImage.isTemplate = true` (monochrome, adapting to macOS light/dark menu bars; `.paused` adds bottom-right pause bars at reduced button alpha).
   - `.asking` disables template tinting (`isTemplate = false`), renders an amber pixel icon with a high-contrast `!` exclamation badge, and populates localized `accessibilityLabel`, `accessibilityValue`, `toolTip`, and `image.accessibilityDescription` using the unified `AI Pet Stage` brand name (`AI Pet Stage 桌宠` in Chinese), asking session count, and sanitized harness names.
3. **One shared menu model (status bar + pet right-click)**:
   - Both `.statusBar` and `.contextMenu(target:)` route through `UnifiedMenuModel.buildMenu(snapshot:presentation:options:)`.
   - Top-level harnesses (and split Orca named bots) sort strictly by `UrgencyLevel` (`asking > failed > working > done > idle`), newest session timestamp, active session count, display name, and canonical ID.
   - Each target submenu displays at most **5** sessions (`SessionAggregationPolicy.menuBarMaxVisibleSessions`), ordered by `SessionAggregationPolicy.isHigherPriority`; overflow adds `"还有 N 个会话 — 在设置中查看…"` / `"N more sessions — View in Settings…"` routing to `.openSettings(tab: .pets, focusHarness:)`.
   - Controls in each submenu: Skin switcher (`自动` showing actual `assignedPetName`, deduplicated caller-supplied packs, `内置像素` `__procedural__`), conditional `取消贴边` / `自由走动`, `固定在桌面` / `取消固定`, reversible `隐藏这只` / `显示这只` (hidden harnesses remain visible in the global menu), `跳到应用` (enabled only when the winning session has a focusable binding, never guessing Orca), Orca-only split/merge toggle inside Orca's submenu, and `断开接入…` / `接入…` for the seven hook-managed tools (`integrationKey != nil`).
   - Detected unconnected tools appear in the global menu as `"＋ 接入 <Tool>…"` / `"+ Connect <Tool>…"` emitting `.connectHarness(harness:)`.
   - Shared footer (present in both menus, zero one-way doors): `暂停宠物 1 小时` / `恢复宠物` (with remaining minutes when known), `叫回全部宠物` (including hidden count), `设置…` (`⌘,`, **always enabled even when paused or disabled**), and `退出` (`⌘Q`).
4. **No direct config writes, no host guessing, no model guessing**:
   - Menus emit typed `StageAction` values only. All config persistence, diff previews before hook install/disconnect, and live host focus verification belong to `StageController`.
   - Tool identity (`HarnessID.displayName`) stays strictly separated from skin names (`assignedPetName` / `MenuSkinChoice.title`); no LLM model name is ever inferred from a tool name.
   - Only `connection.isHandshakeVerified == true` displays as connected/idle; stale or pending handshakes display as `"等待首个事件"` / `"Awaiting event"`.
   - User-provided strings (`cwdBasename`, `displayName`, `assignedPetName`) are sanitized with `BubbleTextSanitizer` to strip control chars, bidi overrides, and absolute home paths.
5. **Single instance, close-hides-window, reopen & quit without respawn**:
   - `SingleInstanceLock` holds a non-blocking cooperative `flock(LOCK_EX | LOCK_NB)` fd at `~/.local/share/orca-pet-stage/instance.lock` (override: `ORCA_PET_STAGE_LOCK_PATH`), validates parent ownership/non-writable mode and file non-symlink/single-link/owner/0600 mode, and never unlinks on release.
   - A second instance checks `AppReopenSignal.resolveReopenIntent()`: it notifies the running process via UID-scoped `DistributedNotificationCenter` (`AppReopenSignal.notificationName`) only when launched interactively (`XPC_SERVICE_NAME` absent, empty, `"0"`, or prefixed `"application."`, and `ORCA_PET_STAGE_LAUNCH_AGENT != "1"`) or with an explicit `--open-settings` / strict `orcapet://settings` argument. Background/launchd secondary launches silently exit `0` without posting a reopen signal or popping open Settings.
   - `AppLifecycleCoordinator` returns `false` from `handleSettingsWindowShouldClose()` (hiding only) and `shouldTerminateAfterLastWindowClosed()`. Non-explicit reopens and second-instance notifications during the initial 5-second startup grace period are ignored to prevent login-race popups, while explicit `handleOpenSettings` / `handleOpenURL` (`orcapet://settings?tab=pets|behavior|advanced`) and post-grace user reopens focus Settings even while paused or disabled.
   - Quitting via `⌘Q`, `SIGTERM`, or `SIGINT` stops `StageController`, uninstalls the status item, releases `SingleInstanceLock`, and exits `0` without touching `SMAppService`.
6. **Login item (`SMAppService.mainApp`)**:
   - `LoginControllerCore` treats live `service.currentStatus` as the single source of truth (`requiresApproval` reports `isEnabled == false` and `needsUserApproval == true`; `notFound` disables toggling; non-`.app` runs return `.requiresAppBundle`).
   - Detects login-managed LaunchAgent execution while allowing one-shot `RunAtLoad=false` kickstarts: `ORCA_PET_STAGE_LAUNCH_AGENT=1` forces managed mode; otherwise `ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD=0` returns unmanaged (keeping `SMAppService.mainApp` toggleable) and `=1` returns managed; when unset, legacy `XPC_SERVICE_NAME` prefixed `com.local.orca-pet-stage` (ignoring Finder's `application.*` names) is treated as managed so duplicate auto-start registration is prevented while still allowing unregister cleanup if already `.enabled`.
   - Note: `launchd` `KeepAlive` plist behavior belongs to `scripts/install.sh`. When using `SMAppService.mainApp` in packaged `.app` builds, ensure any LaunchAgent does not use unconditional `KeepAlive: true`, otherwise exiting `0` would still be respawned by `launchd`.

## `StageController` Integration Guide

Wire these components on the main thread inside `StageController`:

```swift
// 1. Inside AppDelegate (main.swift) or StageController startup:
let statusMenu = StatusMenuController()
statusMenu.onAction = { [weak self] action in
    guard let self else { return }
    switch action {
    case .focusHost(let target, _):
        // Always re-verify live host identity; never trust cached bindings alone.
        _ = OrcaWindowTracker.focusTarget(target, in: self.currentSnapshot, customHostApps: self.config.customHostApps)
    case .focusSession(let key):
        _ = OrcaWindowTracker.focusSession(key, in: self.currentSnapshot, customHostApps: self.config.customHostApps)
    case .openSettings(let tab, let focusHarness):
        self.lifecycle.handleOpenSettings(tab: tab, focusHarness: focusHarness)
    case .connectHarness(let harness):
        // Open Pets tab focused on harness to preview diff & confirm before writing hooks.
        self.lifecycle.handleOpenSettings(tab: .pets, focusHarness: harness)
    case .disconnectHarness(let harness):
        // Confirm disconnect, call HookInstaller.disconnect(harness:), then SessionStore.disconnect(...).
        self.requestDisconnect(harness: harness)
    case .selectSkin(let target, let packId):
        self.applySkin(target: target, packId: packId)
    case .setProxyBot(let harness, let botId):
        self.applyProxyBot(harness: harness, botId: botId)
    case .setPinnedAlwaysVisible(let target, let pinned):
        self.applyPinned(target: target, pinned: pinned)
    case .setHidden(let target, let hidden):
        self.applyHidden(target: target, hidden: hidden)
    case .unpeek(let target):
        self.applyUnpeek(target: target)
    case .freeRoam(let target):
        self.applyFreeRoam(target: target)
    case .recallAllPets:
        self.recallAllPets()
    case .pause(let durationSec):
        self.pauseStage(durationSec: durationSec)
    case .resume:
        self.resumeStage()
    case .setOrcaSplitNamedBots(let split):
        self.setOrcaSplitNamedBots(split)
    case .quit:
        delegate.requestQuit()
    }
}
statusMenu.install(initialSnapshot: currentSnapshot, options: menuOptions)

// 2. Push immutable Snapshot updates (on main queue):
let options = MenuBuildOptions(
    skinsByTarget: skinChoicesByTarget, // built from PetResolver.availableSkinOptions(for:)
    pinnedOrcaBots: pinnedOrcaBotIds,
    detectedUnconnectedHarnesses: unconnectedFromHookInstaller
)
statusMenu.update(snapshot: snapshot, options: options)

// 3. Reuse for pet right-click menu (replacing legacy PetContextMenuModel in PetPanel.swift):
let contextMenu = statusMenu.buildContextMenu(for: petTarget, snapshot: currentSnapshot, options: options)

// 4. Wire Settings window show/hide on AppDelegate:
delegate.settingsPresenter = { [weak self] tab, focusHarness in
    self?.showSettingsWindow(tab: tab, focusHarness: focusHarness)
}
delegate.settingsHider = { [weak self] in
    self?.settingsWindow?.orderOut(nil)
}
// In Settings NSWindowDelegate:
func windowShouldClose(_ sender: NSWindow) -> Bool {
    delegate.lifecycle.handleSettingsWindowShouldClose()
}

// 5. Login item binding in Settings -> Behavior tab (never call on launch/quit):
let snap = delegate.loginController.refresh()
let result = delegate.loginController.setEnabled(userRequestedEnabled)
if result.snapshot.needsUserApproval {
    // Show guidance button calling delegate.loginController.openSystemSettingsLoginItems()
}
```

## GitHub References & Reuse Decisions

Searched GitHub via `gh search` with generic terms only; zero external runtime dependencies were added:

- [`sindresorhus/LaunchAtLogin-Modern`](https://github.com/sindresorhus/LaunchAtLogin-Modern) (`MIT`) — Confirmed standard `SMAppService.mainApp` lifecycle pattern on macOS 13+. **Not added as a dependency** to keep this package dependency-free; implemented a thin `LoginControllerCore` + `SystemLoginItemService` wrapper with injectable test doubles instead. (Legacy archived repo [`sindresorhus/LaunchAtLogin-Legacy`](https://github.com/sindresorhus/LaunchAtLogin-Legacy) was not used.)
- [`dsmelov/simsim`](https://github.com/dsmelov/simsim), [`luosheng/OpenSim`](https://github.com/luosheng/OpenSim), [`dgurkaynak/Penc`](https://github.com/dgurkaynak/Penc), and [`alin23/Lunar`](https://github.com/alin23/Lunar) — Surveyed standard AppKit `NSStatusBar.system.statusItem` + strong retention + `NSMenuDelegate` + `isTemplate` patterns. Implemented directly in `StatusMenu.swift`.
- [`xjbeta/iina-plus`](https://github.com/xjbeta/iina-plus) and [`lihaoyun6/Topit`](https://github.com/lihaoyun6/Topit) — Surveyed standard `applicationShouldHandleReopen(_:hasVisibleWindows:)` handling for background/accessory macOS apps.
- [`avito-tech/Emcee`](https://github.com/avito-tech/Emcee) and [`intitni/CopilotForXcode`](https://github.com/intitni/CopilotForXcode) — Surveyed `flock(fd, LOCK_EX | LOCK_NB)` single-instance/file-lock idioms. Implemented `SingleInstanceLock` using Darwin `*at()` / `O_NOFOLLOW` primitives matching `ConfigStore.swift` and `HookInstaller.swift`.

Note: After the first batch of generic `gh search code` queries, GitHub returned a temporary code-search rate limit (HTTP 403) on one follow-up query; `gh repo view` / `gh api` metadata checks succeeded.

## Verification Scope vs. Unverified Items

- **Offline verified**:
  - `swift test` (default concurrency) covering `MenuTests` and existing `OrcaPetStageCoreTests` suites with isolated temporary `HOME`, scratch caches, and fake `LoginServiceProviding`.
  - Release build (`swift build -c release`) verifying `OrcaPetStageCore`, `OrcaPetStage`, and `StageHelper` compile cleanly under Swift tools 5.9 / macOS 13+.
  - Off-screen AppKit verification harness (temporary scratch binary outside repo) exercising `StatusMenuController` and `LoginController` with a fake `StatusItemPresenting` and fake `LoginServiceProviding` (verifying `isTemplate`, amber pixels, `NSMenu` structure, `⌘,` / `⌘Q`, `menuWillOpen`, right-click action dispatch, and clean `deinit` / zero leaks).
  - Leak check on the off-screen harness binary.
- **Not verified offline (requires real GUI / full app integration)**:
  - Live `NSStatusItem` rendering and VoiceOver readout in the macOS system menu bar across light/dark wallpapers and notch displays.
  - Real `SMAppService.mainApp` registration/approval/unregistration in a signed `.app` bundle and interaction with `launchd` `KeepAlive`.
  - Real two-process GUI launch handoff via `DistributedNotificationCenter` and `orcapet://settings` URL scheme activation.
  - Full `StageController` + Settings window + `SessionStore` + `PetResolver` + `HookInstaller` end-to-end wiring.
