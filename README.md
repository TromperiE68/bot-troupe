# Orca Pet Stage

English | [简体中文](./README.zh-CN.md)

**Native macOS 16-bit interactive pixel desktop pets for [Orca](https://github.com/stablyai/orca)** — built with pure AppKit/Swift (zero third-party runtime dependencies) and an Orca v2 bridge plugin (`local.orca-pet-stage`).

- **Zero Accessibility · Zero Screen Recording · 100% Local**: Renders in tight non-activating `NSPanel` overlays over standard window metadata. Never captures your screen, never steals keyboard focus, and makes zero outbound network calls by default.
- **Smart Edge Docking (Never Blocks Your Composer)**: `dockEdge: "auto"` automatically parks pets in the bottom-right margin tray on wide windows (`>= 1280pt`), bottom-left sidebar footer on medium windows (`760–1279pt`), or elevated above the input box on narrow windows.
- **Zero External Assets Required**: Ships with built-in CoreGraphics 16-bit pixel companions (4 distinct headgears + retro color palette) and auto-discovers any `.codex-pet` packs you import into Orca or drop into `~/.config/orca-pet-stage/pets`.

> **Showcase Slots (Bilibili / Demo)**
> - _[Screenshot / GIF: Wide-screen bottom-right edge docking + dark-mode anti-collision speech bubbles]_
> - _[Bilibili Video Walkthrough: 3-minute install, drag-to-pin, and voice sync showcase]_

> **Independent Community Project**: Third-party open-source companion overlay and plugin built for the [Orca](https://github.com/stablyai/orca) desktop app. Not affiliated with or bundled in the upstream Orca repository.

---

## Quick Start & 3-Step Premiere Verification

### Requirements

- **macOS 13 (Ventura) or later** (Apple Silicon & Intel)
- **Xcode Command Line Tools** (`xcode-select --install`) — **Swift 5.9+** to build & install; **Swift 6 / Xcode 16+** to run the Swift Testing unit test suite (`swift test`)
- **[Orca](https://github.com/stablyai/orca) >= 1.4.300** (with `orca` CLI on `PATH`)

### Install

```bash
git clone https://github.com/TromperiE68/orca-pet-stage.git
cd orca-pet-stage
./scripts/install.sh
```

`install.sh` builds `OrcaPetStage` in release mode, packages `~/.local/share/orca-pet-stage/OrcaPetStage.app`, starts LaunchAgent `com.local.orca-pet-stage` on `127.0.0.1:19882`, and installs/enables Orca plugin `local.orca-pet-stage`.

### 3-Step Verification Inside Orca

1. **Open the panel**: Click **Pet Stage** in Orca's right sidebar and confirm the badge reads **Online / 已连接**.
2. **Trigger the premiere demo**: Click **Demo / 演示** to summon 3 distinct pixel pets cleanly into the safe edge tray with zero overlap over your chat input.
3. **Interact directly**: **Left-click** a pet for a hop & bubble, **drag** it anywhere to pin (press `Esc` to cancel), or **Right-Click / `Ctrl+Click`** for the minimal menu.

```bash
# Offline test suite (Swift tests, release build, plugin validation/tests/render checks)
./scripts/check.sh

# Read-only live health, auth guard, and memory check
./scripts/smoke.sh

# Uninstall (keeps config.json & state.json; pass --purge to remove everything)
./scripts/uninstall.sh
```

---

## What's New & Core Highlights (v0.3.0)

- **Smart Edge Docking & Relative-to-Orca Anchors**:
  - `dockEdge` supports `auto` (default), `bottom-left`, `bottom-right`, and `above-composer`.
  - Dragged pets stay pinned relative to Orca's window—moving, resizing, or replugging an external display keeps them right where you placed them, complete with velocity-damped sway and 0.18s landing squash-and-stretch.
  - Tight core-torso hit testing (`60% × 84%`) ensures transparent sprite padding never swallows clicks.
- **Dark-Mode Anti-Collision 16-Bit Speech Bubbles**:
  - Independent click-through bubble panels automatically adapt to macOS Dark/Light mode, flip downward near the top screen edge, avoid colliding with neighboring bubbles, and pop in with a 150ms spring curve.
  - Hard TTL watchdog (`14s` max), streaming-only post-play hold, and multi-chunk `chunk_index` tracking keep long voice replies cleanly synchronized without frozen bubbles.
- **60fps Fluid Motion & Zero-Idle Power Budget**:
  - Runs at 60fps during active movement/dragging, steps down to ~9Hz while standing still, sleeps at **0% render CPU** when hidden or idle, and automatically honors macOS **Reduce Motion** and **Low Power Mode**.
- **Noise-Free On-Demand Appearance, True Refresh & Per-Pet Show**:
  - Default `appearanceScope: "engaged"` only summons bots you are actively focusing or interacted with recently (`engagedWindowSec`, default `600s`), never evicting active `working`/`waiting` bots and filtering replayed startup noise.
  - Sidebar **Refresh / 刷新** performs a true `POST /reload` (hot-reloading local `config.json`, bots, and `.codex-pet` packs).
  - Hidden pets can be restored individually (`Show / 显示`) without resetting other pins, and `Reset Positions` clears drag anchors without silently unhiding hidden pets.
  - Trackpad-friendly **`Ctrl+Click`** opens the same minimal zh/en menu as Right-Click (`Free Roam`, `Hide`, `Reset Positions`, `Close`).
- **Hardened Local HTTP Security & Privacy Demo Mode**:
  - Binds strictly to IPv4 loopback (`127.0.0.1:19882`) with `Host` / `Origin` / `Sec-Fetch-Site` anti-DNS-rebinding & CSRF checks, `Content-Type: application/json`, 256KB body cap, and a 32-byte random Bearer token at `~/.local/share/orca-pet-stage/auth.token` (`0600`).
  - Privileged settings (`ttsStatusUrl`, `ttsSpeakUrl`, `ttsSpeakCommand`, `petsDirs`, `allowNonLoopbackTts`, and arbitrary filesystem paths in `botPets`) can **only** be edited in local `~/.config/orca-pet-stage/config.json` or environment variables—never over HTTP `POST /config`.
  - `GET /health` omits plaintext config; `GET /state` redacts local user home paths and never dumps historical private chat transcripts.
  - Toggle **Privacy Demo Mode (`privacyDemoMode`)** in the sidebar to fold private bubble previews during live streams or screen recordings.

---

## Architecture (Decoupled Stage + Lightweight Harness Adapter)

Orca Pet Stage separates a **native macOS transparent stage engine** (`OrcaPetStage.app` + local loopback HTTP server) from a **thin event adapter** (currently the `local.orca-pet-stage` Orca v2 plugin). Because the stage only consumes normalized JSON events (`/event`, `/bubble`, `/config`), it focuses deeply on Orca today while staying cleanly extensible to other agent harnesses such as Claude Code in the future.

```mermaid
flowchart LR
    Adapter["Harness Adapter<br/>(Orca v2 Plugin: local.orca-pet-stage)"] -->|"Bearer token · POST /event, /config, /reload"| HTTP["LocalHTTPServer<br/>127.0.0.1:19882"]
    External["Optional TTS / External Scripts"] -->|"Bearer token · POST /bubble"| HTTP
    TTS["Optional Local / Cloud TTS Bridge<br/>ttsStatusUrl / ttsSpeakUrl / ttsSpeakCommand"] <-.->|"poll & click speak<br/>(disabled when null)"| Core
    HTTP --> Core["OrcaPetStageCore<br/>SecurityCore · BotCatalog · PetAssetLoader<br/>SlotAllocator · StageStateMachine"]
    Assets[".codex-pet Packs<br/>~/.config/orca-pet-stage/pets<br/>Orca sidekicks/custom"] --> Core
    Core --> Overlay["Per-Pet Transparent NSPanels<br/>Smart Edge Dock · Drag · Ctrl+Click Menu<br/>+ Dark/Light Anti-Collision Bubble Panels"]
```

---

## Voice Integration Guide: GPT-SoVITS & Fish Audio

Pets run silently out of the box with zero audio setup. When you want pets to speak on completion or click reactions, we recommend two main paths (or for a 5-second zero-dependency test on macOS, simply set `"ttsSpeakCommand": "/usr/bin/say {text}"` in `config.json`):

### Option 1: Self-Hosted Local — GPT-SoVITS (Best if you have a GPU & want $0 API cost)

Ideal if you run [GPT-SoVITS](https://github.com/RVC-Boss/GPT-SoVITS) on your Mac or a LAN GPU machine behind a lightweight local playback queue:
- Zero per-character API fees, fully offline privacy, and custom fine-tuned character voices.
- Point `~/.config/orca-pet-stage/config.json` at your local queue's status and enqueue endpoints for **chunk-by-chunk audio + speech bubble sync**:

```json
{
  "ttsStatusUrl": "http://127.0.0.1:18080/status",
  "ttsSpeakUrl": "http://127.0.0.1:18080/enqueue",
  "ttsSpeakEnabled": true
}
```

### Option 2: Cloud Zero-Deploy — Fish Audio (No GPU needed, ready in minutes)

Ideal if you do not have a local discrete GPU and want expressive multilingual (ZH/JA/EN) character voices without hosting models locally:
- [Fish Audio](https://fish.audio/) provides a rich community voice library, instant voice cloning, and a low-latency TTS API.
- Write a tiny local helper script (e.g. `~/.config/orca-pet-stage/fish_say.py`) that reads `FISH_API_KEY` and `ORCA_PET_BOT` / `ORCA_PET_TEXT` from environment variables, maps each bot to its `reference_id`, calls `https://api.fish.audio/v1/tts`, and plays the returned audio via macOS built-in `afplay`. Then configure `config.json`:

```json
{
  "ttsSpeakCommand": "/usr/bin/python3 ~/.config/orca-pet-stage/fish_say.py",
  "ttsSpeakEnabled": true
}
```

> **Compliance & Safety Notice**: When using community or cloned character voices, please respect platform terms of service, character voice copyrights, and personal non-commercial usage boundaries. Never commit API keys or tokens into version-controlled files.

---

## Adding Custom `.codex-pet` Packs

Any standard `.codex-pet` folder containing `pet.json` and a `.webp` or `.png` spritesheet works automatically:

- Import it via Orca's custom sidekicks settings (`~/Library/Application Support/orca/sidekicks/custom`), **or**
- Drop it into `~/.config/orca-pet-stage/pets/`, then click **Refresh / 刷新** in the Pet Stage panel.

### Companion `.codex-pet` Packs

Looking for ready-to-use 16-bit pixel pets? Check out the sister repository:

- **[mygo-mujica-daily-pets](https://github.com/TromperiE68/mygo-mujica-daily-pets)** — 9 retro 16-bit daily-outfit `.codex-pet` packs featuring members of *BanG Dream! It's MyGO!!!!!* & *Ave Mujica* (complete 9-state spritesheets, ready to drop into `~/.config/orca-pet-stage/pets/` or import into Orca; non-commercial fan-art assets under CC BY-NC 4.0).

---

## Local Configuration (`~/.config/orca-pet-stage/config.json`)

All fields are optional. After editing `config.json`, click **Refresh / 刷新** (`POST /reload`) to apply changes live:

```json
{
  "enabled": true,
  "dutyBot": null,
  "language": "auto",
  "spriteScale": 1.0,
  "bubbleDurationSec": 7.0,
  "dockEdge": "auto",
  "bottomSafeInset": 156.0,
  "roamRadiusPt": 75.0,
  "showDiscoveredBots": false,
  "appearanceScope": "engaged",
  "engagedWindowSec": 600,
  "maxConcurrentPets": 3,
  "privacyDemoMode": false,
  "petsDirs": [
    "~/.config/orca-pet-stage/pets"
  ],
  "botPets": {
    "code-reviewer": "fox-pixel"
  },
  "botColors": {
    "code-reviewer": "#6C9BD2"
  },
  "ttsStatusUrl": null,
  "ttsSpeakUrl": null,
  "ttsSpeakCommand": null,
  "allowNonLoopbackTts": false,
  "ttsSpeakEnabled": true,
  "ttsSpeakEmotion": "neutral",
  "clickCooldownSec": 3.5,
  "clickPhrases": null,
  "botClickPhrases": {},
  "trackAllWorkspaces": false
}
```

| Field | Default | Range / Values | Notes |
|---|---|---|---|
| `dockEdge` | `"auto"` | `"auto"` / `"bottom-left"` / `"bottom-right"` / `"above-composer"` | Auto-adapts by Orca window width (`>= 1280` right, `760–1279` left, `< 760` above composer). |
| `bottomSafeInset` | `156.0` | `0.0 – 320.0` pt | Vertical clearance above Orca's bottom edge in `above-composer` or narrow windows. |
| `roamRadiusPt` | `75.0` | `0.0 – 300.0` pt | Small-range patrol radius around a pet's dropped drag anchor. |
| `spriteScale` | `1.0` | `0.5 – 2.0` | Scales pixel sprites and dynamic panel bounds proportionally. |
| `bubbleDurationSec` | `7.0` | `3.0 – 15.0` s | Display duration for completion and fixed-duration bubbles. |
| `language` | `"auto"` | `"auto"` / `"en"` / `"zh"` | Menu, bubble tag, and fallback message language. |
| `showDiscoveredBots` | `false` | boolean | `false` = on-demand only; `true` = keep all discovered bots on screen. |
| `appearanceScope` | `"engaged"` | `"engaged"` / `"focused"` / `"all"` | Controls automatic appearance (bypassed when `showDiscoveredBots: true`). |
| `engagedWindowSec` | `600` | `60 – 7200` s | Recency window for `appearanceScope: "engaged"`. |
| `maxConcurrentPets` | `3` | `1 – 12` | Max concurrent active pets (prioritizes focused, interacting/speaking, earlier entrants). |
| `privacyDemoMode` | `false` | boolean | Folds private bubble text previews in the sidebar for screen recording. |
| `ttsStatusUrl` / `ttsSpeakUrl` | `null` | Loopback `http(s)://127.0.0.1` / `localhost` / `[::1]` | **Local-config only.** Redirects disabled; set `allowNonLoopbackTts: true` locally only for LAN/remote endpoints. |
| `ttsSpeakCommand` | `null` | Whitespace-separated argv template | **Local-config only.** Executed directly via `Process` (**never** through a shell); supports `{bot}`, `{text}`, `{lang}`, `{emotion}` and `ORCA_PET_*` env vars. |
| `clickCooldownSec` | `3.5` | seconds | Per-pet cooldown between click-to-speak triggers. |

### Environment Variables

| Variable | Description |
|---|---|
| `ORCA_PET_STAGE_PORT` | Override loopback HTTP port (default `19882`). |
| `ORCA_PET_STAGE_CONFIG_PATH` | Override path to `config.json`. |
| `ORCA_PET_STAGE_TOKEN_PATH` | Override path to `auth.token` (default `~/.local/share/orca-pet-stage/auth.token`). |
| `ORCA_BOTS_DIR` | Override Orca bots directory (default `~/.orca/bots`). |
| `ORCA_PET_ASSETS_DIR` | Colon-separated extra `.codex-pet` search directories. |
| `ORCA_PET_STAGE_TTS_URL` | Override `ttsStatusUrl` at runtime. |

---

## Local HTTP API (`127.0.0.1:19882`)

`GET /health` is unauthenticated and omits plaintext config. All state-mutating `POST` routes require `Authorization: Bearer <token>` (read from `~/.local/share/orca-pet-stage/auth.token`) and `Content-Type: application/json`.

| Method & Path | Purpose |
|---|---|
| `GET /health` | Liveness, version, PID, bot/pet counts, resolved dock mode, TTS online status, render sleep state. |
| `GET /state` | Redacted stage snapshot (window frames, active/hidden/anchored bots, bubbles; no raw home paths or chat transcripts). |
| `POST /event` | Push `agent.status`, `workspace.changed`, or `sync` events. |
| `POST /bubble` | Display a retro speech bubble above any bot (enforces appearance scope & hard TTL watchdog). |
| `POST /config` | Hot-patch non-privileged config fields (`enabled`, `dockEdge`, `appearanceScope`, `privacyDemoMode`, `botPets` pack IDs, etc.). |
| `POST /reset-positions` | Clear custom drag anchors (preserves individually hidden pets). |
| `POST /pet/action` | Per-pet actions (`free_roam`, `hide`, `show`, `click`). |
| `POST /simulate` | Run stage simulations: `{"action":"demo"}`, `{"action":"clear"}`, or `{"action":"set","bots":[...]}`. |
| `POST /reload` | Hot-reload local `config.json`, bots, and `.codex-pet` packs. |

### Example: Push a Speech Bubble (`POST /bubble`)

```bash
TOKEN="$(tr -d '\r\n' < ~/.local/share/orca-pet-stage/auth.token)"
curl -sS -X POST http://127.0.0.1:19882/bubble \
  -H "Authorization: Bearer ${TOKEN}" \
  -H 'Content-Type: application/json' \
  -d '{
    "bot": "my-bot",
    "displayName": "My Bot",
    "text": "Build finished and tests are green!",
    "source": "tts",
    "playing": false,
    "durationSec": 7
  }'
```

---

## License

[MIT](./LICENSE) © 2026 TromperiE68
