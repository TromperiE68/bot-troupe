# Stage Projection, Locomotion & Lifecycle (`StageStateMachine` / `SlotAllocator`)

This document specifies the v0.5.0 `Snapshot`-to-stage projection slice inside `OrcaPetStageCore`:

| File | Responsibility |
| --- | --- |
| `stage-app/Sources/OrcaPetStageCore/InteractionModels.swift` | `StageMovementState`, `StageAnimationPolicy`, `StageProjectionReport`, `StageRecallResult`, plus existing activity/interaction/sound models |
| `stage-app/Sources/OrcaPetStageCore/SlotAllocator.swift` | `effectiveDockEdge`, `desktopBaselineY`, `stableSlotMap`, `interactionPairTargets`, `offscreenEntryX`/`offscreenExitX`, plus existing dock/peek helpers |
| `stage-app/Sources/OrcaPetStageCore/StageStateMachine.swift` | Single-source-of-truth `applySnapshot`, `wake`, `pause`, `resume`, `recallAllPets`, `setPinned`, `setHidden`, `unpeek`, `freeRoam`, `resetAllProjectionState`, stationary `working` fix, `asking` protection, smooth collab displacement, and backwards-compatible legacy APIs |
| `stage-app/Tests/OrcaPetStageCoreTests/ProjectionTests.swift` | Offline Swift Testing suite covering projection, Orca split/merge, nested suppression, `asking` protection, locomotion separation, display modes/gates, drag/pin/hide/recall/pause/resume, and `SessionStore` end-to-end TTL ownership |

---

## 1. Core Semantics

1. **Single source of truth (zero second aggregation/TTL)**:
   - `SessionStore` owns all `(harness, session_id)` aggregation, dedup, tombstones, parent folding, handshake verification, urgency arbitration, and watchdog TTLs.
   - `StageStateMachine.applySnapshot(...)` projects read-only `Snapshot` values directly into visual `StageBotState` entities and skips legacy `externalActiveTTLSec` (20 min) and legacy `done`/`failed` auto-exit timers whenever `state.isProjectedFromSnapshot == true`.
2. **One Harness = one pet; Orca special-case stays isolated**:
   - Each first-class harness (and `.external` when present) maps to `harness.rawValue` (`PetTarget.harness`).
   - Orca expands to `"orca:<botId>"` (`PetTarget.orcaBot`) only when `snapshot.orcaSplitNamedBots == true && !orca.namedBots.isEmpty`, and collapses to `"orca"` otherwise. Switching modes removes stale Orca entities immediately (except while dragged) so ghost duplicates never appear.
   - `StageStateMachine.normalizeEntityId(_:)` preserves `"orca:<slug>"` verbatim via `HarnessIdNormalizer.orcaNamedBotSlug(from:)` instead of stripping `:` into `-`.
   - Non-Orca sessions referencing an active Orca parent session are filtered via `WindowTrackerCore.isNestedUnderOrca`; all-nested unpinned harnesses are suppressed, while pinned all-nested harnesses stay present as idle.
3. **Winner metadata & badge**:
   - The arbitration winner (`WindowTrackerCore.winningSession`) drives `urgency`, `activity`, `winningSessionKey`, `winningHostBinding`, and sanitized `cwdBasename` (hard-capped at `24` chars via `BubbleTextSanitizer.sanitizeBasename`).
   - `activeSessionCount` is exposed for menus/diagnostics; `badgeCount` (`asking` + `working` only) drives `badgeSpec: SessionBadgeSpec?` (`×N` shown strictly when `count >= 2`, amber on `asking`).
4. **Strict `asking` protection**:
   - `StageStateMachine.isProtectedAskingState(_:)` guards active `asking` states and reminders against `done`, `proud`, `collab`, interaction bubbles/replies, and TTS bubbles (streaming and fixed-duration).
   - `asking` bubbles never dim after 20s (`alpha == 1.0`). Live TTS during `asking` sets `speechSuppressedByAsking = true`.
   - `asking` sound alerts deduplicate by `(entityId, sessionKey, turnId)` across refreshes, backgrounding, and parallel session changes; new turns or new asking sessions emit fresh alerts.
   - User clicks remain responsive (temporary click bubble restores `.asking` afterward).
5. **Stationary `working` fix (locomotion vs. office/idle pose)**:
   - `StageAnimationPolicy.resolve(...)` separates horizontal locomotion from stationary poses:
     - Only actual horizontal displacement (`abs(deltaX) > 0.25pt` on a `dt > 0` tick) plays `.runningRight` / `.runningLeft` (`isMoving = true`, `preferredExtendedKey = nil`).
     - Stationary `working` defaults to `.idle` (never loops `.running`) while preserving explicit `activity` (`coding`, `reading`, `thinking`, `searching`, `compacting`, `running_cmd`, etc.) in `bot.activity` and `bot.preferredExtendedKey`.
     - Zero-`dt` ticks, anchored starts, drag end/cancel, parallel session end, and sleep/wake clear movement flags and stay calm in `.idle` (or `.waiting`/`.review`/`.failed` for those phases).
     - Collaboration/interaction pair adjustments walk smoothly via `targetX` instead of teleporting; `resolvedFacing` follows walk direction while `isMoving == true` (no moonwalking) and applies `facingOverride` once stopped.
6. **Display modes, gates, and reversible controls**:
   - Global gates (`disabled`, `paused`, `screen_locked`, `fullscreen_occluded`) hide stage visibility (`isStageVisible = false`, `needsHighRefreshRate == false`) without discarding anchors, pins, hidden flags, or `asking` reminders.
   - In `follow` mode, backgrounded active entities stay in `bots` with `isVisibleOnStage = false` so switching back restores state and anchor immediately without re-entering or re-chiming sound. Active entities without a reliable host binding display temporarily with `"未识别终端"` / `"Unrecognized terminal"`.
   - `hidden` beats `pinnedAlwaysVisible`.
   - `recallAllPets(now:)` returns `StageRecallResult` (`@discardableResult`) as the explicit user recovery action:
     1. Restores `enabled = true` and cancels both manual and timed pauses (`config = config.resumed()`, clearing `paused` and `pauseUntil`).
     2. Clears all `hiddenBots` (and ignores stale `snapshot.hidden` flags during the recall pass).
     3. Clears all dragged `placements` and `persistedPeekEdges` (pulling multi-screen pets cleanly back into current `horizontalBounds`).
     4. Preserves all skins (`botPets`, `botColors`) and pins (`pinnedBots`).
     5. Briefly showcases connected (`isHandshakeVerified`) and previously hidden entities for `recallShowcaseDurationSec` (`6.0s`, pure UI showcase deadline, not a session TTL); when the stage is empty, spawns the ephemeral `stage-guide` onboarding pet (`BotRegistry.onboardingGuideProfile`, never registered or persisted).
     6. Still obeys `screen_locked` and `fullscreen_occluded` suppression while completing the state recovery underneath.
     7. Never replays sounds (`emitSoundAlerts: false` and preserves `emittedSoundKeys` / `activeAskingSessionByEntity`).
   - Legacy `resetPositions(now:)` remains untouched: it clears anchors and edge-peeks **without** unhiding `hiddenBots`, restoring `enabled`, cancelling pause, or summoning showcase/guide pets.
   - Timed `pause(durationSec:now:)` auto-resumes inside `tick(dt:now:)` via `StageConfig.resumingIfPauseExpired(at:)`.
   - Drag drops on non-Orca harnesses store screen-absolute placements (`isRelativeToOrca == false`); Orca and Orca named bots remain eligible for Orca-relative attachment.

---

## 1.1 Stage v1.1 Update (31-Row Policy, Real Durations, VFX)

Stage v1.1 extends the projection/state machine without breaking existing v0.5/v0.6 behaviour:

- **Waiting vs. running**: waiting-only states select Row 6 `.waiting` with `StageParticleKind.waiting`; explicit asking selects Row 14 via `preferredExtendedKey = "asking"`; stationary `.running` uses Row 7; horizontal displacement remains on Rows 1–2 and is the only path that can override locomotion with optional `walking_right` / `walking_left`.
- **Real skin durations**: `StageStateMachine` reads `frameDurationsProvider` / `setExtendedFrameDurationsProvider` from the selected pack's `frameDurationsMs` (falling back to `1 / fps`), so transition rows, click hop/wave reactions, and frame advance follow the skin's real timing rather than a fixed FPS.
- **Optional extended rows**: missing extended keys degrade through `running_cmd -> running`, `question -> waiting`, `reply -> waving`, `collab -> handoff`/`waving`, then the base animation. Failed states are exempt from interaction pose overrides, dozing disables strolling, and off-screen entry starts more than `120pt` outside the stage.
- **Particles & collaboration**: 19 `StageParticleKind` cases map to the 26 embedded Stardew-style VFX assets; cross-bot links use two-phase sender/receiver cues with arrival at `68%` progress and receiver `reply` acknowledgement from the receive phase onward.
- **Activity controls**: `animationActivity` (Off/Static, Low, Medium, High) scales stroll frequency, secondary micro-motion, and frame/VFX cadence; `AnimationActivity.off` freezes position and frame index and suppresses all particles.

Full details, asset inventory, and settings copy are in [`docs/stage-v1.1.md`](./stage-v1.1.md).

---

## 2. Integration API for `StageController` Wiring (Slice 13)

```swift
// 1. Evaluate display & project authoritative SessionStore snapshot:
let snap = sessionStore.snapshot(context: snapshotContext)
let decision = windowTracker.evaluateDisplay(
    snapshot: snap,
    displayMode: stateMachine.config.displayMode,
    customHostApps: stateMachine.config.customHostApps
)
let report = stateMachine.applySnapshot(snap, displayDecision: decision, now: now)

// Consume sound alerts once (either report.soundAlerts OR stateMachine.drainSoundAlerts(), not both):
for alert in report.soundAlerts {
    alertSoundPlayer.play(kind: alert.kind, dedupeKey: alert.dedupeKey)
}

// 2. Render only visible entities and keep locomotion isolated from static extended rows:
for bot in stateMachine.orderedVisibleBots {
    let extKey = stateMachine.preferredExtendedKey(for: bot.botId) // nil whenever bot.isMoving == true
    let countBadge = bot.badgeSpec
    let safeBasename = bot.cwdBasename
    // pass extKey, countBadge, safeBasename to PetWindowPair / ActivityBadgeRenderer
}

// 3. Sleep/wake notification:
let wakeSnap = sessionStore.wake(context: snapshotContext)
let wakeDecision = windowTracker.evaluateDisplay(snapshot: wakeSnap, displayMode: stateMachine.config.displayMode)
_ = stateMachine.wake(snapshot: wakeSnap, displayDecision: wakeDecision, now: now)

// 4. Unified menu actions:
//    StageAction.pause(durationSec:) -> stateMachine.pause(durationSec:, now:) + sync SnapshotContext.runtimeState
//    StageAction.resume              -> stateMachine.resume(now:) + sync SnapshotContext.runtimeState
//    StageAction.recallAllPets       -> see mandatory persistence & SnapshotContext sync below
//    StageAction.setPinnedAlwaysVisible(target:, pinned:) -> stateMachine.setPinned(target:, pinned:, now:)
//    StageAction.setHidden(target:, hidden:)              -> stateMachine.setHidden(target:, hidden:, now:)
//    StageAction.unpeek(target:)                          -> stateMachine.unpeek(target:, now:)
//    StageAction.freeRoam(target:)                        -> stateMachine.freeRoam(target:, now:)

// Mandatory Slice 13 wiring for Recall All Pets:
let recall = stateMachine.recallAllPets(now: now)
// 1. Persist restored config (`enabled = true, paused = false, pauseUntil = nil`), preserving skins & pins:
try configStore.write(stateMachine.config)
// 2. Persist cleared state (`hiddenBots = []`, `placements = {}`, `peekEdges = {}`):
//    (`recallAllPets` already calls `stateStore?.save(...)` when injected; if Slice 13 owns a separate
//    PetStateStore instance, write PersistedStageState(placements: [:], hiddenBots: [], peekEdges: [:]).)
// 3. Rebuild SnapshotContext with cleared hiddenTargets and running runtimeState before next snapshot():
snapshotContext.runtimeState = .running
snapshotContext.pausedUntilMs = nil
snapshotContext.hiddenTargets = []
let refreshedSnap = sessionStore.snapshot(context: snapshotContext)
let refreshedDecision = windowTracker.evaluateDisplay(
    snapshot: refreshedSnap,
    displayMode: stateMachine.config.displayMode,
    customHostApps: stateMachine.config.customHostApps
)
_ = stateMachine.applySnapshot(refreshedSnap, displayDecision: refreshedDecision, emitSoundAlerts: false, now: now)
// 4. Refresh menu bar / settings UI and keep `recall.showedOnboardingGuide` / `recall.visible` in sync.
//    Never persist `stage-guide` into config.json, state.json, or BotRegistry.
```

### `frameDurationsProvider` Update

Replace `smRef?.bots[botId]?.activity?.rawValue` with `smRef?.preferredExtendedKey(for: botId)` in `StageController` so duration lookup also stays strictly separated during locomotion.

---

## 3. Cross-Slice Conflicts & Follow-Ups Reported for Slice 13

1. **Legacy test assertion conflict (`OrcaPetStageCoreTests.swift:487`)**: `testOnDemandModeDefaultAnchorReuseAndDeferredExit` asserts `bot.animation == .running` on a stationary `working` bot with `activity == nil`. This directly conflicts with the frozen v0.5.0 rule ("no displacement -> idle/office pose, never loop `running`"). That test file is outside this slice and was **not** modified; Slice 13 should update line 487 to `#expect(bot.animation == .idle)` (and optionally assert `bot.isMoving == false`).
2. **Persistence `:` normalization (fixed in Slice 02 `0b463b2`, pending merge)**: On baseline `009d7bfa`, `PetPersistence.swift:218, 222, 226` and `ConfigStore.swift:1801` call `BotIdNormalizer.normalize(...)`, which converts `"orca:alpha"` into `"orca-alpha"` on disk round-trip. Inside this slice, `StageStateMachine.normalizeEntityId(_:)`, `setPinned(target:pinned:now:)`, and `expandSnapshotDescriptors` preserve canonical `"orca:<slug>"` strictly without matching flat `"orca-<slug>"`, aligning with Slice 02's `PersistedEntityKey` convention once merged.
3. **Alert double-delivery guard**: `applySnapshot` populates both `report.soundAlerts` and `pendingSoundAlerts` (`drainSoundAlerts()`). Slice 13 must read one channel only per cycle.
4. **Mandatory persistence & `SnapshotContext` sync**: After `recallAllPets`, `pause`, `resume`, `setPinned`, or `setHidden`, Slice 13 must persist updated `StageConfig` (`enabled`, `paused`, `pauseUntil`, `pinnedBots`) and `PersistedStageState` (`hiddenBots`, `placements`, `peekEdges`), and update `SnapshotContext` (`runtimeState`, `pausedUntilMs`, `hiddenTargets`, `pinnedHarnesses`) before calling `sessionStore.snapshot(context:)`. For `recallAllPets`, pass `emitSoundAlerts: false` on the immediate refresh snapshot (subsequent live snapshots continue deduplicating via `emittedSoundKeys`). Never persist the ephemeral `stage-guide` onboarding pet.

---

## 4. Open-Source References Checked

Searched GitHub via `gh search` using generic Swift keywords before implementation; zero runtime dependencies were added:

- [`square/workflow-swift`](https://github.com/square/workflow-swift) (`Apache-2.0`) — Surveyed unidirectional state-to-view projection patterns; **not adopted** to keep zero external dependencies and reuse `StageContracts` / `SessionStore` directly.
- [`ReactKit/SwiftState`](https://github.com/ReactKit/SwiftState) (`MIT`) — Surveyed finite state machine DSLs; **not adopted** to avoid adding runtime dependencies over the existing `StageStateMachine` architecture.
- [`VictDog/kujira-pet`](https://github.com/VictDog/kujira-pet) (`Other`) — Ecosystem reference only; **not adopted** (different video-based rendering architecture).

---

## 5. Verification Scope

- **Offline verified in this slice**: `ProjectionTests.swift` and existing Core tests under isolated temporary `HOME`, cache, and fixture directories; Release build; zero real hooks, focus stealing, audio playback, LaunchAgents, or user config access.
- **Not verified in this slice (owned by integration / real-host acceptance)**: Live AppKit sprite rendering of final shipped artwork packs, real `StageController` / menu bar / settings window wiring, multi-monitor fullscreen transitions, live sleep/wake hardware events, and audible TTS/chime playback.
