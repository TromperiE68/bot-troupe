# Changelog

All notable changes to AI Pet Stage are documented in this file. The project follows semantic versioning for its app, helper, hook wrapper, and Orca bridge plugin.

## [1.1.0] - 2026-12-21

### Added

- **Stage v1.1 31-row action contract** for skins: 19 primary rows (113 frames) plus up to 12 optional dual-sheet rows in `spritesheet_extra.webp` (31 rows / 167 frames when fully populated), with per-frame `frameDurationsMs` driving real animation timing and anchored transitions.
- **Independent `waiting` and `running` semantics**: waiting-only sessions stay on Row 6 with the dedicated waiting particle, explicit asking uses Row 14, stationary `running` uses Row 7, and horizontal walking/running remains isolated on Rows 1–2. Tool-name classification strips dot/colon/`__` namespaces and maps script/batch execution to `running`.
- **Built-in persona bubble stack** (no TTS required): `StageHelper say`, `notify-stage.sh --say`, and the zero-dependency stdio MCP server `StageHelper mcp` exposing the `stage_say` tool. Persona bubbles are tagged `bubble_source: "agent_say"`, stay pinned while a turn is `working`, and start their dwell countdown only when `done`/`failed` arrives (`max(bubbleDurationSec, 8s)`).
- **26 original embedded transparent VFX assets** in a 16-bit Stardew-style pixel-art family: emote bubbles (`emote_*`), cross-bot collaboration hero items (`collab_letter`, `collab_scroll`, `collab_reply_seal`, `collab_medal`), highlights/sleep (`highlight_*`, `sleep_*`), locomotion dust, impact bursts and star motes (`dust_*`, `fx_impact_burst_*`, `fx_star_mote`), and daily work props (`work_*`). All 19 `StageParticleKind` cases map to these assets, with SHA-256 parity between bundled PNGs and binary-embedded payloads.
- **Bidirectional cross-bot collaboration choreography**: wax-sealed letter handoff, ribbon scroll dispatch, emerald reply seal, golden guild medal for `worker_done`, sender launch burst, parcel flight, 68% arrival impact with dual-stage `fx_impact_burst_1` → `fx_impact_burst_2` expansion, and receiver `reply` acknowledgement pose with legacy fallback.
- **Behavior settings additions** with bilingual labels: **Stage Effects / 舞台特效** (`pixelParticlesEnabled`, default `true`, automatically paused under Reduce Motion or Animation Activity Off/Static) and **Animation Activity / 动画活跃度** (`off` static, `low`, `medium` default, `high`; scales walk cadence, micro-motion amplitude, and animation/VFX cadence).
- **Open-source documentation** for Stage v1.1 in [`docs/stage-v1.1.md`](docs/stage-v1.1.md), plus expanded `docs/settings.md`, `docs/pets.md`, `docs/adapters.md`, `docs/events.md`, and `docs/config.md` coverage.

### Changed

- TTS is an optional extension fully decoupled from built-in stage personas: persona bubbles remain visible without speech, and live TTS never stacks a duplicate subtitle or hijacks a suspended `agent_say` bubble.
- `done`/`failed` events no longer overwrite a pinned persona line; the settle countdown and post-task exit timing begin at that completion arrival.
- Persona bubble text uses `BubbleLineSanitizer` with a 48-character cap (other summary sources keep 40 characters) and strips secrets, paths, markdown, code blocks, and control/bidi characters.
- Release metadata, plugin manifest, installer/packager defaults, and health diagnostics are unified at `1.1.0` (build `7`).
- Orca `orca:` namespaced handoff endpoints are preserved end-to-end (never rewritten to flat `orca-*` keys), and `StageHelper say` works without an explicit `--connection-id` when the harness already has an active generation.

### Fixed

- Dust and emote tails now align with the actual movement/facing direction across all activity-badge and session-badge combinations.
- A failed turn is exempt from cross-bot interaction pose overrides, and receiver `reply` acknowledgement no longer upgrades a protected `asking` state.
- Animation Activity Off (Static) freezes pets in place and pauses all stage effects without mutating the saved Stage Effects toggle.

## [1.0.0] - 2026-12-21

### Added

- Formal 1.0.0 release of the standalone macOS pixel pet stage with a 3-tab native Settings window, Behavior controls, reversible managed pet-pack Trash removal, collapsible pack lists, and Orca worker attribution.
- Bilingual README, community issue/PR templates, and GitHub Actions CI.

## [0.5.0] - 2026-12-20

### Added

- Standalone menu-bar app, multi-session aggregation with `×N` badges, 7 first-class AI tool integrations, and a slim optional Orca bridge plugin.

## [0.4.0] - 2026-12-19

### Added

- Fine-grained activity states, multi-tool hook installer, desktop polish, and cross-bot handoff events.

## [0.3.0] - 2026-12-19

### Added

- Security hardening, smart edge behavior, dark bubble palette, 60 fps motion polish, and onboarding guidance.

## [0.2.0] - 2026-12-17

### Added

- Per-pet panels, drag interaction, click reactions, and bubble watchdog.

## [0.1.0] - 2026-12-16

### Added

- Initial open-source release of AI Pet Stage.
