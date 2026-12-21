# Host Tracking, Binding Verification & Focus Activation (v0.5.0)

> Status: **Batch 2 complete (offline verified)**. Pure host evaluation, strict identity verification, and injectable AppKit adapters live in `WindowTrackerCore.swift` and `OrcaWindowTracker.swift`. Cross-track runtime wiring (`StageController`, menu bar, settings window, aggregator) is owned by Tracks 09, 10, and 13 and was **not** modified in this slice.

## Scope & Files

| File | Responsibility |
| --- | --- |
| `stage-app/Sources/OrcaPetStageCore/WindowTrackerCore.swift` | Zero-AppKit host presets, Track 06-aligned allowlist, strict reverse-DNS validator, executable bundle path guard, `HostProcessCandidate`, `HostVerificationFailure`, `HostActivationOutcome`, injectable protocols (`HostProcessInspecting`, `HostAppActivating`), `focusHost` / `focusTarget` / `focusSession`, `winningSession`, `isNestedUnderOrca`, `evaluateDisplay(snapshot:context:)`, and backwards-compatible `evaluate` / `evaluateHost` / `matchHostApp` |
| `stage-app/Sources/OrcaPetStage/OrcaWindowTracker.swift` | `LiveHostProcessInspector` (`NSWorkspace` + `libproc` `PROC_PIDTBSDINFO` / `proc_pidpath` + `O_NOFOLLOW` `Info.plist` cross-check), `LiveHostAppActivator` (never launches apps), `isScreenLocked()`, `updateSnapshot(...)`, `evaluateDisplay(snapshot:...)`, static `focusHost`/`focusTarget`/`focusSession`, and hardened backwards-compatible `activateHostApp(...)` |
| `stage-app/Tests/OrcaPetStageCoreTests/HostTests.swift` | Offline Swift Testing suite covering presets, slugs, PID reuse/exit/partial pairing, forged `Info.plist`, wrong user, Electron helpers, multiple candidates, double-click winning session, menu specific session, cross-terminal global arbitration, SSH/tmux unbound temporary visibility, fullscreen/lock suppression, nested Orca suppression, interaction grace, occlusion, and `Event` v2 round-trip |
| `docs/hosts.md` | This document |

---

## Read-Only Alignment with Track 06 (`719fc78`)

Read-only comparison against `docs/adapters.md` and `HookAdapter.swift` at commit `719fc78`:

| Contract Aspect | Track 06 Emitter (`HookAdapter.swift`) | Track 04 Receiver (`WindowTrackerCore` / `OrcaWindowTracker`) |
| --- | --- | --- |
| `host_bundle` | Reverse-DNS macOS bundle ID only; `validateBundleIdentifier` requires `>= 2` dot-separated `[A-Za-z0-9_-]+` segments and rejects harness slugs, paths, spaces, and control chars | Identical `validateReverseDNSBundleId(_:)` rule; additionally checks trusted allowlist (`trustedHostBundleIds` or validated reverse-DNS entries from `customHostApps`) |
| `host_pid` & `host_started_at` | Emitted together from `libproc` `proc_pidinfo(PROC_PIDTBSDINFO)`: `pbi_start_tvsec * 1_000 + min(pbi_start_tvusec, 999_999) / 1_000` (Unix epoch ms, `Int64`, bounded below `2^53 - 1`) | Identical formula in `LiveHostProcessInspector`; compares timestamps with overflow-safe subtraction using `SessionAggregationPolicy.hostStartTimeToleranceMs` (`1_000 ms`) |
| Partial pairing (`pid` without `started_at`) | `resolveFromAncestors` falls back to `.bundleOnly` with `pid` set when `record.startedAtMs == nil` | **Tightened**: `validateBindingStructure` rejects any `(pid, nil)`, `(nil, startedAtMs)`, or PID-carrying `.terminalHint` with `.partialPidPairing` (never degrades to loose bundle match) |
| `overrideBundle` / arbitrary `.app` ancestors | Direct GUI ancestor walks can emit any top-level `.app`; `overrideBundle` skips `isRemoteSession` and `knownHostBundleIds` | **Tightened**: receiver rejects non-allowlisted bundle IDs with `.untrustedHost` unless explicitly configured as a valid reverse-DNS entry in `customHostApps`; rejects missing/mismatched `Info.plist` `CFBundleIdentifier` |
| Nested helpers & `/System/Library/` | Skips `/Contents/Frameworks/`, `/Contents/PlugIns/`, `/Contents/XPCServices/`, `/Contents/Helpers/`, `/Contents/Library/`, and `/System/Library/` | Identical `topLevelInteractiveAppURL(forExecutablePath:)` guard (plus rejects relative paths and `..` segments). `/System/Applications/` (such as `Terminal.app`) is permitted |
| Remote / multiplexer env | `SSH_CONNECTION`, `SSH_TTY`, `SSH_CLIENT`, `MOSH_CONNECTION` suppress all host metadata; `TMUX`, `STY`, `ZELLIJ`, `ZELLIJ_SESSION_NAME`, `TERM_PROGRAM=tmux\|screen` suppress env hints | Received as `.unbound` or missing `hostBinding`; active pets become temporarily visible with a concise localized hint (`"未识别终端"` / `"Unrecognized terminal"`) and focus refuses with `.unbound` |

---

## Host Bundle Registry: Locally Verified vs. Candidate Mappings

### A. Locally Verified via Read-Only `Info.plist` Inspection

These bundle IDs were read directly from installed `.app/Contents/Info.plist` bundles on the development Mac (no app launch, no user config read):

| Preset ID | Display Name | Bundle ID | Status |
| --- | --- | --- | --- |
| `orca` | Orca | `com.stablyai.orca` | Locally verified (`Info.plist`) |
| `codex` | Codex | `com.openai.codex` | Locally verified (`Info.plist`, unified macOS app) |
| `deepseek-harness` | DeepSeek Harness | `com.deepseek.dsh` | Locally verified (`Info.plist`) |
| `antigravity` | Antigravity | `com.google.antigravity` | Locally verified (`Info.plist`) |
| `terminal` | Terminal | `com.apple.Terminal` | Locally verified (`Info.plist`, `/System/Applications/Utilities/Terminal.app`) |

### B. Candidate Preset Mappings (Not Installed / Not Locally Verified Here)

Included in `defaultHostPresets` and `defaultAllowedHostBundleIds` based on vendor docs, Track 06, and public OSS references:

| Preset ID | Display Name | Candidate Bundle ID(s) |
| --- | --- | --- |
| `claude` | Claude | `com.anthropic.claudefordesktop` |
| `cursor` | Cursor | `com.todesktop.230313mzl4w4u92` |
| `iterm2` | iTerm2 | `com.googlecode.iterm2` |
| `ghostty` | Ghostty | `com.mitchellh.ghostty` |
| `warp` | Warp | `dev.warp.Warp-Stable`, `dev.warp.Warp-Preview` |
| `vscode` | VS Code | `com.microsoft.VSCode`, `com.microsoft.VSCodeInsiders` |

### C. Additional Track 06 Candidate Bundles (`candidateHostBundleIds`)

Accepted by `isTrustedHostBundleId` (aligned with Track 06's 26-entry `knownHostBundleIds`), not added to `defaultHostPresets` and not verified locally on this machine:

`org.alacritty`, `net.kovidgoyal.kitty`, `com.github.wez.wezterm`, `co.zeit.hyper`, `org.tabby`, `com.exafunction.windsurf`, `dev.zed.Zed`, `com.jetbrains.intellij`, `com.jetbrains.pycharm`, `com.jetbrains.WebStorm`, `com.jetbrains.goland`, `com.jetbrains.CLion`, `com.jetbrains.RustRover`.

> Note: Bare harness slugs (`codex`, `claude-code`, `deepseek-harness`, `antigravity`, `cursor`, `gemini-cli`, `opencode`, `orca`, `external`) and arbitrary display names are **never** accepted as bundle IDs.

---

## Display & Focus Behavior

### Visibility (`evaluateDisplay(snapshot:context:)`)

1. **Global suppression gates** (apply to both `follow` and `desktop` modes, including pinned and unbound active pets):
   - `!context.enabled` or `snapshot.runtimeState == .disabled` -> `disabled`
   - `snapshot.runtimeState == .paused` -> `paused`
   - `context.isScreenLocked` -> `screen_locked`
   - `context.isFullscreenOccluded` -> `fullscreen_occluded`
2. **`follow` mode (default)**:
   - An entity becomes visible when **any** active non-nested session's verified `HostBinding` matches the effective foreground process (`matchedHostPID` tracks that foreground window).
   - **Global arbitration preserved**: the entity keeps its aggregated `urgency`, `activity`, `badgeCount`, and `winningSessionKey` / `winningHostBinding` from `Snapshot` even when a higher-urgency session lives in a background terminal.
   - **Unrecognized / unreliable binding**: if an entity is active and has **no** reliable binding across its active sessions (for example SSH, tmux, omitted metadata, invalid slug, or untrusted bundle), it becomes **temporarily visible** on `activeScreenVisibleFrame` with `temporarilyVisibleUnbound == true` and a concise hint in `unrecognizedHostHints[entityId]` (`"未识别终端"` / `"Unrecognized terminal"`).
   - **Pinned & hidden**: `pinnedAlwaysVisible == true` keeps a non-hidden entity visible even when idle or backgrounded; `hidden == true` suppresses visibility.
   - **Nested Orca suppression**: non-Orca sessions carrying `parentSessionId` matching an active Orca session (in `orca.sessions` or `orca.namedBots[*].sessions`) are excluded so they do not duplicate an Orca-owned Bot. Independent CLI sessions running in Orca's terminal **without** `parentSessionId` remain visible when Orca is frontmost and focus Orca legitimately.
   - **Orca split/merged**: `orcaSplitNamedBots == true` expands `orca.namedBots` as `"orca:<botId>"` inside Orca only; `false` collapses to `"orca"`.
   - **Interaction grace & occlusion**: hovering/opening a pet menu/dragging while `ownPID` is frontmost preserves `previousActiveHostPID` (if still alive and same user). Bottom-strip occlusion (>=45%) hides the bound host pet unless actively interacting.
3. **`desktop` mode**:
   - Shows all active or pinned non-hidden entities across apps on `activeScreenVisibleFrame`.
   - Still records `unrecognizedHostHints` for active entities without reliable bindings.
   - Still obeys `enabled`, `runtimeState`, screen-lock, and fullscreen suppression.

### Focus Verification (`focusHost` / `focusTarget` / `focusSession`)

Every focus request re-verifies live state via `HostProcessInspecting`:

1. **Strict binding validation**: rejects `.unbound`, invalid non-reverse-DNS IDs (including harness slugs), untrusted bundles, unverified `.exactPID`/`.bundleOnly` bindings, and partial PID pairings (`.partialPidPairing`).
2. **Same-user & trusted app check**: rejects processes with `uid != currentUID`, `isTerminated`, `!isRegularApp`, non-top-level or nested helper executable paths, or missing/mismatched `Contents/Info.plist` `CFBundleIdentifier`.
3. **Exact PID mode** (`.exactPID` with `pid > 0` and `startedAtMs > 0`):
   - Checks exact `pid` and `startedAtMs` within `toleranceMs` (default `1_000 ms`, overflow-safe unsigned difference).
   - PID reuse/drift -> `.pidReuseDetected` (maps to `HostUnavailableReason.pidMismatch`).
   - Bound PID exited while another instance of the same bundle exists -> `.pidMismatch` (refuses to degrade to loose bundle match).
4. **Bundle-only / terminal-hint mode** (no PID/start time):
   - Ignores non-regular/nested Electron helpers when a single legitimate regular main app exists.
   - Rejects conflicts where another user's regular app claims the same bundle ID.
   - Rejects multiple legitimate same-user regular instances with `.ambiguousMultipleInstances` (never guesses).
   - Activates **only** when exactly one trusted instance matches.
5. **Double-click & menu routing**:
   - Double-click (`focusTarget`): picks the highest-priority non-nested session via `SessionAggregationPolicy.isHigherPriority` and validates **that winner's** binding strictly (never borrows a losing session's host).
   - Menu (`focusSession`): validates the exact requested `SessionKey` strictly; nested Orca child sessions return `.remoteOrNestedSuppressed`.
   - Only Orca-owned sessions with `hostBinding == nil` may inherit a verified `com.stablyai.orca` parent binding.
6. **Hard bans**:
   - Never falls back to Orca on unknown, unbound, or failed targets.
   - Never matches arbitrary app names.
   - Never launches applications (`NSWorkspace.openApplication` is never called).
   - Never promises exact terminal tab or pane switching.

---

## Public Interface Guide (for Tracks 09, 10 & 13)

### Core (`OrcaPetStageCore/WindowTrackerCore.swift`)

- **Models**: `HostProcessCandidate`, `HostVerificationFailure` (with `.contractReason: HostUnavailableReason`), `HostActivationOutcome` (with `.contractResult: HostFocusResult`, `.note`, `.localizedMessage(language:)`), `StageDisplayContext`, `EntityDisplayState`, `StageDisplayDecision`.
- **Protocols**: `HostProcessInspecting`, `HostAppActivating` (use fakes in tests to avoid stealing focus).
- **Allowlist & Helpers**:
  - `WindowTrackerCore.defaultHostPresets`
  - `WindowTrackerCore.defaultAllowedHostBundleIds`
  - `WindowTrackerCore.candidateHostBundleIds`
  - `WindowTrackerCore.trustedHostBundleIds`
  - `WindowTrackerCore.validateReverseDNSBundleId(_:)`
  - `WindowTrackerCore.isTrustedHostBundleId(_:customHostApps:)`
  - `WindowTrackerCore.presetId(forHostBundleId:)` / `displayName(forHostBundleId:)`
  - `WindowTrackerCore.topLevelInteractiveAppURL(forExecutablePath:)` / `isTopLevelInteractiveAppPath(_:)`
  - `WindowTrackerCore.unrecognizedTerminalHint(language:)`
  - `WindowTrackerCore.activeOrcaSessionIds(in:)` / `isNestedUnderOrca(session:activeOrcaSessionIds:)` / `winningSession(in:excludingOrcaParents:activeOnly:)`
- **Pure Evaluation & Activation**:
  - `WindowTrackerCore.evaluateDisplay(snapshot:context:) -> StageDisplayDecision`
  - `WindowTrackerCore.focusHost(binding:customHostApps:inspector:activator:toleranceMs:) -> HostActivationOutcome`
  - `WindowTrackerCore.focusTarget(target:snapshot:customHostApps:inspector:activator:toleranceMs:) -> HostActivationOutcome`
  - `WindowTrackerCore.focusSession(key:snapshot:customHostApps:inspector:activator:toleranceMs:) -> HostActivationOutcome`

### AppKit Adapter (`OrcaPetStage/OrcaWindowTracker.swift`)

- `init(processInspector: HostProcessInspecting = LiveHostProcessInspector(), appActivator: HostAppActivating = LiveHostAppActivator())`
- `var onDisplayDecision: ((StageDisplayDecision, [CGRect]) -> Void)?`
- `public private(set) var lastDisplayDecision: StageDisplayDecision?`
- `func updateSnapshot(_ snapshot: Snapshot?, displayMode: DisplayMode? = nil, enabled: Bool? = nil, customHostApps: [String]? = nil, hideInFullscreen: Bool? = nil)`
- `func evaluateDisplay(snapshot: Snapshot, displayMode: DisplayMode? = nil, customHostApps: [String]? = nil) -> StageDisplayDecision`
- `static func isScreenLocked() -> Bool`
- `static func focusHost(binding:customHostApps:inspector:activator:toleranceMs:) -> HostActivationOutcome`
- `static func focusTarget(_:in:customHostApps:inspector:activator:toleranceMs:) -> HostActivationOutcome`
- `static func focusSession(_:in:customHostApps:inspector:activator:toleranceMs:) -> HostActivationOutcome`
- Legacy `updateInputs(...)` (adds optional trailing `displayMode: DisplayMode? = nil`) and hardened `activateHostApp(hostHint:hostMode:customHostApps:inspector:activator:)` remain source-compatible; `activateHostApp` now rejects non-reverse-DNS strings/slugs and never falls back to Orca.

---

## Explicit Non-Guarantees & Remaining Risks

- **No exact tab/pane switching**: Focusing activates the owning macOS `.app` instance only. It cannot guarantee switching to a specific Terminal tab, Ghostty split, iTerm2 tab, tmux pane, or VS Code integrated terminal.
- **No app launching**: If the host app exited, focus returns `.hostNotRunning` / `.pidMismatch` without launching anything.
- **Remote / multiplexer ambiguity**: SSH, Mosh, tmux, screen, and zellij sessions cannot reliably expose the local GUI host PID; they intentionally appear temporarily with `"未识别终端"` / `"Unrecognized terminal"` and refuse jump-to-app.
- **Track 06 `partialPidPairing` risk**: If `HookAdapter.resolveFromAncestors` encounters a process whose `pbi_start_tvsec` is unavailable and emits `host_pid` without `host_started_at`, this receiver will intentionally reject it as `.partialPidPairing` rather than downgrade to loose matching. Track 06 / 13 should confirm whether to omit `host_pid` whenever `startedAtMs` is `nil`.
- **Track 06 `overrideBundle` / custom `.app` risk**: Any legitimate `.app` outside the 26-entry allowlist emitted by Track 06 must be explicitly listed as a valid reverse-DNS ID in `customHostApps` to follow or focus; otherwise it is treated as untrusted (`.untrustedHost` / temporary visibility).
- **AppKit activation API on newer macOS**: `LiveHostAppActivator` currently retains `app.activate(options: [.activateIgnoringOtherApps])` for background `.accessory` agent compatibility; cooperative `app.activate()` on macOS 14+ requires live GUI verification during Track 13.
- **Screen-lock edge cases**: `isScreenLocked()` currently mirrors `StageController.swift` by checking `CGSSessionScreenIsLocked`; fast-user-switching console-detach cases (`kCGSSessionOnConsoleKey`) were not altered and should be verified on real hardware if required.

---

## Verification Scope vs. Unverified Items

- **Offline verified in this slice**:
  - `HostTests.swift` plus existing `OrcaPetStageCoreTests`, `ContractTests`, `MigrationTests`, and `HookAdapterTests` executed with isolated temporary `HOME`, synthetic fixtures, and injectable `FakeHostProcessInspector` / `RecordingHostActivator`.
  - Full `swift build` of `OrcaPetStageCore`, `OrcaPetStage`, and `StageHelper`.
  - Zero focus stealing, zero real hooks, zero user config writes, zero permission changes.
- **Not verified in this slice (owned by integration / runtime pass)**:
  - Live `NSWorkspace` / `libproc` / `Info.plist` inspection against running GUI apps on this host.
  - Candidate terminal/editor apps not installed locally (iTerm2, Ghostty, Warp, VS Code, Cursor, Claude Desktop, and the 13 extra Track 06 candidates).
  - Multi-monitor fullscreen switching, real screen lock/unlock, real double-click focus activation, and interactive SSH/tmux sessions.
  - Cross-track wiring in `StageController`, menu bar, settings UI, and `scripts/smoke.sh`.

---

## GitHub Research & Reuse Decisions

Searched with generic keywords via `gh search`:

- [`jamf/aftermath`](https://github.com/jamf/aftermath) (`MIT`) — Referenced for standard `proc_pidinfo(..., PROC_PIDTBSDINFO, ...)` usage in Swift; implemented a minimal `LiveHostProcessInspector` inline with zero extra dependency.
- [`microsoft/Procexp-Mac`](https://github.com/microsoft/Procexp-Mac) (no SPDX license detected) — Referenced conceptually for process lifetime verification via `PROC_PIDTBSDINFO`; no code copied.
- [`PeonPing/peon-ping`](https://github.com/PeonPing/peon-ping) (`MIT`) — Referenced for macOS terminal bundle IDs (`com.mitchellh.ghostty`, `dev.warp.Warp-Stable`); [`ghostty-org/ghostty`](https://github.com/ghostty-org/ghostty) confirmed active official Ghostty repository.
- [`lwouis/alt-tab-macos`](https://github.com/lwouis/alt-tab-macos) (`GPL-3.0`, incompatible for copying) — Referenced conceptually for `CGSSessionScreenIsLocked` screen-lock probing only; no code copied.
- `NSRunningApplication.runningApplications(withBundleIdentifier:)` patterns surveyed across public Swift repositories; custom `LiveHostProcessInspector` + `WindowTrackerCore.resolveVerifiedProcess` chosen instead to enforce same-user (`pbi_uid`), `Info.plist` `CFBundleIdentifier` cross-check, top-level `.app` executable path verification, PID reuse tolerance, and unique-instance checks with zero third-party dependencies.
