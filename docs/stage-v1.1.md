# Stage v1.1: 31-Row Action Contract, Persona Bubbles, VFX & Settings

This document describes the Stage v1.1 release (`1.1.0`) shipped by `AI Pet Stage` / `OrcaPetStage.app`. It covers the 31-row animation/action policy, real frame-duration timing, optional extended-action fallback, built-in persona bubbles and MCP tooling, the 26 embedded VFX assets, bidirectional cross-bot collaboration choreography, and the new Behavior settings.

## 1. 31-Row State & Action Policy

Stage v1.1 separates the sprite-sheet action contract from ad-hoc activity labels and resolves every visual state through `StageAnimationPolicy` and `StageStateMachine` (`stage-app/Sources/OrcaPetStageCore/InteractionModels.swift`, `StageStateMachine.swift`).

### 1.1 Row Inventory

The primary sheet contract (`PetAssetLoader.native19RowLayout`) defines **19 rows / 113 frames**:

| Row | Key | Frames | Kind |
| --- | --- | --- | --- |
| 0 | `idle` | 6 | Base |
| 1 | `running-right` | 8 | Base locomotion |
| 2 | `running-left` | 8 | Base locomotion |
| 3 | `waving` | 4 | Base |
| 4 | `jumping` | 5 | Base |
| 5 | `failed` | 8 | Base |
| 6 | `waiting` | 6 | Base stationary waiting |
| 7 | `running` | 6 | Base stationary busy pose |
| 8 | `review` | 6 | Base done/review |
| 9 | `thinking` | 4 | Extended (primary sheet) |
| 10 | `reading` | 6 | Extended (primary sheet) |
| 11 | `coding` | 6 | Extended (primary sheet) |
| 12 | `searching` | 6 | Extended (primary sheet) |
| 13 | `compacting` | 6 | Extended (primary sheet) |
| 14 | `asking` | 4 | Extended (primary sheet) |
| 15 | `proud` | 6 | Extended (primary sheet) |
| 16 | `handoff` | 6 | Extended (primary sheet) |
| 17 | `dispatch` | 6 | Extended (primary sheet) |
| 18 | `worker_done` | 6 | Extended (primary sheet) |

A v0.6+ dual-sheet pack may declare up to 12 optional extra rows in `spritesheet_extra.webp` (the reference v0.6 pack uses 54 extra frames): `running_cmd`, `question`, `reply`, `collab`, `walking_right`, `walking_left`, `dozing`, `sleeping`, `transition_work_in`, `transition_work_out`, `transition_sleep_in`, and `transition_wake_up`. Together these form the **31-row / 167-frame** action contract. Every optional extra row is individually resolved through `pet.json`; missing rows degrade to the base pose (see §1.4).

### 1.2 Independent `waiting` and `running` Semantics

- **Waiting-only vs. asking**: A `waiting`/`blocked` event without an explicit asking signal keeps `activity == nil` and selects base animation `.waiting` (Row 6) with no extended key, paired with `StageParticleKind.waiting`. An explicit `asking` state/activity keeps base animation `.waiting` and selects `preferredExtendedKey = "asking"` (Row 14), paired with the asking badge/particle. `StageSecondaryMotionProfile` uses `isWaitingOnly` to distinguish the two.
- **Stationary `running` vs. locomotion**: `running` (Row 7) is a stationary office/busy pose (`isStaticOfficePose == true`); it is never used for horizontal movement. Horizontal displacement above `0.25pt` on a `dt > 0` tick plays `.runningRight` / `.runningLeft` (Rows 1–2) with `isMoving == true`, and walking gait may request optional `walking_right` / `walking_left` rows. Static office poses never override locomotion rows.
- **Tool classification**: `BotActivityKind.classify(toolName:)` strips `:` prefixes, `.` prefixes (for example `functions.exec_command` → `exec_command`), and `__` MCP namespaces before matching. `find`, `codebase_search`, `search_files`, and `code_search` map to `reading`; `codemode` and `batch` map to `running`; `generate_image` maps to `coding`; `question`, `permission`, and `notify_user` map to `asking`.
- **Particles and choreography**: `StageParticleKind` defines 19 cases (16 state/base particles plus `collab_send`, `collab_ready`, `collab_recv`). All 6 `BotInteractionKind` values (`handoff`, `question`, `reply`, `dispatch`, `worker_done`, `collab`) resolve role- and phase-aware cues via `StageInteractionChoreographyCue`.
- **Edge and recovery rules**: Off-screen entry starts more than `120pt` outside the stage (`SlotAllocator.offscreenEntryX`), failed turns are exempt from interaction pose overrides, dozing/sleeping disables strolling, and transition rows (`transition_work_in`, `transition_work_out`, `transition_sleep_in`, `transition_wake_up`) play once with their measured duration.

### 1.3 Skin-Driven Real Frame Durations

Frame timing comes from the selected skin instead of a fixed global FPS:

- `pet.json` animation entries may provide `frameDurationsMs` per frame (`PetAnimationSpec.frameDurationsMs`). Each value is clamped to `0.02s...10.0s`; missing or non-positive entries fall back to `1 / clamp(fps, 1...60)`.
- `LoadedPetPack.durationsByAnimation` and `extendedDurationsByAnimation` feed `StageStateMachine.frameDurationsProvider` and `setExtendedFrameDurationsProvider`.
- One-shot transition rows use the summed duration of their real frames (`transitionDurationSec`, clamped to `0.12s...3.0s`), and click hop/wave reactions use the real `.jumping` / `.waving` frame sums (clamped to `0.20s...2.0s`).
- `AnimationActivity` scales non-moving frame durations through `frameDurationScale`; actual locomotion keeps `1.0×` so movement stays crisp. Looping and non-looping rows are controlled by `loop` in `pet.json`.

### 1.4 Optional Extended Action Fallback

Extended animation rows are optional for custom and user packs. Resolution order is: exact extended key → matching locomotion alias → `collab` → `handoff` → base alias → base animation:

| Requested | Fallback |
| --- | --- |
| `running_cmd` | `running` (Row 7) |
| `question` | `waiting` (Row 6) |
| `reply` | `waving` (Row 3) |
| `collab` | `handoff`, otherwise `waving` |
| `transition_*` | built-in transition pulse windows (`0.36s` / `0.60s` / `0.90s` / `0.47s`) |

Missing optional rows never block loading or hide a pet. Preinstalled and `model-pets` packs still enforce the 19-row primary contract and lossless WebP/security checks documented in [`docs/pets.md`](./pets.md).

## 2. Built-In Persona Bubbles, `stage_say` MCP & Decoupled TTS

### 2.1 `StageHelper say` and `notify-stage.sh --say`

```bash
# Built-in helper (default target: deepseek-harness)
~/.local/share/orca-pet-stage/bin/StageHelper say --text '收到，这就去处理。' \
  --bot my-bot --session sess-01 --turn turn-03 --tool write_file

# Thin wrapper at the same stable path
~/.local/share/orca-pet-stage/bin/notify-stage.sh --say '收到，这就去处理。'
```

- `StageHelper say --text '<line>' [--bot <id>] [--session <id>] [--turn <id>] [--tool <name>] [--quiet]` posts a v2 `POST /event` with `bubble_source: "agent_say"` and a sanitized `summary`.
- The default target is `deepseek-harness`; override it with `--bot` or `ORCA_PET_STAGE_BOT`. Any non-harness value is treated as an Orca named Bot slug (`orca:<slug>`). Session resolution order is `ORCA_PET_STAGE_SESSION_ID` → `ORCA_AGENT_SESSION_ID` → `ORCA_SESSION_ID`.
- Persona lines pass through `BubbleLineSanitizer` with a 48-character cap (other summary sources keep 40). Secrets, absolute paths, markdown, code blocks, and control/bidi characters are stripped or rejected so only one short natural line is displayed.

### 2.2 Zero-Dependency Stdio MCP Tool `stage_say`

`StageHelper mcp` runs a newline-delimited JSON-RPC 2.0 server over stdin/stdout with no external runtime or package dependency:

- Methods: `initialize`, `tools/list`, `tools/call`.
- Tool: `stage_say` with `{ "text": string, "bot_id"?: string }`.
- Delivery reuses the same loopback `/event` path as `StageHelper say` (`AgentSay.swift`), so tokens, ports, and privacy rules stay identical.

Example client entry (stdio transport):

```json
{
  "mcpServers": {
    "ai-pet-stage": {
      "command": "~/.local/share/orca-pet-stage/bin/StageHelper",
      "args": ["mcp"]
    }
  }
}
```

### 2.3 TTS as an Optional Extension

TTS is fully optional and decoupled from stage personas:

- Built-in bubbles work with `Voice: Off`; no speech synthesis or extra plugin is required.
- Enabling System/Custom TTS never stacks a duplicate bubble over an `agent_say` persona and never hijacks a bubble that is suspended while a turn is `working`.
- Asking protection still wins: live TTS during an active `asking` state is suppressed and cannot clear the asking bubble.

### 2.4 Completion (`done`) Starts Dwell and Exit Timing

- While the turn is `working`, the persona bubble stays pinned and its countdown is suspended (bounded by a 120-second safety watchdog).
- A `done`/`failed` event never overwrites the persona line. Arrival of `done` starts the settle countdown, which dwells for `max(bubbleDurationSec, 8s)` before the bubble disappears; post-task linger then follows the configured linger policy.
- When no active session exists, the event creates a short-lived standalone working session that auto-releases after 8 seconds without requiring a `done` event.

## 3. Embedded VFX Assets & Bidirectional Cross-Bot Collaboration

### 3.1 26 Original Embedded Stage VFX Assets

`StardewVFXAssetKey` catalogs **26** original transparent PNGs shipped both as SwiftPM resources (`stage-app/Sources/OrcaPetStageCore/Resources/VFX/`) and as binary-embedded payloads (`StardewVFXEmbeddedAssets.swift`). Tests assert SHA-256 byte-for-byte parity between disk and embedded copies, real alpha transparency, no chroma-key residual, and dimensions of `96×96` (default) or `128×128` (`collab_letter`, `collab_scroll`, `fx_impact_burst_1/2`).

| Group | Assets |
| --- | --- |
| Emote bubbles | `emote_asking`, `emote_thinking_1`, `emote_thinking_2`, `emote_waiting_1`, `emote_waiting_2`, `emote_error` |
| Collaboration hero items | `collab_letter` (wax-sealed letter), `collab_scroll` (ribbon scroll), `collab_reply_seal` (emerald reply seal), `collab_medal` (golden guild medal) |
| Highlights & sleep | `highlight_proud`, `highlight_done`, `sleep_zzz`, `sleep_doze` |
| Locomotion dust, bursts & motes | `dust_walk_1`, `dust_dash_1`, `dust_dash_2`, `fx_impact_burst_1`, `fx_impact_burst_2`, `fx_star_mote` |
| Daily work props | `work_coding`, `work_reading`, `work_busy`, `work_terminal`, `work_scan`, `work_compact` |

- All 19 `StageParticleKind` cases map to one or more of these assets through `StardewVFXAssetKey.frames(for:)`.
- `StardewVFXAssetStore` loads assets without calling `Bundle.module` (avoiding SwiftPM traps), searching extra directories, app-bundle `VFX` paths, and finally the embedded payload. `StardewVFXLayoutPlanner` clamps every layer inside view bounds, keeps faces and `×N` / activity badges clear, flips symmetric emote tails toward the pet, keeps the asymmetric `?` emote upright, and aligns walk/dash dust behind the moving heel.
- Stage Effects are global (`pixelParticlesEnabled`, default `true`), automatically disabled under macOS Reduce Motion, and paused while Animation Activity is Off (Static).

### 3.2 Bidirectional Cross-Bot Choreography

`POST /interaction` and `notify-stage.sh --handoff` preserve `orca:<slug>` endpoints end-to-end. Both participants play role-aware two-phase poses while the link overlay animates the parcel:

| Interaction kind | Hero asset | Sender cue | Receiver cue |
| --- | --- | --- | --- |
| `handoff` | `collab_letter` | `handoff` extended pose, launch burst `0.04–0.30` | ready wave until arrival, then `reply` |
| `dispatch` | `collab_scroll` | `dispatch` extended pose | ready wave until arrival, then `reply` |
| `question` | `emote_asking` | `question` (waiting base fallback) | ready wave, then `reply` |
| `reply` | `collab_reply_seal` | `reply` wave | ready wave, then `reply` |
| `worker_done` | `collab_medal` + orbiting `fx_star_mote` | `worker_done` (review base fallback) | ready wave, then `reply` |
| `collab` | `fx_star_mote` | `collab` (falls back to `handoff`, then `waving`) | `collab` with same fallback |

- **Two-phase flight**: `StardewInteractionTiming.arrivalProgress = 0.68`. A parcel launches at `0.06`, flies along the arc until `0.68`, fades out by `0.78`, and hits the receiver at the 68% threshold.
- **68% arrival dual-stage starburst**: the receiver impact blooms from `0.64` to `0.96`, switching `fx_impact_burst_1` → `fx_impact_burst_2` at the burst midpoint while the receiver transitions from the ready wave into the `reply` pose (row 29 when present, `waving` otherwise).
- **Protection and fallback**: asking states are never overridden, failed turns are exempt, and legacy packs without extended rows fall back to `waving` / `review` / `waiting` base rows. All effects respect Reduce Motion and Animation Activity cadence scaling.

## 4. Behavior Settings: Stage Effects & Animation Activity

The Behavior tab now contains six rows: Appear, Alerts, Voice, Animation Activity, Stage Effects, and Launch at login.

### 4.1 Stage Effects / 舞台特效

- Bilingual label: `Stage Effects` / `舞台特效`.
- Persisted as `pixelParticlesEnabled` (default `true`).
- Caption: “Show Stardew-style state emotes, work props, and collaboration bursts (auto-disabled under Reduce Motion).” / 「启用星露谷风格状态气泡、工作道具与协作星光特效（系统减弱动态效果时自动停用）。」
- When Animation Activity is Off (Static), the toggle is shown off and disabled with the paused caption; switching back to Low/Medium/High restores the previously saved toggle state without rewriting it.

### 4.2 Animation Activity / 动画活跃度

- Bilingual label: `Animation Activity` / `动画活跃度`.
- Persisted as `animationActivity` with default `medium`. Accepted values: `off` (aliases `static`, `none`, `disabled`, `0`), `low` (aliases `calm`, `quiet`, `minimal`, `1`), `medium` (aliases `normal`, `default`, `standard`, `balanced`, `2`), `high` (aliases `lively`, `active`, `full`, `3`).
- Bilingual options: `Off (Static)` / 「关闭静止」, `Low` / 「低」, `Medium` / 「中」, `High` / 「高」.
- Tiers:
  - **Off (Static)**: pets freeze in place with no roaming, hopping, frame animation, or stage effects (`strollPauseMultiplier = ∞`, `motionAmplitudeScale = 0`, `cadenceScale = 0`, `frameDurationScale` frozen).
  - **Low**: `1.85×` stroll pause, `0.50` micro-motion amplitude, `0.55` VFX cadence.
  - **Medium (default)**: `1.25×` stroll pause, `0.72` micro-motion amplitude, `0.75` VFX cadence.
  - **High**: `0.85×` stroll pause, `1.0` micro-motion amplitude, `1.0` VFX cadence.

## 5. Verification

```bash
# Swift unit tests, including VFX integrity, 31-row policy, and persona timing suites
cd stage-app && swift test

# Offline gate: Swift tests, release builds, script suites, plugin checks, gitleaks, privacy hygiene
./scripts/check.sh

# README/docs consistency gate (registry counts, links, forbidden strings)
bash ./scripts/test-docs.sh
```

Related references: [`docs/pets.md`](./pets.md) for the 31-row skin manifest, [`docs/adapters.md`](./adapters.md) for `StageHelper` and MCP, [`docs/events.md`](./events.md) for `bubble_source` and settle rules, [`docs/settings.md`](./settings.md) for the Settings window, and [`docs/config.md`](./config.md) for config fields.
