# Orca Pet Stage

English | [简体中文](./README.zh-CN.md)

A native macOS transparent 16-bit pixel pet overlay stage + [Orca](https://github.com/stablyai/orca) v2 bridge plugin that brings **any** Orca bot to life along the bottom edge of your Orca window.

Works out of the box with **zero external assets** (built-in procedural 16-bit pixel sprites) and automatically discovers all `.codex-pet` sprite packs you import into Orca or place in `~/.config/orca-pet-stage/pets`.

> **Independent Community Project**: Third-party open-source companion overlay and plugin built for the [Orca](https://github.com/stablyai/orca) desktop app. Not affiliated with or bundled in the upstream Orca repository.

---

## Features

- **Multi-Bot Simultaneous Stage**: Multiple active Orca bots jog in from the nearest window edge, settle into non-overlapping slots, animate through `working` / `waiting` / `failed` / `review` states, and walk off cleanly when finished.
- **Anchored & Click-Through**: Non-activating borderless `NSPanel` (`LSUIElement = true`, no Dock or Cmd+Tab icon) snapped to the bottom edge of Orca's main window with `ignoresMouseEvents = true`, automatic hiding when Orca is backgrounded or occluded, and **~0% CPU when idle**.
- **Dynamic Bot Discovery**: Zero hardcoded character lists. Automatically scans `~/.orca/bots/*/bot.json` and accepts any newly created bot or (optionally) regular code workspaces (`trackAllWorkspaces: true`).
- **Automatic `.codex-pet` Discovery + Built-In Fallback**:
  1. Scans `config.petsDirs` (default `~/.config/orca-pet-stage/pets`)
  2. Automatically scans Orca's native custom sidekicks folder (`~/Library/Application Support/orca/sidekicks/custom`)
  3. Scans optional `ORCA_PET_ASSETS_DIR` (colon-separated paths)
  4. Matches pets in priority order: explicit `botPets` binding (editable live from the Orca side panel) → smart name match → deterministic assignment → **built-in CoreGraphics 16-bit pixel companion** (all 9 animations in each bot's signature color).
- **Retro 16-bit Speech Clouds & Open `/bubble` API**: Any external script, MCP tool, or TTS engine can push a speech cloud to `POST http://127.0.0.1:19882/bubble`, or configure optional `ttsStatusUrl` polling.

---

## Architecture

```mermaid
flowchart LR
    Orca["Orca IDE (v2 Plugin: orca-pet-stage)"] -->|"workspace & agent events<br/>POST /event, /config, /simulate"| HTTP["LocalHTTPServer<br/>127.0.0.1:19882"]
    External["External Scripts / MCP / TTS"] -->|"POST /bubble"| HTTP
    TTS["Optional TTS Status URL"] -.->|"GET (only if configured)"| Core
    HTTP --> Core["OrcaPetStageCore<br/>BotRegistry · PetResolver<br/>StageStateMachine · SlotAllocator"]
    Assets[".codex-pet Packs<br/>~/.config/orca-pet-stage/pets<br/>Orca sidekicks/custom"] --> Core
    Core --> Overlay["Native macOS Overlay (NSPanel)<br/>Nearest-Neighbor Sprites + 16-bit Bubbles"]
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
  "language": "en",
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
  "trackAllWorkspaces": false
}
```

| Field | Default | Description |
|---|---|---|
| `enabled` | `true` | Show or hide the floating stage overlay. |
| `dutyBot` | `null` | Optional bot ID to stay idling/waving when all bots are idle (`null` clears stage for ~0% CPU). |
| `spriteScale` | `1.0` | Sprite scale factor (`0.5` – `2.0`). |
| `bubbleDurationSec` | `7.0` | Completion speech bubble display duration in seconds (`3.0` – `15.0`). |
| `language` | `"en"` | Default bubble tags & fallback messages (`"en"` or `"zh"`). |
| `petsDirs` | `["~/.config/orca-pet-stage/pets"]` | Extra directories scanned recursively (depth 1–2) for `pet.json`. |
| `botPets` | `{}` | Explicit `botId -> petPackId \| dirName \| /abs/path \| "__procedural__"` overrides. |
| `botColors` | `{}` | Optional `#RRGGBB` accent color overrides per bot. |
| `statusMessages` | `{}` | Optional custom fallback message pools for `done`, `waiting`, `failed`. |
| `ttsStatusUrl` | `null` | Optional external TTS JSON status endpoint to poll (zero requests when `null`). |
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
| `GET /health` | Liveness, PID, discovered bot/pet counts, render sleep state, active config. |
| `GET /state` | Full snapshot: window frames, discovered bots & pets, active bots, bubbles. |
| `POST /event` | Push `agent.status`, `workspace.changed`, or `sync` events. |
| `POST /bubble` | Show a retro speech cloud above any bot immediately (summons bot if absent). |
| `POST /config` | Hot-patch and persist `config.json` fields (`enabled`, `dutyBot`, `botPets`, etc.). |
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
