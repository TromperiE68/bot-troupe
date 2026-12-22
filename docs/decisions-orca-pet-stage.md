# AI Pet Stage v0.5.0 Open-Source Improvement Decisions, Cross-Track Contracts & Acceptance Plan

> **Baseline**: `pet050-preview` (`main` `4d94767` → Phase 2 `c54886d` → Phase 3 runtime fixes `ea4412e` + Behavior Config `358cba7` + Behavior UI `72b6fc2`, `orca-pet-stage` v0.5.0)  
> **Scope**: **Every improvement in this milestone targets general open-source users** on a single unified code path. No feature, test, or public document may depend on personal Bot names, fixed Bot counts, local host paths, private artwork packs, or private services.  
> **Ownership**: Tech Lead, Runtime & Integration (Neon); Behavior Config & Model API (Config Neon, `pet158-data` `358cba7`); Settings Window UI (Helium UI, `pet158-ui` `72b6fc2`); Earlier Phase 2 Roster/Stage/UI baselines (`1211347`, `d860b1b`, `9faeecf`, `185bc56`, `11ddbcc`).  
> **Current Gate**: Phase 3 runtime/visibility/TTS/diagnostics fixes + Behavior Config (`358cba7`) + Behavior UI (`72b6fc2`) integrated on `pet050-preview`; **never push, publish, or modify `main` automatically**.

---

## 1. Root-Cause Audit of Baseline (`795d8d2`)

Real-machine observation on `795d8d2` showed: Stage received events, Settings displayed only a single active named Orca Bot row (read-only, labeled `Built-in Pixel`), and no desktop pet was visible. Code inspection identified five concrete root causes affecting general users:

| ID | Observed Gap | Source Location | Root Cause |
| --- | --- | --- | --- |
| **RC-1** | Settings showed only Bots with currently active sessions; idle Bots with no open chat could not be pre-configured | `SessionStore.swift:2942-2986`, `SettingsReducer.swift:1872-1897` | `SessionStore.buildSnapshotLocked` emits `HarnessSnapshot.namedBots` strictly from `activeSessions`, and `SettingsReducer.buildOrcaCard` rendered only `orca?.namedBots`. `BotRegistry.reloadFromDisk()` / `orcaNamedBotProfiles(config:)` already discover `~/.orca/bots/<bot-id>/bot.json` dynamically, but inactive Bots were not merged into Settings. *(Fixed in Data baseline `1211347` via `OrcaBotRosterItem` / `SettingsModel.orcaBotRoster()`.)* |
| **RC-2** | Installed user pet packs fell back to `Built-in Pixel` in Orca Bot rows | `StageController.swift:1100-1111` vs `SessionStore.swift:2956-2960` | **Dictionary key mismatch**: `StageController.buildSnapshotContext` keyed `orcaBotDisplayNames` / `orcaBotAccentColors` / `orcaBotAssignedPacks` by `"orca:<slug>"`, while `SessionStore.buildSnapshotLocked` looked up bare `"<slug>"`, missing every entry and falling back to the Orca harness's procedural companion. *(Fixed in Data baseline `1211347` via `SessionStore.lookupOrcaContextValue`.)* |
| **RC-3** | Orca Bot rows were read-only and collapsed at the bottom of `Pets` | `SettingsWindow.swift:563-595, 762-772`, `SettingsReducer.swift:1194-1215`, `StageContracts.swift:1671-1740` | `PetsTabView` always placed the 7 tool cards first with `OrcaInlineCard` collapsed underneath, and each Bot row rendered plain read-only `Text`. `SettingsViewState.skinPickerHarness` and `SettingsIntent.selectSkin` accepted only `HarnessID`, even though `StageAction.selectSkin(target: PetTarget, packId:)` and `StageController.applySelectSkin` already support `.orcaBot(botId:)`. |
| **RC-4** | Desktop pets did not appear reliably on try-on, speech, or background collaboration | `WindowTrackerCore.swift:1665-2050`, `StageStateMachine.swift:1754-1763, 2485-2525, 4829-4844`, `SecurityCore.swift:1320-1356` | Four gaps:<br>1. **Follow-mode frontmost gate**: in `DisplayMode.follow`, opening Settings (`ownPID` frontmost) or having zero active sessions (`stage_idle`) yields `visible = false`, blocking desktop try-on without a dedicated transient preview state.<br>2. **Background collaboration drops idle Bots**: `StageStateMachine.applySnapshotInternal` resolves `activeInteractions` only against `descriptorIds` (active sessions), silently dropping interactions when either participant is idle; `WindowTrackerCore` also ignores `activeInteractions`.<br>3. **Speech/TTS path disconnected**: `POST /bubble` writes `SessionStore.speechOverlays` without projecting into `Snapshot`/`StageStateMachine`; `syncTTSIntoActiveBots` uses bare `<slug>` keys (missing `"orca:<slug>"`) and cannot bypass `stage_idle`.<br>4. **Sync host binding**: `SessionStore.applySync` sessions carry `hostBinding == nil` unless inheriting verified `com.stablyai.orca`. |
| **RC-5** | Dialog bubble palette was non-configurable | `PixelBubbleRenderer.swift:100-175` | `PixelBubbleRenderer` hardcodes cool slate (`light`/`dark`) for normal bubbles, teal (`interactionLight`/`interactionDark`) for collaboration, and warm orange (`askingLight`/`askingDark`) only for `asking`, with no user-selectable global bubble style option. |

---

## 2. Open-Source Product Decisions & Rationale

### D1. Visual-Only Pet Skins, Never Read or Switch Chat Models
- **Decision**: Pet selection binds strictly to visual skin IDs in `config.json` (`botPets`). The app **never** reads, infers, writes, or switches any Bot's LLM/conversation model (`bot.json`'s `agent` field is completely ignored).
- **Rationale**: **Per-Bot skinning preserves identity** without coupling appearance to model routing or mutating Orca bot definitions.

### D2. Capability-Driven Settings Layout (Dynamic Orca Roster When Available, Standalone Tool UX Intact)
- **Decision**:
  - **When Orca is installed or local Orca Bots exist**: `Pets` displays the **Orca Bots** section at the **top** (expanded by default), listing **all dynamically discovered Orca Bots** (`0..N`, including Bots with no open chat, with clean empty-roster copy when `0` Bots exist). The 7 AI coding tool cards remain fully functional directly below.
  - **When Orca is absent and 0 local Orca Bots exist** (standalone or single-tool users): `Pets` displays only the 7 AI coding tool cards cleanly with zero empty Orca chrome, preserving the standalone single-tool experience unchanged.
- **Rationale**: **Top-level full roster enables presetting** for Orca users without penalizing standalone zero-Orca or single-tool users.

### D3. Per-Bot Skin Selection, Instant Transient Desktop Try-On, Confirm to Save / Cancel to Restore
- **Decision**:
  - Each Orca Bot (and each coding tool) independently selects from dynamically discovered installed pet packs (`Auto (<resolved name>)`, `Built-in pixel` procedural companion, preinstalled/`model-pets` packs, and user/sidekick/stamp packs).
  - Clicking a candidate pack immediately triggers a **transient desktop try-on** showing that Bot/tool wearing the candidate skin on screen (even while idle or while Settings is frontmost, while still obeying `screen_locked`, `fullscreen_occluded`, and `disabled`) with **zero disk writes**.
  - **Confirm / Save** persists via `ConfigStore` (App-process single writer) and ends try-on cleanly; **Cancel / `Esc` / dismiss** restores the previously saved appearance with zero `config.json` / `state.json` mutation, and an idle pet exits automatically.
- **Rationale**: **Try-on provides immediate visual feedback** at real desktop scale without risky auto-writes.

### D4. On-Demand Appearance & Automatic Idle Exit
- **Decision**: Desktop pets appear on demand for:
  1. **Daily tasks** (`working`, `waiting`/`asking`, `done`, `failed`), including **active dispatched Orca structured workers** attributed strictly to their reliable root dispatching Bot (so when a Bot's Home Chat finishes while its worker(s) keep running, the Bot stays visibly present until its last active task finishes, deduplicates multiple workers into one pet, folds nested underlying tools, and never keeps stale/resting/unclosed-terminal workers permanently on stage),
  2. **Speech / TTS playback** (`TTSClient` `/status` or `POST /bubble` speech overlay, never overriding `asking`),
  3. **Background cross-Bot collaboration** (`POST /interaction`, briefly summoning non-hidden participants even if idle),
  4. **Active try-on preview** (transient, non-persistent).
  When all triggers end and the pet is not explicitly pinned (`pinnedBots`), it exits smoothly after its configured linger duration (`lingerSeconds`) so the desktop stays uncluttered.
- **Rationale**: **On-demand presence avoids idle clutter** while surfacing active work (including background dispatched workers), voice, and collaboration immediately.

### D5. Unified Warm-Orange Pixel Bubble Style (Legacy Config Compatible)
- **Decision**: All Stage desktop pet dialog bubbles across every Bot and every coding tool are **unified to the warm-orange stepped pixel bubble palette** (`PixelBubbleRenderer.swift` `askingLight`/`askingDark` family), and the Settings bubble-style selector is removed to keep preferences focused and uncluttered.
  - **State differentiation in Light & Dark appearances**:
    - `asking`: pixel `[!]` badge + `待答`/`Asking` tag + stronger orange border/left stripe + never dims (`alpha == 1.0`);
    - `failed`: dedicated red-framed error palette (`orangeFailedLight`/`orangeFailedDark`) + pixel `[×]` badge + error tag;
    - `interaction`: linked dual-node pixel glyph + `协作`/`Collab` tag;
    - `tts`: `语音`/`Voice` tag;
    - `done` / `chat`: clean warm-orange pixel bubble with Bot accent gem.
  - **Legacy config compatibility**: `StageConfig.bubbleStyle` accepts legacy `"default"`, `"orange"`, missing, null, or unrecognized values without migration errors and resolves uniformly to `.orange` without proactively rewriting untouched v2 user files on read.
  - **Strict scope boundary**: applies solely to `orca-pet-stage`'s `PixelBubbleRenderer`; **never** modifies Orca chat UI or macOS/Orca system themes.
- **Rationale**: Provides a cohesive, immediately recognizable pixel-bubble identity across all tools and Bots with zero extra toggle clutter while preserving full backward compatibility for existing configs.

### D6. Single Unified Open-Source Code Path
- **Decision**: All code, tests, scripts, and public docs must work identically out of the box with zero personal Bot names, zero fixed Bot counts, zero local paths, zero private artwork packs, and zero private services. Any local-host check (e.g., verifying a local user's installed Bots during personal smoke acceptance) belongs strictly to the live machine test session and never enters source, tests, or public documentation.

### D7. Universal Global & Per-Bot Behavior Policy (Presence, Cap & Linger)
- **Decision**: Open-source users can configure stage visibility and timing globally and override per Bot or per tool with clean inheritance:
  - **Global settings** (persisted in `StageConfig`, single source of truth):
    - `maxVisiblePets` (reuses `maxConcurrentPets`, range `1...20`, default `3`): counts **unique** Bots/entities (multiple sessions on one Bot count as `1`). Deterministic priority when over cap: `asking > active keepVisibleWhileWorking > pinned > urgency > latestOccurredAtMs > canonical entityId`.
    - `keepVisibleWhileWorking` (`Bool`, default `false`): `false` preserves existing on-demand/follow visibility; `true` keeps actively `working`/`asking` Bots visible across app switches while strictly yielding to manual hide/close, `disabled`, `paused`, `screen_locked`, and `fullscreen_occluded`.
    - `lingerSeconds` (`Double`, range `0.0...300.0`, default `6.0` matching `SessionAggregationPolicy.doneTTLSec`): post-task linger starting **only once** after a Bot's last active task completes (`done`/`failed`). Supports `0` (immediate exit) and fractional seconds; duplicate terminal events never extend the deadline; re-entering work cancels linger immediately; direct `working -> idle` cancellation/expiry exits immediately without linger.
  - **Per-Bot / per-tool overrides**: `botKeepVisibleWhileWorking` and `botLingerSeconds` keyed by canonical `"orca:<slug>"` or canonical harness ID; passing `nil` restores global inheritance.
- **Rationale**: Gives users predictable control over screen density, active-work persistence across app switches, and exit cadence without hardcoding any specific Bot or forcing resident mode.

### D8. Lively (`活泼型`) Default Daily Activity Style Direction
- **Decision**: Record **lively (`活泼型`)** as the default daily activity style direction for desktop pets: small-range proactive strolling around their stage/anchor zone, expressive idle actions, and moderate multi-pet interactions, **prioritizing reuse of existing animations and state-machine behaviors**.
- **Guardrails**: Must not override user-configured preferences, trigger unsolicited voice/TTS playback, enable all-resident mode, or expand unconfirmed feature scope.

---

## 2.5 Phase 3 Root-Cause Audit & Diagnostics Findings (Post-`c54886d`)

Live read-only inspection and 24-second `CGWindowListCopyWindowInfo` tracing during real Orca Home Chat identified four concrete runtime defects and confirmed three diagnostic semantics:

| Priority | ID | Issue / Finding | Root Cause & Fix |
| --- | --- | --- | --- |
| **P0** | **P3-1** | Active Home Chat pet disappeared whenever Pet Settings was open (or closed while Stage `.accessory` app remained frontmost) | `WindowTrackerCore.evaluateDisplay` kept `effectiveFrontmost = ownPID` when `previousActiveHostPID == nil` and returned `visible = false, reason = host_not_frontmost`. Fixed by scanning z-ordered `CGWindow`s (`layer == 0, alpha > 0.05, ownerPID != ownPID`) to look through `ownPID` to the topmost visible regular host window (`ea4412e`). |
| **P1** | **P3-2** | Legacy flat `state.json` placements ignored after `"orca:<slug>"` split, causing left-edge clipping over host sidebar | `StageStateMachine` looked up `persistedPlacements[entityId]` strictly by `"orca:<slug>"`, missing legacy bare `"<slug>"` keys. Fixed via `rawPlacement(for:)` / `resolvedPeekEdge(for:)` canonical-first fallback + cleanup on drag-drop (`ea4412e`). |
| **P1** | **P3-3** | Long-running (>180s) real Orca work truncated by TTL watchdog | `SessionStore.applySync` skipped `existing.connectionId != nil` sessions, so periodic `sync` heartbeats never refreshed `expiresAtContinuousMs` for active `working` turns. Fixed to extend `expiresAtContinuousMs` on matching `working` sync heartbeats without altering `asking` or masking abnormal exit (`ea4412e`). |
| **P1** | **P3-4** | Clicking an Orca pet could summon a different fallback Bot via external TTS (cross-module root cause) | `StageController.triggerPetClick` sent `"orca:<slug>"` with internal prefix to external TTS `/enqueue`; an external server missing `"orca:<slug>"` fell back to its default Bot, and `StageStateMachine.syncTTSIntoActiveBots` summoned that fallback Bot when `/status` lacked `source="pet-click"`. Fixed by unwrapping bare `<slug>` for TTS requests, suppressing third-party summons matching recent click phrases (<15s), and using canonical `"orca:<slug>"` for legitimate speech (`ea4412e`). |
| **Info** | **P3-5** | Diagnostics `named_bots=0` vs Settings roster, `tts_command_trusted=false`, `launch_at_login=not_found` | Verified normal at idle: `named_bots` counts active Orca sessions (`0` at idle, does not affect skin binding or on-demand appearance); `tts_command_trusted=false` is normal when custom voice uses loopback HTTP `ttsSpeakUrl` with no CLI command; `launch_at_login=not_found` is normal for ad-hoc installs outside `/Applications` launched via LaunchAgent. Diagnostics now report `roster_bots=<N> active_named_bots=<M> named_bots=<M>` for clarity while preserving `named_bots=` compatibility (`ea4412e`). |

---

## 3. Resolved Design & Hardening Items

| ID | Item | Resolution | Commit |
| --- | --- | --- | --- |
| **Q1** | `.orange` bubble visual parity & multi-state contrast | Implemented in `PixelBubbleRenderer` using warm-orange stepped pixel family (`askingLight`/`askingDark`) with dedicated red-accented `orangeFailedLight`/`orangeFailedDark`, `[!]` Asking badge, `[X]` Error badge, dual-node Collab icon, and Voice tag; verified via Light & Dark offscreen visual regression sheets. | `185bc56` |
| **Q2** | Transient try-on timeout, Auto preview & safe cancel | `StagePreviewCoordinator` (`defaultDurationSec = 6.0`, clamped `1.0–15.0s`), `previewConfig(base:target:petPackId:)` properly clearing explicit skins when previewing `Auto` (`nil`), wired to `SettingsDependencies.onPreviewSkin` / `onCancelSkinPreview`; `Esc` (including attached sheet key window), Cancel, hide, and window close all restore with zero disk writes; Save clears any active preview overlay immediately. | `185bc56`, `11ddbcc`, `7eb0088` |
| **Q3** | `bubbleStyle` forged-key guards & Field Docs | Added `"bubblestyle"` / `"bubble_style"` to `EventDecoder.forgedConfigKeysLower` and `StageRouteValidator.forbiddenConfigKeysLower` (HTTP `403` across `/config`, `/event`, `/orca/presentation`, `/bubble`, `/interaction`) and documented `bubbleStyle` in `SettingsConfigFieldDoc`. | `d860b1b`, `7eb0088` |
| **Q4** | `BotRegistry` trusted-file checks & refresh sync | Enforced `(st_mode & 0o022) == 0` and JSON nesting depth guard in `BotRegistry.reloadFromDisk()` so standard `0755`/`0644` and private `0700`/`0600` installs work without modifying permissions while abnormal entries skip safely; wired `botRegistry.reloadFromDisk()` in `SettingsModel.refresh()` and external-config/menu skin callbacks; generalized `OrcaBotRosterTests.swift`. | `9faeecf`, `7eb0088` |

---

## 4. Three-Track Contracts & Verified Baselines

### 4.1 Shared Invariants
- **Canonical Orca Bot slug**: `BotIdNormalizer.canonicalOrcaBotSlug(from:)` (`[a-z0-9_-]+`, rejecting `group-*`, `stage-guide`, paths, colons, control chars).
- **Canonical persistence key**: `PersistedEntityKey.orcaBot(slug:)` -> `"orca:<slug>"` (never collides with `HarnessID.sevenTools` or flat harness aliases).
- **Stable installed Pet ID**: `LoadedPetPack.selectionId` (`model:<asset-id>`, `preinstalled:<harness>`, or user pack `id`); `nil` = Auto, `PetResolver.proceduralPackToken` (`"__procedural__"`, hidden from UI copy) = Built-in pixel.
- **Single config writer**: native App `ConfigStore` (`config.json` v2); HTTP `* /config` stays `403 config_write_forbidden`.

### 4.2 Helium Data (`pet158-data`) — Audited Baseline `1211347` + `BubbleStyle` Addition
- **Audited & merged (`1211347` → `4d6ab8e`, `230/230` Swift tests passing)**:
  - **Permission boundaries verified**: `BotRegistry.reloadFromDisk()` uses `open`/`openat` with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, `fdopendir`, `fstat` UID ownership checks, `st_nlink == 1` (no hardlinks), inode deduplication, and `256 KiB` bounded reads. Reads strictly sanitized `name` + valid `#RRGGBB` `avatarColor`; never reads `agent`, `members`, chat history, or session files; excludes `group-*`, `stage-guide`, and non-bot directories.
  - **Backward compatibility verified**: `StageConfig.selectedOrcaBotPet` / `settingOrcaBotPet` / `selectedOrcaBotColor` read `"orca:<slug>"` first, fall back to legacy bare `<slug>` only when not a harness ID/alias, clean stale non-harness bare keys on write, and preserve missing explicit selections (`isSelectedPackMissing = true`) without deleting user config. `ConfigStore` v1->v2 scan skips `group-*`.
  - **RC-2 fixed & verified**: `SessionStore.lookupOrcaContextValue(forSlug:in:)` accepts both `"orca:<slug>"` and bare `"<slug>"`.
  - **Public APIs ready for UI/Stage**: `OrcaBotRosterItem`, `OrcaCardViewState.roster`, `SettingsReducer.buildOrcaBotSkinOptions`, `SettingsModel.orcaBotRoster()`, `reloadOrcaBotRoster()`, `availableOrcaBotSkinOptions(for:)`, `setOrcaBotSkin(for:to:)`, `skinOptionThumbnail(for:orcaBotId:)`, `PetResolver.resolveOrcaBot(for:config:)`.
- **Audited & merged (`d860b1b` → `912e0bf`, layered cleanly on `1211347`)**:
  - `BubbleStyle` (`case `default` = "default"`, `case orange = "orange"`, `init(fuzzy:)` safely defaults missing/null/unrecognized values to `.default`).
  - `StageConfig.bubbleStyle` (Codable, JSON serialization, `StageConfigPatch`, `knownJSONKeys`), `SettingsViewState.bubbleStyle`, `SettingsModel.bubbleStyle` & `setBubbleStyle(_:)` (persists via `ConfigStore`, never mutates bot skins or chat models).
  - Portability tests in `BubbleStyleAndPortabilityTests.swift` covering clean config, zero-Orca, empty roster, arbitrary Bot counts, and legacy upgrade.

### 4.3 Helium UI (`pet158-ui`)
- **Owned files**: `SettingsReducer.swift`, `SettingsModel.swift`, `SettingsWindow.swift`, `SettingsTests.swift`.
- **Required contracts**:
  1. **Capability-based `Pets` layout**:
     - When `orcaCard != nil` (Orca detected, verified, or `roster` non-empty): display Orca Bots at the **top** (expanded by default) showing all `orca.roster` entries (`0..N`, clean empty-roster notice when `0` Bots exist), each with current resolved pet thumbnail/name, active/idle indicator, and interactive `Skin`/`换装` action; 7 coding tools render below.
     - When `orcaCard == nil` (no Orca app and 0 discovered Bots): render only the 7 coding tools cleanly without an empty Orca section.
  2. **Unified skin picker with transient try-on + Confirm / Cancel**:
     - Generalize picker target to `PetTarget` (`.orcaBot(botId:)` and `.harness(HarnessID)`).
     - Maintain `initialPackId` + `draftPackId`; selecting a candidate invokes `onPreviewSkin?(target, packId)` without writing disk; **Confirm** saves via `setOrcaBotSkin` / `selectSkin` and invokes `onEndSkinPreview?(target, true)`; **Cancel** / `Esc` / close invokes `onEndSkinPreview?(target, false)` and restores `initialPackId` with zero disk writes.
  3. **Global bubble style selector**:
     - Expose `BubbleStyle` (`Default` / `Orange` | `默认` / `暖橙`) in Settings (`Behavior` tab or cleanly grouped appearance control) wired to `SettingsUIAction.setBubbleStyle(_:)`.
  4. **Zero model UI & offscreen rendering**: never display or edit chat/LLM models; preserve `SettingsOffscreenRenderer` Light/Dark support.

### 4.4 Helium Stage (`pet158-stage`)
- **Owned files**: `StageStateMachine.swift`, `WindowTrackerCore.swift`, `OrcaWindowTracker.swift`, `StageController.swift`, `PetPanel.swift`, `PixelBubbleRenderer.swift`, `ProjectionTests.swift`, `HostTests.swift`.
- **Required contracts**:
  1. **Transient desktop try-on**: `beginSkinPreview(target:packId:durationSec:now:)` / `endSkinPreview(target:commit:now:)`, bypassing `stage_idle` and `host_not_frontmost` while obeying `screen_locked`, `fullscreen_occluded`, and `disabled`; never writes `config.json`/`state.json` or plays alert chimes; idle target exits cleanly on cancel/expiry.
  2. **On-demand appearance & idle exit**:
     - Daily task events (`working` / `asking` / `done` / `failed` -> idle exit), including reliable `follow`-mode visibility for `com.stablyai.orca` and verified host inheritance on `sync`.
     - Speech/TTS (`POST /bubble` + `TTSClient` `/status`) unified onto `"orca:<slug>"`, summoning idle speaker without overriding `asking`, exiting after speech ends.
     - Background collaboration (`POST /interaction`) materializing ephemeral non-hidden collaborators even when idle and exiting when expired.
  3. **Optional global bubble style rendering**: accept `bubbleStyle: BubbleStyle` in `PixelBubbleRenderer` (included in `CacheKey` and `PetWindowPair`'s `lastBubbleSignature`), rendering `.default` as the existing default palette and `.orange` as the unified warm-orange palette across all Bots and tools while keeping `asking`, `failed`, `interaction`, `tts`, and `done`/`chat` visually distinct in Light/Dark; strictly scoped to Stage pet bubbles.

---

## 5. Open-Source Feature & Change Catalog (`main..HEAD` + Planned Integration)

Audit of all commits since `main` (`4d94767`) confirms a single generic open-source code path with zero host/private dependencies:

| Commit / Track | Open-Source User-Facing Change | Public-Repo Sync Status |
| --- | --- | --- |
| `73620db` | Runtime detection of installed macOS host apps (including Orca) and dynamic native `.app` icon loading via `NSWorkspace.shared.icon(forFile:)` (zero bundled third-party trademarks) | **Ready** (verified clean) |
| `d52b5d0` | Refined Pets 2-column grid contextual hints + MIT-licensed `lobe-icons` vector fallback shapes (`HarnessBrandIcons.swift`) | **Ready** (verified clean) |
| `21e044b` | Light/Dark Codex hint contrast fix, verified DeepSeek Harness hint guard, LobeHub MIT attribution | **Ready** (verified clean) |
| `cbcfd9e` | Fix `install.sh` health-check Python f-string quoting | **Ready** (verified clean) |
| `795d8d2` | Register Orca bridge `pending_handshake` generation at startup strictly when Orca app is detected (no-op for zero-Orca standalone users) | **Ready** (verified clean) |
| `1211347` (Data) | Dynamic read-only Orca Bot roster (`BotRegistry`), `"orca:<slug>"` namespace isolation & legacy flat-key compatibility, `SessionStore` context key lookup fix (RC-2), `PetResolver.resolveOrcaBot`, `SettingsModel` roster & skin binding APIs | **Integrated** (`4d6ab8e`) |
| `d860b1b` (Data) | Optional global `BubbleStyle` (`.default` / `.orange`) in `StageConfig`, `SettingsViewState`, `SettingsModel.setBubbleStyle(_:)`, and portability test suite | **Integrated** (`912e0bf`) |
| `185bc56` (Stage) | Ephemeral desktop try-on (`StagePreviewCoordinator` + `StageController`), background collaboration on-demand visibility & idle exit, and optional global `.orange` `BubbleStyle` rendering in `PixelBubbleRenderer` / `PetPanel` | **Integrated** (`97a17b4`) |
| `11ddbcc` (UI) | Capability-driven Settings `Pets` layout (Orca Bots top when present; standalone 7 tools when absent), per-Bot skin picker with try-on/Save/Cancel, global `BubbleStyle` segmented selector | **Integrated** (`9a28293`) |
| `7eb0088` (Integration) | End-to-end wiring of `onPreviewSkin`/`onCancelSkinPreview` to `StageController`, `"Auto"` (`nil`) preview fix, window-close/hide/`Esc` sheet cancel, live refresh sync on external config/menu edits, HTTP `bubbleStyle` forged-key `403` guards + Field Docs, and `IntegrationWiringTests` | **Integrated** (`7eb0088`) |
| `9faeecf` (Data) | `BotRegistry` `(st_mode & 0o022) == 0` trusted-file alignment (preserving `0755`/`0644` installs without permission edits), JSON depth guard, abnormal-entry isolation, and generalized roster tests | **Integrated** (`d6f244b`) |
| `ea4412e` (Runtime) | Home Chat `ownAppFrontmost` look-through, legacy flat `state.json` placement fallback, `applySync` long-running work heartbeat, cross-module click TTS bare-slug unwrap & anti-fallback-bot hijack, diagnostics `roster_bots`/`active_named_bots`, unified warm-orange `PixelBubbleRenderer`, `StageBehaviorRuntimePolicy` / `StageUniqueBotCapResolver` / `StageBotLingerTracker` | **Integrated** (`ea4412e`) |
| `358cba7` (Config) | Global & per-Bot Stage behavior config (`maxConcurrentPets` 1–20 default 3, `keepVisibleWhileWorking`, `lingerSeconds` 0–300 default 6.0, per-Bot overrides & inheritance), `SettingsModel` API, HTTP `403` forged-key guards, unified `.orange` `BubbleStyle` compatibility | **Integrated** (`pet050-preview`) |
| `72b6fc2` (UI) | Settings Behavior global presence/linger card, per-Bot / per-tool override popover with `0s`/decimal/restore-inherit support, removal of BubbleStyle selector | **Integrated** (`pet050-preview`) |
| `bd182e0`..`9ce29c1` (UX) | Ephemeral try-on slot avoidance (`StagePreviewCoordinator.resolvePreviewSlotX`), strict exact/token auto skin match without hash-borrowing or substring leaks, accurate `.app` login-item copy, Orca roster & skin-picker clipping fixes, isolated black-box UX regression harness (`tests/ux/repro_ux.py`) | **Integrated** (`pet050-preview`) |
| Cap & Overlap Hardening | Strict `orderedVisibleBots.count <= maxVisiblePets` enforcement across enter/leaving/backfill transitions, widened `SlotAllocator` separation for `PetPanel` padding, non-destructive runtime `resolveNonOverlappingScreenPositions` for neighboring/mixed `state.json` anchors with canonical-first conflict isolation | **Integrated** (`60c8298`) |
| `5f23922` (UX) | Click echo dedup isolation by source (`pet-click` / `user_click` vs dropped-source `""`/`tts`/`http` vs independent non-click speech), per-Bot 15s history buffer, preventing out-of-order click fallback summon or wrong-bot bubble attachment | **Integrated** (`pet050-preview`) |
| Structured Worker Attribution | Read-only local Orca orchestration observer (`OrcaStructuredWorkerReader` using macOS SDK `SQLite3`, zero external deps, zero new plugin permissions) + `SessionStore.reconcileStructuredOrcaWorkers` keeping dispatching Bot visible when only its structured workers run, deduplicating same-Bot workers & nested tools, excluding resting/idle/completed/expired/non-Bot rows, and starting linger only after the last task ends | **Integrated** (`737cc98`) |
| Structured Worker Hardening | `OrcaStructuredWorkerPollGate` lifecycle gating (zero background reads & immediate derived-session cleanup on explicit disconnect/uninstall/pause/disable/stop, monotonic epoch fencing against in-flight races, clean resume/reconnect recovery without forging plugin handshake), NULL-lease freshness cap (`180s`), unchanged-poll main-thread coalescing with 30s TTL renewal & cached formatters, bounded 60s coordinator cache with per-hit `bot.json` re-verification & symlink-safe canonical paths, verified `PRAGMA query_only = ON`, and WAL/SHM sidecar trust & zero-file-creation guards (never using `immutable=1` to ignore live WAL) | **Integrated** (`44026e7`) |
| Reset-All Gate & Lost-Completion Sync Reconcile | (1) `SessionStore.resetAll` intentionally preserves `orcaExplicitlyDisconnected` and `StageController.registerOrcaBridgeIfNeeded` checks `!isOrcaExplicitlyDisconnected`, preventing Reset All from bypassing explicit disconnect/uninstall authorization; `OrcaStructuredWorkerPollGate.resetAndSyncEligibility` unconditionally bumps epoch (blocking pre-reset in-flight backfill) and immediately resyncs polling when resetting out of pause/disable. (2) `SessionStore.applySync` anchors long-task heartbeat renewal to live `sync` observation time (preventing fixed `stateStartedAt` truncation past 180s/600s), prunes `isFromSync` per session key, and reconciles generation-bound `.orca` `working` sessions missing a `done` event after 2 distinct post-grace (`>=10s` after last v2 event, `>=8s` apart) authenticated `sync` omissions (~20–25s instead of 180s) while preserving 6s normal `done` linger, single-miss fault tolerance, 180s watchdog when `sync` stops, same-Bot multi-session, `asking`, and `worker:*` structured workers without modifying plugin permissions or reading private session data | **Integrated** (`pet050-preview`) |

### Public Open-Source Repository Sync Checklist (Post-Acceptance, No Publish/Push Now)
Before syncing the sanitized `orca-pet-stage/` tree to the standalone public open-source repository:
1. Run `bash orca-pet-stage/scripts/check.sh` (including `gitleaks`, `test-docs.sh`, `shellcheck`, and `ORCA_PET_STAGE_PRIVATE_TERMS_FILE` external blocklist).
2. Confirm `git diff main..HEAD -- orca-pet-stage/` touches only generic open-source paths under `orca-pet-stage/` (never monorepo governance files, local ops scripts, or private themes).
3. Prepare a clean summary of the exact delta (`main..HEAD` under `orca-pet-stage/`) for owner review; **never** publish, tag, or push to any remote automatically.

---

## 6. GitHub Research & Reuse Evaluation

Generic `gh search` queries were run prior to design (zero private paths or terms transmitted):

| Source / Repo | License | Updated | Reuse Decision |
| --- | --- | --- | --- |
| [`stablyai/orca`](https://github.com/stablyai/orca) / [`stablyai/orca-plugins`](https://github.com/stablyai/orca-plugins) | MIT / Official index | 2026-12 | Confirmed official Orca plugin/bot layout; zero runtime dependency added. |
| [`apple/sample-food-truck`](https://github.com/apple/sample-food-truck) | MIT | 2026-12 | Reviewed Apple SwiftUI macOS grid/layout patterns; reused existing SwiftUI `Grid`/`LazyVGrid`. |
| [`sindresorhus/Settings`](https://github.com/sindresorhus/Settings) | MIT | 2026-11 | Reviewed native macOS preferences patterns; not adopted to preserve zero external SwiftPM dependencies. |
| [`VictDog/kujira-pet`](https://github.com/VictDog/kujira-pet) | Other | 2026-11 | Surveyed macOS desktop pet hot-swap architecture only; not adopted (license & HEVC video vs. lossless pixel spritesheets). |
| [`groue/GRDB.swift`](https://github.com/groue/GRDB.swift) / [`jberkel/SQLite.swift`](https://github.com/jberkel/SQLite.swift) | MIT | 2026-12 | Evaluated Swift SQLite wrappers for read-only WAL observation; not adopted to preserve `stage-app/Package.swift`'s zero external SwiftPM dependencies, using macOS system SDK `import SQLite3` (`SQLITE_OPEN_READONLY \| SQLITE_OPEN_URI`, `PRAGMA query_only = ON`) directly instead. |
| **In-repo reusable modules** | Project | `60c8298` | Reused directly: `BotRegistry`, `PersistedEntityKey`, `PetTarget`, `StageAction.selectSkin`, `PetAssetLoader`, `SettingsOffscreenRenderer`, `PixelBubbleRenderer`, `StageStateMachine`, `SessionStore`, `WindowTrackerCore.activeOrcaSessionIds`. |

---

## 7. Generic Open-Source Acceptance Matrix & Integration Plan

**Red line**: Never sign off on handshake/HTTP 200 alone. Every scenario below must be verified with public generic fixtures/built-in assets and visual evidence (desensitized when captured on a real host).

### 7.1 Phase-2 Integration Order (in `pet050-preview`)
1. `pet158-data` (`1211347` → `d860b1b` **integrated in order at `912e0bf`**) → `pet158-stage` → `pet158-ui`.
2. Reconcile shared files (`StageContracts.swift`, `StageController.swift`, `SettingsModel.swift`, `SettingsReducer.swift`, `README.md`, `README.zh-CN.md`, root `AGENTS.md`).
3. Run full offline gate (`bash orca-pet-stage/scripts/check.sh`) and isolated multi-scenario pre-flight (`bash orca-pet-stage/scripts/accept-isolated.sh --mode isolated`).
4. Only after all offline & isolated checks pass: create a `0700` timestamped local backup (with SHA-256 manifest of `OrcaPetStage.app`, `bin/`, LaunchAgent plist, `config.json`, `state.json`), run backed-up rollback-safe upgrade, and execute live acceptance.

### 7.2 Primary Generic Open-Source Scenarios (Public Examples & Built-In Assets Only)

| ID | Scenario | Setup (100% Generic) | Required Pass Criteria | Visual / Evidence |
| --- | --- | --- | --- | --- |
| **G1** | Fresh config | Empty `~/.config/orca-pet-stage/` | Starts cleanly with `schemaVersion: 2`, `displayMode: "follow"`, `bubbleStyle: "default"`, zero errors, silent menu-bar launch. | `[ ]` |
| **G2** | Zero private / external artwork | No `model-pets/`, no user packs | Built-in procedural companions render crisply in Settings thumbnails, try-on preview, and desktop stage; no broken icons or `Built-in Pixel` mislabeling. | `[ ]` |
| **G3** | Zero Orca, other coding tools present | Orca absent; 1+ of the 7 tools installed/connected | `Pets` shows only the 7 tool cards (no empty Orca header); single-tool connect, skin pick, try-on, and desktop follow work identically to standalone design. | `[ ]` Light + Dark |
| **G4** | Orca present with **empty Bot roster (0 Bots)** | Orca detected, empty `~/.orca/bots/` | Top Orca section displays clean empty-roster notice without crashing; 7 coding tools remain fully usable below. | `[ ]` |
| **G5** | Arbitrary Bot names & counts (`1` bot, `N` bots) | Synthetic generic bots (e.g., `alpha`, `code-reviewer`, `ops_helper`, `writer-04`) + `group-*` control dir | Dynamically lists exact `N` Bots (excluding `group-*` & dirs without `bot.json`); never-chatted Bots can be pre-skinned independently; `bot.json` `agent`/model fields untouched. | `[ ]` |
| **G6** | Upgrading old config | Legacy v1 config or v2 config lacking `bubbleStyle` and containing bare `botPets["alpha"]` | Migrates safely with `0600` backup; `bubbleStyle` defaults to `.default`; legacy non-harness flat skin key resolves and promotes to `"orca:alpha"` on save without touching harness keys. | `[ ]` |
| **G7** | Optional global bubble style round-trip (`.default` → `.orange` → restart preserve → `.default`) | Clean config; switch `BubbleStyle` in Settings, change skins on both a non-Orca coding tool and a named Orca Bot, restart/reload config, then switch back to `.default` | Clean config starts at `.default`; switching to `.orange` applies across both non-Orca tools and named Bots and persists across restart; changing skins never resets `bubbleStyle`; switching back restores `.default`; `asking`/`failed`/`interaction`/`tts`/`done` stay clearly distinct in Light/Dark; Orca chat & system themes untouched. | `[ ]` Light + Dark |
| **G8** | Try-on Confirm/Cancel & On-Demand Lifecycle | Idle Bot try-on -> Cancel -> try-on -> Confirm; then task (`working`/`asking`/`done`), speech/TTS, and cross-Bot handoff (`POST /interaction`) | Cancel restores prior skin with zero disk write & idle exit; Confirm persists `"orca:<slug>"`; task, speech, and background collaboration summon pets on demand and exit cleanly when idle. | `[ ]` Screenshots |
| **G9** | Security & Lifecycle Smoke | `scripts/smoke.sh` (read-only) + `⌘Q` quit | `smoke.sh` green, `POST /config` returns `403`, zero worktree refs, quit does not respawn (`KeepAlive=false`), rollback backup intact. | `[ ]` Log summary |

### 7.3 Local-Host Supplemental Verification Note (Live Machine Test Only)
During final live verification on the local macOS test host (not encoded into code, tests, or public docs), additionally confirm:
- All locally configured Orca Bots on the maintainer's test machine appear dynamically at the top of `Pets` with real installed pack names (no false `Built-in Pixel` fallback),
- Real Orca activity, cross-Bot background collaboration, speech/TTS, try-on confirm/cancel, `.default`/`.orange` bubble toggle, and idle exit all pass with desensitized screenshots.
