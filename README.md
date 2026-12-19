# Orca Pet Stage

[English](./README.md) | [简体中文](./README.zh-CN.md)

Native macOS interactive 16-bit pixel desktop pets (`OrcaPetStage`) + Orca v2 bridge plugin (`local.orca-pet-stage`).

- **Zero Accessibility & Zero Screen Recording permissions required** — uses lightweight native `NSPanel` overlays and standard window metadata; never captures your screen or steals keyboard focus.
- **Zero hardcoded character lists & zero required external assets** — ships built-in CoreGraphics 16-bit pixel companions while automatically discovering `~/.orca/bots/*/bot.json` bots and `.codex-pet` sprite packs.
- **Smart Edge Docking (Never Blocks Your Chat Input)** — docks to bottom-right on wide windows (`>= 1280pt`), bottom-left on medium windows (`760–1279pt`), or above the composer on narrow windows.

> **Demo / Showcase Slots**:
> - _[Screenshot / GIF: Wide-screen bottom-right edge docking + dark-mode retro speech bubbles]_
> - _[Video: Walkthrough — install, drag-to-pin, tool activities, and voice sync]_

## Quick Start

**Requirements**: macOS 13+ (Apple Silicon / Intel), Orca desktop app (`>= 1.4.300`), Xcode Command Line Tools (`swift` 5.9+ to build; Swift 6 / Xcode 16+ for `swift test`).

```bash
git clone https://github.com/TromperiE68/orca-pet-stage.git
cd orca-pet-stage

# 1. Build & install OrcaPetStage.app + LaunchAgent + Orca plugin
./scripts/install.sh

# 2. Verify health, auth guard, /state fields, privileged keys, and plugin provenance
./scripts/smoke.sh
```

**3-Step Check inside Orca**:
1. Open **Pet Stage** in Orca's right sidebar and confirm the status shows **Running / 运行中**.
2. Click **Demo / 演示** to summon 3 pixel pets into the safe edge tray.
3. **Click** a pet to interact, **drag** to pin (`Esc` cancels) or snap to the left/right screen edge for half-body peek, or **Right-Click / `Ctrl+Click`** for the menu.

## Highlights

- **Per-Pet Independent Transparent `NSPanel`**:
  - `.borderless` + `.nonactivatingPanel` windows with tight core-torso hit testing (`60% × 84%`) so transparent padding never swallows clicks.
  - Retro 16-bit pixel speech clouds render in independent click-through panels strictly above sprites, with **Dark/Light adaptation**, **top-of-screen flip**, **multi-bubble anti-collision**, and **150ms spring pop-in**.
- **8 Fine-Grained Activities & Big-Task Crown**:
  - `thinking`, `reading`, `coding`, `running_cmd`, `searching`, `compacting`, `asking` (amber highlight, stays bright without fading until resolved), and `proud` (celebration crown for ~5s after a successful turn with `>= 8` tool calls).
  - Tool-call counters are tracked per `(host, session)` inside a `0700` temp directory (`$TMPDIR/orca-pet-stage-turns` or `~/.local/share/orca-pet-stage/turns`), deduplicated by call ID, and reset on new turn, failure, interrupt, or stop.
- **Cross-Bot Interactions & `POST /interaction`**:
  - `POST /interaction` (alias `POST /handoff`) renders pixel dashed links and flying icons between active bots for `handoff`, `question`, `reply`, `dispatch`, `worker_done`, and `collab`.
  - Send from any script with `./scripts/notify-stage.sh --handoff <fromBot> <toBot> [kind] [summary]` (summary truncated to `<= 80` chars, control chars stripped).
- **Desktop Polish**:
  - **`⌥ Option` Hover Passthrough** (`optionPassthroughEnabled`): hold `Option` while hovering a pet to temporarily turn it translucent and click straight through to the app underneath.
  - **Edge Peek** (`edgePeekEnabled`): drag to the left or right outer screen edge (shared multi-monitor seams ignored) to tuck half-body aside and peek out on hover.
  - **Fullscreen Hide** (`hideInFullscreen`): hides automatically over fullscreen video/slides while staying visible over allowlisted AI host windows.
  - **Native Procedural Alert Sounds** (`askingSoundEnabled` default `true`, `doneSoundEnabled` default `false`): 44.1kHz 16-bit mono PCM synthesized in memory (`NSSound(data:)`) with zero bundled audio files; `done` stays off by default so it never competes with TTS.
  - Honors macOS **Reduce Motion** and **Low Power Mode**; idles at ~9Hz and sleeps at **0% render CPU** when hidden.
- **Hardened Local HTTP Security (`127.0.0.1:19882`)**:
  - Loopback-only binding, strict `Host` / `Origin` / `Sec-Fetch-Site` validation, `Content-Type: application/json`, 256KB body cap, 5s idle timeout, 32 max connections, and a 32-byte random Bearer token at `~/.local/share/orca-pet-stage/auth.token` (`0600`).
  - Privileged fields (`ttsStatusUrl`, `ttsSpeakUrl`, `ttsSpeakCommand`, `petsDirs`, `allowNonLoopbackTts`, `customHostApps`, `crosspetBridgeEnabled`, `crosspetStateDir`, and filesystem paths in `botPets`) can **only** be set in local `~/.config/orca-pet-stage/config.json` or env vars—HTTP `POST /config` returns `403 forbidden_config_fields`.
  - `GET /health` omits plaintext config; `GET /state` redacts the local home path, omits historical transcripts, and exposes `active_interactions`, `fullscreen_hidden`, and `option_passthrough`.

## One-Click Tool Integration (7 AI Tools)

Use `scripts/integrate-tools.py` (pure Python 3 standard library, zero dependencies) to safely attach or remove `orca-pet-stage` hooks:

```bash
# Detect installed tools and hook status (supports --json)
python3 ./scripts/integrate-tools.py status

# Preview edits without touching files
python3 ./scripts/integrate-tools.py install all --dry-run

# Install hooks (creates .bak.<timestamp> preserving original file mode; idempotent)
python3 ./scripts/integrate-tools.py install all
python3 ./scripts/integrate-tools.py install claude

# Remove only orca-pet-stage entries, keeping all other user config intact
python3 ./scripts/integrate-tools.py uninstall all
```

| Tool | Config Path | Hook Events & Notes |
| --- | --- | --- |
| `claude` | `~/.claude/settings.json` | `PreToolUse`, `PostToolUse`, `Stop`, `StopFailure`, `PreCompact`, `Notification` (timeout `5s`). |
| `codex` | `~/.codex/hooks.json` | `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Stop`, `Interrupt`. Run `/hooks` in Codex to trust new hooks. Legacy top-level `notify` (`--codex-notify '<json>'`) also stays compatible. |
| `antigravity` | `~/.gemini/config/hooks.json` | Writes only under top-level key `"orca-pet-stage"`. Registers `PreInvocation`, `PostToolUse`, `Stop` (no `PreToolUse`); always prints `{}` and fails open. |
| `cursor` | `~/.cursor/hooks.json` | `version: 1`, `failClosed: false`, timeout `2s`. Events: `beforeSubmitPrompt` (prints `{"continue": true}`), `postToolUse`, `postToolUseFailure`, `preCompact`, `stop`. |
| `gemini` | `~/.gemini/settings.json` | `BeforeAgent`, `BeforeTool`, `AfterTool`, `AfterAgent`, `PreCompress`, `Notification` (timeout `5000ms`); outputs `{}`. |
| `dsh` | `~/.dsh/hooks.json` | Skipped by `install all` unless `~/.dsh` exists; works with DSH hook bridge plugins (e.g. `@deepseek-ai/dsh-hooks-codex`). |
| `opencode` | `~/.config/opencode/plugins/orca-pet-stage.js` | Non-blocking ESM forwarding plugin for session/tool/permission events; removed cleanly by `uninstall opencode`. |

### Direct CLI (`scripts/notify-stage.sh`)

```bash
# Generic status with activity, tool metadata, and host app
./scripts/notify-stage.sh --bot my-agent --state working --activity coding --tool edit_file --tool-count 3 --host-app orca

# Big-task completion (sets activity=proud)
./scripts/notify-stage.sh --bot my-agent --state done --big-task --message "All checks green"

# Standalone bubble or cross-bot handoff
./scripts/notify-stage.sh --bot my-agent --bubble "Ready for review" --duration 6
./scripts/notify-stage.sh --handoff agent-a agent-b handoff "Pass baseline checks"
```

All hook calls read `~/.local/share/orca-pet-stage/auth.token` over `127.0.0.1:19882` (Bearer header via fd, never exposed in `argv`), enforce bounded stdin reads so unclosed host pipes never hang, and use short curl timeouts (`--connect-timeout 0.5 --max-time 1.2`).

## Local Configuration (`~/.config/orca-pet-stage/config.json`)

All fields are optional. Click **Refresh / 刷新** in the sidebar (`POST /reload`) after editing local `config.json`.

```json
{
  "enabled": true,
  "hostMode": "hosts",
  "customHostApps": [],
  "language": "auto",
  "spriteScale": 1.0,
  "bubbleDurationSec": 7.0,
  "dockEdge": "auto",
  "bottomSafeInset": 156.0,
  "roamRadiusPt": 75.0,
  "showDiscoveredBots": false,
  "appearanceScope": "all",
  "engagedWindowSec": 600,
  "maxConcurrentPets": 3,
  "edgePeekEnabled": true,
  "hideInFullscreen": true,
  "optionPassthroughEnabled": true,
  "askingSoundEnabled": true,
  "doneSoundEnabled": false,
  "interactionEffectsEnabled": true,
  "crosspetBridgeEnabled": false,
  "crosspetStateDir": "/tmp/crosspet",
  "ttsStatusUrl": null,
  "ttsSpeakUrl": null,
  "ttsSpeakCommand": null,
  "allowNonLoopbackTts": false,
  "ttsSpeakEnabled": true,
  "ttsSpeakEmotion": "neutral",
  "clickCooldownSec": 3.5,
  "clickPhrases": null,
  "botClickPhrases": {}
}
```

### Safe HTTP Keys (v0.4.0 Additions)

| Field (`camelCase` / `snake_case`) | Default | Notes |
| --- | --- | --- |
| `edgePeekEnabled` / `edge_peek_enabled` | `true` | Snap to left/right outer screen edges and peek out on hover. |
| `hideInFullscreen` / `hide_in_fullscreen` | `true` | Auto-hide over fullscreen non-agent apps (AI hosts stay exempted). |
| `optionPassthroughEnabled` / `option_passthrough_enabled` | `true` | Hold `⌥ Option` over a pet to temporarily click through. |
| `askingSoundEnabled` / `asking_sound_enabled` | `true` | Play native alert chime when a bot enters `asking`. |
| `doneSoundEnabled` / `done_sound_enabled` | `false` | Play soft two-note chime on completion (off by default to avoid clashing with TTS). |
| `interactionEffectsEnabled` / `interaction_effects_enabled` | `true` | Show dashed link and icon animations for cross-bot interactions. |

### Privileged Local-Only Keys (Rejected on HTTP `POST /config` with `403`)

| Field | Default | Notes |
| --- | --- | --- |
| `customHostApps` | `[]` | Extra desktop bundle IDs or app names for `hostMode: "hosts"`. |
| `crosspetBridgeEnabled` / `crosspet_bridge_enabled` | `false` | Optional read-only bridge watching CrossPet `*-state.json` files. |
| `crosspetStateDir` / `crosspet_state_dir` | `"/tmp/crosspet"` | Symlink-rejected directory; caps file size (`<= 65536B`), mtime (`<= 600s`), and timestamp skew (`<= 30s`). |
| `ttsStatusUrl` / `ttsSpeakUrl` / `ttsSpeakCommand` / `allowNonLoopbackTts` / `petsDirs` | `null` | Loopback-only by default (redirects disabled); `ttsSpeakCommand` runs directly via `Process`, never via shell. |

## Multi-Host Desktop Agents & Standalone Docking

| `hostMode` | Behavior |
| --- | --- |
| `"hosts"` (default) | Tracks the frontmost matched desktop agent window and hides on unrelated apps. |
| `"orca"` | Tracks Orca (`com.stablyai.orca`) only. |
| `"standalone"` | Docks inside the active screen's `visibleFrame` with no Orca window required; sleeps at 0% render CPU when idle/hidden. |

Built-in presets: Orca (`com.stablyai.orca`), Codex (`com.openai.codex`), Claude Desktop (`com.anthropic.claudefordesktop`), DeepSeek Harness (`com.deepseek.dsh`). External events (anything without `"source": "orca"`) are isolated from Orca's 10-second `sync` reconciliation and expire automatically after a 20-minute TTL unless refreshed or cleared by `done` / `failed` / `idle`.

## Optional Voice Setup: GPT-SoVITS & Fish Audio

Pets run silently by default. For quick testing without extra services, set `"ttsSpeakCommand": "/usr/bin/say {text}"`.

- **Local self-hosted — [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS)**: point `ttsStatusUrl` (`http://127.0.0.1:18080/status`) and `ttsSpeakUrl` (`http://127.0.0.1:18080/enqueue`) at your local queue for chunk-by-chunk voice/bubble sync.
- **Cloud hosted — [Fish Audio](https://fish.audio/)**: run a small local script reading `FISH_API_KEY`, `ORCA_PET_BOT`, and `ORCA_PET_TEXT`, streaming via `https://api.fish.audio/v1/tts` into `afplay`, and set `"ttsSpeakCommand": "/usr/bin/python3 ~/.config/orca-pet-stage/fish_say.py"`. Keep API keys outside version control and respect voice licensing terms.

## Architecture & Common Commands

- **`stage-app/`** (Swift Package, macOS 13+, zero third-party dependencies): core state machine, window tracking, CrossPet read-only bridge parser, `NSPanel` sprites/bubbles, `InteractionOverlayPanel`, `ActivityBadgeRenderer`, `AlertSoundPlayer`, and hardened `LocalHTTPServer`.
- **`plugin/`** (Orca v2 `trusted-worker` plugin `local.orca-pet-stage`): token-authenticated bridge and minimalist right-sidebar controls.

```bash
# Offline app + plugin verification (Swift tests, release build, plugin validate/test/check/tsc)
./scripts/check.sh

# Offline CLI & 7-tool installer test suite (temp fake HOME + mock HTTP server)
bash ./scripts/test-tools.sh

# Build & install locally
./scripts/install.sh

# Read-only runtime & security smoke check
./scripts/smoke.sh

# Uninstall (preserves state.json; pass --purge to remove everything)
./scripts/uninstall.sh
```

## License & Acknowledgments

Licensed under the [MIT License](./LICENSE). Independent community project for [Orca](https://github.com/stablyai/orca); not affiliated with or bundled in the upstream Orca repository.

Architecture ideas for fine-grained tool activities, cross-tool hook integration, and procedural PCM alert waveform parameters draw inspiration from the MIT-licensed open-source project [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet). This repository contains **zero** CrossPet sprite or art assets.
