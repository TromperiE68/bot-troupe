# Orca Pet Stage

English | [简体中文](./README.zh-CN.md)

A native macOS interactive 16-bit pixel desktop pet stage + [Orca](https://github.com/stablyai/orca) v2 bridge plugin that brings **any** Orca bot to life around your Orca window.

Works out of the box with **zero external assets** (built-in procedural 16-bit pixel sprites) and automatically discovers all `.codex-pet` sprite packs you import into Orca or place in `~/.config/orca-pet-stage/pets`.

> **Independent Community Project**: Third-party open-source companion overlay and plugin built for the [Orca](https://github.com/stablyai/orca) desktop app. Not affiliated with or bundled in the upstream Orca repository.

---

## Features

- **Per-Pet Independent Floating Panels**: Each active pet owns its own tight borderless, non-activating `NSPanel` (`LSUIElement = true`, `canBecomeKey = false`, `canBecomeMain = false`, no Dock or Cmd+Tab icon). Empty screen space has zero window coverage—clicks, scrolling, and selections pass natively to Orca, and interacting with pets never steals keyboard focus from Orca's input box.
- **Drag, Local Home Roam & Input-Bar Avoidance**:
  - Left-click drag (> 5 pt threshold) picks up any pet with lifted sway feedback across displays.
  - On drop, the pet strolls gently around its dropped home anchor (`±roamRadiusPt`, default `75 pt`), clamped to the current display's visible area and persisted in `~/.local/share/orca-pet-stage/state.json`.
  - Unanchored pets patrol along an elevated baseline (`bottomSafeInset`, default `86 pt`) so they stay clear of Orca's bottom chat input area.
- **Left-Click Reactions & Optional Local TTS**: Left-clicking a pet plays a cheerful hop animation, shows a concise retro speech cloud, and optionally speaks via `ttsSpeakUrl` (HTTP JSON POST) or a `ttsSpeakCommand` shell template—with per-pet cooldown (`clickCooldownSec`, default `3.5s`) and graceful silent fallback when unconfigured.
- **Minimal Right-Click Menu (Auto zh/en)**:
  - `Free Roam` / `自由走动` (shown only when anchored at a dropped spot)
  - `Hide` / `隐藏这只`
  - `Reset Positions` / `重置位置`
  - `Close` / `关闭` (syncs with Orca's status bar toggle & side panel so you can reopen anytime)
- **On-Demand, Noise-Free Appearance (+ Optional Always-On)**:
  - By default (`showDiscoveredBots: false`, `appearanceScope: "engaged"`), only bots you are actively focusing or interacted with recently (within `engagedWindowSec`, default `600s` = 10 min) or explicitly pinned jog in from the nearest window edge—and this scope is enforced consistently across agent events, TTS polling, external `/bubble` pushes, and startup sync so silent background maintenance, cron patrols, and unvisited handoffs never flood the screen. Switch anytime in the side panel between `Recent & Focused`, `Focused Only`, and `All Activity`.
  - Strict lifecycle replay guards (active session tracking, 3s startup grace period, terminal outcome & timestamp freshness filtering, `group-*` directory filtering, and Swift-side no-phantom-`done` summon) prevent burst popups during Orca restarts or plugin reloads while preserving default completion bubbles for real `working → done` transitions.
  - Configurable `maxConcurrentPets` (default `3`, bypassed when `showDiscoveredBots: true`) caps on-stage congestion while prioritizing the focused bot, dragging/speaking bots, and earlier entrants. Pets defer exit while you interact with them, remember dropped anchors across reappearances, and clear cleanly when idle (**~0% CPU**). Enable `showDiscoveredBots: true` (or set `dutyBot`) if you prefer pets to stay on screen continuously.
- **Watchdog-Protected 16-bit Speech Clouds & Open `/bubble` API**: Retro speech bubbles render in independent click-through floating panels above each pet, accept external pushes via `POST http://127.0.0.1:19882/bubble` or optional `ttsStatusUrl` polling, and enforce a **hard TTL watchdog (`14s` max)** plus immediate TTS-offline self-healing so bubbles never freeze.
- **Dynamic Bot Discovery & Automatic `.codex-pet` Fallback**:
  1. Zero hardcoded character lists—automatically scans `~/.orca/bots/*/bot.json` and optionally tracks regular code workspaces (`trackAllWorkspaces: true`).
  2. Automatically scans `config.petsDirs` (`~/.config/orca-pet-stage/pets`), Orca's custom sidekicks folder (`~/Library/Application Support/orca/sidekicks/custom`), `~/.orca/bots/stamps/pets`, `~/.orca/bots/*/*.codex-pet`, and optional `ORCA_PET_ASSETS_DIR`.
  3. Matches skins in priority order: explicit `botPets` binding (editable live in the Orca side panel) → smart name match → deterministic assignment → **built-in CoreGraphics 16-bit pixel companion** (all 9 animations in each bot's signature color).

---

## Architecture

```mermaid
flowchart LR
    Orca["Orca IDE (v2 Plugin: orca-pet-stage)"] -->|"workspace & agent events<br/>POST /event, /config, /reset-positions"| HTTP["LocalHTTPServer<br/>127.0.0.1:19882"]
    External["External Scripts / MCP / TTS"] -->|"POST /bubble"| HTTP
    TTS["Optional Local TTS<br/>ttsStatusUrl / ttsSpeakUrl"] <-.->|"poll & click speak<br/>(only if configured)"| Core
    HTTP --> Core["OrcaPetStageCore<br/>BotRegistry · PetResolver · InteractionCore<br/>StageStateMachine · PetPersistence"]
    Assets[".codex-pet Packs<br/>~/.config/orca-pet-stage/pets<br/>Orca sidekicks/custom"] --> Core
    Core --> Overlay["Per-Pet Floating NSPanels<br/>Drag · Local Roam · Click/Menu<br/>+ Click-Through 16-bit Bubble Panels"]
```

---

## Requirements

- **macOS 13 (Ventura) or later**
- **Swift 5.9+ / Xcode Command Line Tools** (`xcode-select --install`)
- **[Orca](https://github.com/stablyai/orca) >= 1.4.300** (with `orca` CLI on `PATH`)

---

## Quick Start

### Install

```bash
git clone https://github.com/TromperiE68/orca-pet-stage.git
cd orca-pet-stage
./scripts/install.sh
```

This builds `OrcaPetStage` in release mode, packages `~/.local/share/orca-pet-stage/OrcaPetStage.app`, installs and starts LaunchAgent `com.local.orca-pet-stage` on `127.0.0.1:19882`, and installs/enables the Orca plugin `local.orca-pet-stage`.

### Verify

```bash
# Offline unit tests, release build, and Orca plugin checks
./scripts/check.sh

# Read-only runtime health check
./scripts/smoke.sh
```

### Uninstall

```bash
./scripts/uninstall.sh          # keeps ~/.config/orca-pet-stage/config.json
./scripts/uninstall.sh --purge  # also removes config and logs
```

---

## Adding Custom `.codex-pet` Packs

Any standard `.codex-pet` folder containing `pet.json` and a `.webp` or `.png` spritesheet is supported:

- Import it directly in Orca's custom sidekicks settings (`~/Library/Application Support/orca/sidekicks/custom`), **or**
- Drop it into `~/.config/orca-pet-stage/pets/`, then click **Refresh** or call `POST /reload`.

You can bind any discovered `.codex-pet` pack (or the built-in pixel sprite) to any bot directly inside Orca's **Pet Stage** side panel.

### Companion `.codex-pet` Packs

Looking for ready-to-use 16-bit pixel pets? Check out the sister repository:

- **[mygo-mujica-daily-pets](https://github.com/TromperiE68/mygo-mujica-daily-pets)** — 9 retro 16-bit daily-outfit `.codex-pet` packs featuring members of *BanG Dream! It's MyGO!!!!!* & *Ave Mujica* (complete 9-state spritesheets, ready to drop into `~/.config/orca-pet-stage/pets/` or import into Orca; non-commercial fan-art assets under CC BY-NC 4.0).

---

## Configuration (`~/.config/orca-pet-stage/config.json`)

All fields are optional and hot-reloadable via `POST /config`:

```json
{
  "enabled": true,
  "dutyBot": null,
  "spriteScale": 1.0,
  "bubbleDurationSec": 7.0,
  "language": "auto",
  "showDiscoveredBots": false,
  "appearanceScope": "engaged",
  "engagedWindowSec": 600,
  "maxConcurrentPets": 3,
  "bottomSafeInset": 86.0,
  "roamRadiusPt": 75.0,
  "petsDirs": [
    "~/.config/orca-pet-stage/pets"
  ],
  "botPets": {
    "code-reviewer": "fox-pixel"
  },
  "botColors": {
    "code-reviewer": "#6C9BD2"
  },
  "statusMessages": {
    "done": ["Done!", "All set."],
    "waiting": ["Waiting for you"],
    "failed": ["Needs attention"]
  },
  "ttsStatusUrl": null,
  "ttsSpeakUrl": null,
  "ttsSpeakCommand": null,
  "ttsSpeakEnabled": true,
  "ttsSpeakEmotion": "neutral",
  "clickCooldownSec": 3.5,
  "clickPhrases": null,
  "botClickPhrases": {},
  "trackAllWorkspaces": false
}
```

| Field | Default | Description |
|---|---|---|
| `enabled` | `true` | Show or hide the floating pets (synced with right-click `Close` and Orca toggle). |
| `dutyBot` | `null` | Optional bot ID to stay idling/waving when all bots are idle (`null` clears stage for ~0% CPU). |
| `spriteScale` | `1.0` | Sprite scale factor (`0.5` – `2.0`). |
| `bubbleDurationSec` | `7.0` | Completion speech bubble display duration in seconds (`3.0` – `15.0`). |
| `language` | `"auto"` | UI menu, bubble tags & fallback messages (`"auto"`, `"en"`, or `"zh"`). |
| `showDiscoveredBots` | `false` | `false` = on-demand appearance (only active/speaking bots appear); `true` = keep all discovered bots on screen. |
| `appearanceScope` | `"engaged"` | On-demand event filter: `"engaged"` (focused + recently interacted bots within `engagedWindowSec`), `"focused"` (focused workspace only), or `"all"` (all background bot activity). |
| `engagedWindowSec` | `600` | Engagement recency window in seconds (`60` – `7200`) used when `appearanceScope` is `"engaged"`. |
| `maxConcurrentPets` | `3` | Maximum active pets shown concurrently (`1` – `12`, bypassed when `showDiscoveredBots: true`); prioritizes focused, dragging/speaking, and earlier entrants. |
| `bottomSafeInset` | `86.0` | Vertical clearance above Orca's bottom edge (in pt) for unanchored pets so they avoid the chat input area. |
| `roamRadiusPt` | `75.0` | Local home patrol radius (in pt) around a pet's dragged-and-dropped anchor. |
| `petsDirs` | `["~/.config/orca-pet-stage/pets"]` | Extra directories scanned recursively (depth 1–2) for `pet.json`. |
| `botPets` | `{}` | Explicit `botId -> petPackId \| dirName \| /abs/path \| "__procedural__"` overrides. |
| `botColors` | `{}` | Optional `#RRGGBB` accent color overrides per bot. |
| `statusMessages` | `{}` | Optional custom fallback message pools for `done`, `waiting`, `failed`. |
| `ttsStatusUrl` | `null` | Optional external TTS JSON status endpoint to poll (zero requests when `null`). |
| `ttsSpeakUrl` | `null` | Optional local HTTP POST endpoint to speak click phrases (e.g., local TTS queue `/enqueue`). |
| `ttsSpeakCommand` | `null` | Optional shell command template for click speech (used if `ttsSpeakUrl` is unset). |
| `ttsSpeakEnabled` | `true` | Toggle click-to-speak audio without removing `ttsSpeakUrl` / `ttsSpeakCommand`. |
| `ttsSpeakEmotion` | `"neutral"` | Default emotion tag forwarded in click-speech requests. |
| `clickCooldownSec` | `3.5` | Per-pet cooldown in seconds between left-click TTS reactions. |
| `clickPhrases` | `null` | Optional custom list of default click reaction lines. |
| `botClickPhrases` | `{}` | Optional per-bot custom click reaction line lists (`botId -> string[]`). |
| `trackAllWorkspaces` | `false` | When `true`, regular code workspaces (outside `~/.orca/bots/*`) also appear on stage. |

### Environment Variables

| Variable | Description |
|---|---|
| `ORCA_PET_STAGE_PORT` | Override loopback HTTP port (default `19882`). |
| `ORCA_PET_STAGE_CONFIG_PATH` | Override path to `config.json`. |
| `ORCA_BOTS_DIR` | Override Orca bots directory (default `~/.orca/bots`). |
| `ORCA_PET_ASSETS_DIR` | Colon-separated extra `.codex-pet` search directories. |
| `ORCA_PET_STAGE_TTS_URL` | Override `ttsStatusUrl` at runtime. |

---

## Local HTTP API (`127.0.0.1:19882`)

The server strictly binds to IPv4 loopback (`127.0.0.1`).

| Method & Path | Purpose |
|---|---|
| `GET /health` | Liveness, PID, discovered bot/pet counts, open pet window count, TTS status, render sleep state. |
| `GET /state` | Full snapshot: window frames, discovered bots & pets, active bots, anchors, hidden bots, bubbles. |
| `POST /event` | Push `agent.status`, `workspace.changed`, or `sync` events. |
| `POST /bubble` | Show a retro speech cloud above any bot immediately (summons bot if absent; hard TTL watchdog enforced). |
| `POST /config` | Hot-patch and persist `config.json` fields (`enabled`, `showDiscoveredBots`, `dutyBot`, `botPets`, etc.). |
| `POST /reset-positions` | Clear custom drag anchors and unhide hidden pets. |
| `POST /pet/action` | Trigger per-pet actions (`free_roam`, `hide`, `show`, `click`). |
| `POST /simulate` | Run stage simulations: `{"action":"demo"}`, `{"action":"clear"}`, or `{"action":"set","bots":[...]}`. |
| `POST /reload` | Rescan `~/.orca/bots` and `.codex-pet` directories. |

### Push a Custom Speech Bubble (`POST /bubble`)

```bash
curl -sS -X POST http://127.0.0.1:19882/bubble \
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

### Optional External TTS Polling (`ttsStatusUrl`)

When `ttsStatusUrl` (or `ORCA_PET_STAGE_TTS_URL`) is set, `OrcaPetStage` polls that URL for JSON matching:

```json
{
  "status": "ok",
  "playing": true,
  "synthesizing": false,
  "current": {
    "bot": "my-bot",
    "text": "Deployment completed successfully.",
    "source": "tts",
    "group_id": "utt-42",
    "at": 1735000000.0
  },
  "recent": []
}
```

When `ttsStatusUrl` is `null` (the default), no background polling or outbound requests are made.

---

## License

[MIT](./LICENSE) © 2026 TromperiE68
