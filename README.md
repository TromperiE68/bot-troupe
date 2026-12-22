# Bot Troupe

[English](./README.md) | [简体中文](./README.zh-CN.md)

**A pixel desktop stage that visualizes multi-bot collaboration in real time.**

**Bot Troupe** (`OrcaPetStage.app`) brings named bots onto a native macOS pixel desktop stage so their roles, delegations, dispatches, replies, and live states play out on screen together—rather than acting as a standalone decorative pet. It currently integrates with **Orca** via an optional bridge plugin, includes an optional Phase 1 **Paseo** server adapter, and runs standalone without Orca across 7 local AI coding tools; fuller multi-bot collaboration adapters are planned for **Paseo (`paseo-bots`)** and **OpenBot** (with a Windows port planned afterward).

> Compatibility note: formerly **AI Pet Stage** (`TromperiE68/orca-pet-stage`, now redirected to `TromperiE68/bot-troupe`). The bundle filename (`OrcaPetStage.app`), bundle ID (`com.local.orca-pet-stage`), config directory (`~/.config/orca-pet-stage/`), and data directory (`~/.local/share/orca-pet-stage/`) stay unchanged so existing installs keep working.

Current open-source release: **v1.1.0** (see [CHANGELOG.md](./CHANGELOG.md)).

## Quick Start

**Requirements**: macOS 13+ (Apple Silicon or Intel). Building from source requires Xcode Command Line Tools (`swift` 5.9+; Swift 6 / Xcode 16+ for `swift test`). Installing from a prebuilt bundle via `--app-bundle <path>` does not require Xcode Command Line Tools. Orca is not required.

```bash
# Build and install Bot Troupe standalone (does not install the Orca plugin)
./orca-pet-stage/scripts/install.sh

# Or install from a prebuilt .app bundle
./orca-pet-stage/scripts/install.sh --app-bundle /path/to/OrcaPetStage.app

# Preview and install hooks for detected AI tools (optional CLI path)
python3 ./orca-pet-stage/scripts/integrate-tools.py status
python3 ./orca-pet-stage/scripts/integrate-tools.py install all --dry-run
python3 ./orca-pet-stage/scripts/integrate-tools.py install all
```

You can also connect tools from the native Pet Settings window (`⌘,` or menu bar icon → Settings… → Pets). Every hook write previews a redacted diff and saves a private `0600` backup first.

Hooks always call the stable installed helper:

```text
~/.local/share/orca-pet-stage/bin/notify-stage.sh
```

`StageHelper` sits beside it in the same directory. Nothing in production points into your git clone, so moving or deleting the source checkout does not affect the app or installed hooks.

Optional Orca bridge: if you use Orca (`>= 1.4.300`), opt in explicitly:

```bash
./orca-pet-stage/scripts/install.sh --with-orca-plugin
```

`install.sh` never installs, enables, or approves the Orca plugin by default. Even with `--with-orca-plugin`, permission fingerprints are never auto-approved; approve the plugin manually inside Orca when prompted.

Uninstall:

```bash
# Revokes managed hooks (and the optional Orca plugin if present) before removing binaries.
# Keeps config.json, state.json, and backups.
./orca-pet-stage/scripts/uninstall.sh

# Also delete config, state, auth token, logs, and backups
./orca-pet-stage/scripts/uninstall.sh --purge
```

## Stage v1.1 Highlights

- **31-row action & state policy**: 19 primary skin rows (113 frames) plus up to 12 optional dual-sheet rows (31 rows / 167 frames), with independent `waiting` and `running` semantics, real per-frame skin durations (`frameDurationsMs`), and graceful fallback for optional extended actions.
- **Built-in persona bubbles without TTS**: `StageHelper say`, `notify-stage.sh --say`, and the zero-dependency stdio MCP tool `stage_say` (`StageHelper mcp`) are the single standard interface for any Bot to emit a short summary or in-character line directly to the local stage, with zero external or TTS dependencies. Voice playback (TTS) is a completely optional, independent add-on (off by default); being offline, uninstalled, or failing has zero impact on bubbles or core features, and `done`/`failed` starts bubble dwell (`max(bubbleDurationSec, 8s)`) and exit timing instead of overwriting the line.
- **26 embedded original VFX assets**: Stardew-style transparent emote bubbles, work props, locomotion dust, impact starbursts, and four cross-bot hero items (wax-sealed letter, ribbon scroll, emerald reply seal, golden guild medal). Cross-bot performances are bidirectional with sender launch, parcel flight, a 68% arrival hit, dual-stage starburst, and receiver `reply` acknowledgement.
- **Behavior settings**: **Stage Effects / 舞台特效** (global VFX toggle, Reduce Motion aware) and **Animation Activity / 动画活跃度** (`Off (Static)`, `Low`, `Medium`, `High`).

## Supported AI Tools & Host Apps

Bot Troupe tracks two separate registries: 7 first-class AI tools (the agents emitting hook events) and 11 built-in desktop host presets (the macOS apps whose windows bots follow and activate).

### 7 First-Class AI Tools (Harnesses)

Defined in `HarnessID.sevenTools` (`StageContracts.swift`) and configured by `HookInstaller` / `scripts/integrate-tools.py`.

| Tool | ID / Installer key | Config path | Events & notes |
| --- | --- | --- | --- |
| Codex | `codex` / `codex` | `~/.codex/hooks.json` | `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Stop`, `Interrupt`. Never edits `config.toml`; run `/hooks` inside Codex to trust newly added hooks before events fire. |
| Claude Code | `claude-code` / `claude` | `~/.claude/settings.json` | `PreToolUse`, `PostToolUse`, `Stop`, `StopFailure`, `PreCompact`, `Notification` (timeout `5s`). |
| DeepSeek Harness | `deepseek-harness` / `dsh` | `~/.dsh/hooks.json` | `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PermissionRequest`, `PreCompact`, `Notification`, `Stop`, `Interrupt`. Requires a hook bridge plugin (e.g. `@deepseek-ai/dsh-hooks-codex`) to load `hooks.json`; not installed automatically. |
| Antigravity | `antigravity` / `antigravity` | `~/.gemini/config/hooks.json` | Writes only under top-level `"orca-pet-stage"`: `PreInvocation`, `PostToolUse`, `Stop` (no `PreToolUse`). Always outputs `{}` and fails open. Separate from Gemini CLI. |
| Cursor | `cursor` / `cursor` | `~/.cursor/hooks.json` | `version: 1`, `failClosed: false`, timeout `2s`. Events: `beforeSubmitPrompt` (prints `{"continue": true}`), `postToolUse`, `postToolUseFailure`, `preCompact`, `stop`. |
| Gemini CLI | `gemini-cli` / `gemini` | `~/.gemini/settings.json` | `BeforeAgent`, `BeforeTool`, `AfterTool`, `AfterAgent`, `PreCompress`, `Notification` (timeout `5000ms`). Always outputs `{}`. Separate from Antigravity. |
| OpenCode | `opencode` / `opencode` | `~/.config/opencode/plugins/orca-pet-stage.js` | Non-blocking ESM plugin spawning the stable helper directly without a shell; forwards session, tool, permission, question, and file-edit events. |

Orca (`orca`) is separate from the 7 tools above: it is an optional multi-bot bridge extension installed only with `--with-orca-plugin`. Paseo (`paseo`) is also supported as an optional Phase 1 server-only backend adapter (works without Orca; projects into one aggregate Paseo stage entity with conservative standalone-CLI overlap safety — see [docs/paseo.md](./docs/paseo.md)). Unknown or custom emitters isolate into the `external` namespace.

### 11 Built-In Desktop Host Presets

Defined in `WindowTrackerCore.defaultHostPresets` (covering 13 bundle IDs), plus 13 additional candidate terminal/editor bundle IDs (`26` trusted bundle IDs total).

| Group | Preset | Bundle ID(s) | Status |
| --- | --- | --- | --- |
| AI / workspace apps (6) | Orca | `com.stablyai.orca` | Verified (`Info.plist`) |
| AI / workspace apps (6) | Codex | `com.openai.codex` | Verified (`Info.plist`) |
| AI / workspace apps (6) | Claude | `com.anthropic.claudefordesktop` | Candidate |
| AI / workspace apps (6) | DeepSeek Harness | `com.deepseek.dsh` | Verified (`Info.plist`) |
| AI / workspace apps (6) | Cursor | `com.todesktop.230313mzl4w4u92` | Candidate |
| AI / workspace apps (6) | Antigravity | `com.google.antigravity` | Verified (`Info.plist`) |
| Terminal / editor apps (5) | Terminal | `com.apple.Terminal` | Verified (`Info.plist`) |
| Terminal / editor apps (5) | iTerm2 | `com.googlecode.iterm2` | Candidate |
| Terminal / editor apps (5) | Ghostty | `com.mitchellh.ghostty` | Candidate |
| Terminal / editor apps (5) | Warp | `dev.warp.Warp-Stable`, `dev.warp.Warp-Preview` | Candidate |
| Terminal / editor apps (5) | VS Code | `com.microsoft.VSCode`, `com.microsoft.VSCodeInsiders` | Candidate |

13 additional candidate bundle IDs accepted for host tracking and activation: `org.alacritty`, `net.kovidgoyal.kitty`, `com.github.wez.wezterm`, `co.zeit.hyper`, `org.tabby`, `com.exafunction.windsurf`, `dev.zed.Zed`, `com.jetbrains.intellij`, `com.jetbrains.pycharm`, `com.jetbrains.WebStorm`, `com.jetbrains.goland`, `com.jetbrains.CLion`, `com.jetbrains.RustRover`.

CLI tools running inside a terminal or editor (for example Gemini CLI, OpenCode, or Claude Code in a shell) bind to the real ancestor GUI app (`host_bundle`, `host_pid`, `host_started_at`). Over SSH, tmux, screen, or Zellij, host binding is suppressed: active pets appear temporarily with an `Unrecognized terminal` hint instead of guessing Orca.

Double-clicking a pet verifies the running process's UID, regular top-level `.app` path, `Info.plist` bundle ID, and `(host_pid, host_started_at)` start timestamp before activating. It never launches apps or guesses by name, and does not guarantee switching to a specific tab. Custom reverse-DNS bundle IDs can be added locally via `customHostApps` in `config.json`.

## Product Overview

- Persistent menu bar icon & unified menu: A 16×16 (`32×32` at 2×) pixel icon stays in the macOS menu bar. It uses a monochrome template when idle or paused, and switches to amber with a `!` badge when any session is `asking` (with accessible counts). The menu bar menu and pet right-click menu share the same model: up to 5 sessions per tool (overflow opens Settings), skin switcher, pin/hide/unpeek, jump to host app, pause for 1 hour / resume, recall all pets, Settings… (`⌘,`), and Quit (`⌘Q`).
- Native 3-tab Settings window: There is no local web admin page. The native app is the single writer of `config.json` (`⌘1`/`⌘2`/`⌘3` switch tabs, `⌘W` hides without quitting, `Esc` closes sheets, `orcapet://settings` reopens it):
  - Pets: capability-driven layout—when Orca or local Orca Bots are present, the dynamic Orca Bots roster appears at the top (expanded, including inactive Bots with no open chat, each with independent visual-only skin selection and transient desktop try-on with Confirm/Cancel) with the 7 AI tool cards below; standalone zero-Orca users see only the 7 tool cards (detected/verified first; cards turn green only after a real authenticated v2 event handshake and remain amber while waiting), redacted diff preview with `0600` backup before hook writes, skin picker, and reversible Orca stand-in option.
  - Behavior:
    1. Appear: `Follow AI apps` (default) / `Always on desktop`.
    2. Presence & linger: global maximum visible unique pets (`1–20`, default `3`), global appearance while working (`On demand` by default or `Keep visible while working`), and post-task linger duration (`0–300s`, supporting `0s` immediate exit and fractional seconds, default `6s`), with optional per-Bot / per-tool overrides (`Inherit global` to restore inheritance).
    3. Alerts: chime when waiting (default on) and when done (default off). PCM audio (`44.1kHz` 16-bit mono) is synthesized in memory with no bundled sound files.
    4. Voice: `Off` (default) / `System` (`AVSpeechSynthesizer`) / `Custom…` (loopback HTTP URL or direct-argv command requiring local confirmation). TTS is completely optional and independent; offline, uninstalled, or failing TTS never affects bubbles or core stage features.
    5. Animation Activity: `Off (Static)` / `Low` / `Medium` (default) / `High`; scales stroll pauses, micro-motion amplitude, frame timing, and VFX cadence, with Off freezing pets in place and pausing all stage effects.
    6. Stage Effects: global toggle (default on) for Stardew-style state emotes, work props, and collaboration bursts; auto-disabled under Reduce Motion and paused while Animation Activity is Off (Static).
    7. Launch at login: macOS 13+ `SMAppService.mainApp`.
    - Desktop pet bubbles use a unified warm-orange pixel bubble style across all Bots and tools (Light/Dark compatible, with distinct `asking`, red-framed `failed`, `collab`, and `voice` indicators; legacy `config.json` `bubbleStyle` values remain backward-compatible and resolve to warm orange).
  - Advanced (5 rows): open `config.json` (with built-in v2 field reference), open pet assets directory, copy redacted diagnostics, uninstall all hooks, reset all state.
- Multi-session aggregation & TTL watchdog:
  - Sessions aggregate strictly by `(harness, session_id)` inside the app; `notify-stage.sh` and `StageHelper` remain stateless. Only Orca expands named bot namespaces (`orca:<slug>`), and active dispatched Orca structured workers are attributed read-only to their root dispatching Bot so a Bot stays present while its background workers run (folding nested coding tools and starting post-task linger only after the last task finishes).
  - Priority arbitration: `asking > failed > working > done > idle`, then newest `occurred_at_ms`, then `event_id`, then canonical session key.
  - Concurrent session badge `×N` counts only `asking` and `working`, appears when `count >= 2` (capped at `×99+`, amber when `asking`).
  - Speech bubbles show only the sanitized directory `basename` (max 24 chars, separators/control/bidi characters stripped), never full paths.
  - Watchdog TTLs run on a continuous clock that advances during sleep: `asking` `600s`, `working` `180s`, `failed` `12s`, `done` `6s`, `idle` `0s`. Active session capacity is `512` (full table rejects new sessions without evicting `asking`).
- 8 activity states: `thinking`, `reading`, `coding`, `running_cmd`, `searching`, `compacting`, `asking`, and `proud`. `asking` stays bright until resolved and blocks lower-priority bubbles and speech overlays. Stationary `working` poses remain separate from horizontal walking sprites.
- Desktop controls: Drag to pin (`Esc` cancels) or snap to outer left/right screen edges for half-body peek (shared multi-monitor seams are ignored). Hold `⌥ Option` while hovering to click through to the window underneath. Pets hide automatically over fullscreen non-host apps and run under a single-instance lock. Quitting never respawns the app (`KeepAlive=false`).

## Skins & Assets

Skins are strictly decoupled from tool identity. Choosing a skin changes visual appearance only; it never renames a tool, auto-binds packs by name, or infers which model runs behind a tool.

- Built-in procedural pixel companions: 7 distinct abstract CoreGraphics silhouettes shipped in code, requiring zero external artwork.
- User custom `.codex-pet` packs: Discovered from `~/.config/orca-pet-stage/pets` (plus local `petsDirs` entries and Orca custom sidekick directories when present). User packs cannot claim reserved harness IDs or shadow preinstalled packs.
- Optional independent `model-pets` shared skins: Runtime scans `OrcaPetStage.app/Contents/Resources/model-pets/<asset-id>/` dynamically (up to `128` entries) for `pet.json` + static lossless `spritesheet.webp` (`19` primary rows / `113` frames, `64×70` logical at `3×` = `192×210` physical). Packs may optionally add `spritesheet_extra.webp` with up to 12 extra rows (31 rows / 167 frames total) and per-frame `frameDurationsMs` for real timing. Any tool can select any installed pack as `model:<asset-id>`.
- Embedded stage VFX: 26 original transparent PNGs (emote bubbles, collaboration hero items, highlights/sleep, dust/bursts/motes, and work props) ship in the SwiftPM resources and as binary-embedded fallbacks, so installed apps render them even when only the compiled executable is copied.

Formal releases (`scripts/package-release.sh`) validate `assets/model-pets/manifest.json` fail-closed (SHA-256 digests, approved/public/non-retracted status, non-NC licenses). Missing packs fall back to procedural companions unless `--require-model-pets` is passed.

## Optional Orca Bridge Plugin

`plugin/` provides `local.bot-pet-stage` (Orca `>= 1.4.300`) as an optional extension:

- Declares read-only permissions (`workspace:read`, `agent:read`) and 4 non-blocking `onError: "pass"` hooks (`agent.tool.before`, `agent.tool.after`, `agent.prompt.before`, `terminal.send`).
- The right-sidebar card contains only runtime status (connected harness count, active session count, persistent errors), Open Pet Settings (`POST /ui/open-settings`, empty body), and Split Orca bots (`POST /orca/presentation`, boolean intent only).
- Does not install itself, auto-approve permissions, write `config.json`, or aggregate sessions.
- Event `summary` forwarded to `POST /event` only carries sanitized, truncated task titles (never chat bodies or TTS output). Bots emit independent persona/summary bubbles through `StageHelper say` / stdio MCP `stage_say` without any TTS dependency.

## CLI & Direct Usage

```bash
# Inspect hook status (supports --json)
python3 ./orca-pet-stage/scripts/integrate-tools.py status

# Install or remove hooks for one tool or all detected tools
python3 ./orca-pet-stage/scripts/integrate-tools.py install claude
python3 ./orca-pet-stage/scripts/integrate-tools.py uninstall all

# Send manual status, bubble, or handoff events through the installed stable helper
~/.local/share/orca-pet-stage/bin/notify-stage.sh --bot my-agent --state working --activity coding --cwd-basename my-repo
~/.local/share/orca-pet-stage/bin/notify-stage.sh --bot my-agent --bubble "Ready for review" --duration 6
~/.local/share/orca-pet-stage/bin/notify-stage.sh --handoff agent-a agent-b handoff "Pass checks"

# Built-in persona bubble (no TTS required) and zero-dependency stdio MCP server
~/.local/share/orca-pet-stage/bin/StageHelper say --text "Got it, working on it." --bot my-agent --session sess-01
~/.local/share/orca-pet-stage/bin/notify-stage.sh --say "Got it, working on it."
~/.local/share/orca-pet-stage/bin/StageHelper mcp   # JSON-RPC 2.0 stdio; exposes the stage_say tool
```

Handoff summaries are capped at `80` characters with control characters stripped. Manual CLI invocations cannot trigger a hook handshake.

## Security & Privacy

- Zero Accessibility & zero Screen Recording permissions: uses transparent non-activating `NSPanel` windows and standard macOS process/window metadata.
- Loopback HTTP (`127.0.0.1:19882`): binds strictly to IPv4 loopback; requires a `0600` Bearer token (`~/.local/share/orca-pet-stage/auth.token`, passed via header/fd and never in argv) on every endpoint except minimal public `GET /health` (`401` if unauthenticated), validates `Host`, `Origin`, and `Sec-Fetch-Site`, enforces `Content-Type: application/json` on write endpoints (except empty-body `POST /ui/open-settings`), caps request bodies at `256 KiB`, uses a `5s` idle timeout, and limits concurrency to `32` connections.
- HTTP config write guard: the native app process itself is the sole writer of `config.json`. Any request to `* /config` is unconditionally rejected with `403 config_write_forbidden` (`401` if unauthenticated), without parsing or mutating configuration. See [docs/security.md](./docs/security.md) for the full route authorization matrix.
- External events & TTS isolation: external events cannot modify configuration or execute local TTS commands. Custom TTS URLs default to loopback-only with redirects disabled. Custom TTS commands execute directly as executable path + argv (no shell or interpreter wrappers) and require local revision-bound confirmation stored in `~/.local/share/orca-pet-stage/state/tts-command-trust.json` (`0600`); self-reported hashes inside `config.json` are never auto-trusted.
- Minimal stored data & redaction: v2 `POST /event` rejects sensitive keys (`prompt`, `message`, `last_assistant_message`, `last-assistant-message`, `transcript`, `tool_input`, `tool_output`, `args`, `arguments`, `stdout`, `stderr`, `cwd`, `full_path`, `env`, `command`, `token`, `authorization`, `api_key`, `secret`). The app does not log tokens, raw payloads, `session_id`, full directory paths, or prompts. Hook configs, state, and backups use `0700`/`0600` atomic writes with symlink and hardlink rejection.
- No restricted bundled assets: contains no third-party restricted sprites or audio files.

## Verification & Documentation

```bash
# Offline app tests, release build, Orca plugin checks, hook tests, and optional shellcheck/tsc
./orca-pet-stage/scripts/check.sh

# Isolated 7-tool hook installer & StageHelper tests (fake HOME + ephemeral loopback listeners)
bash ./orca-pet-stage/scripts/test-tools.sh

# README consistency gate against Swift source registries
bash ./orca-pet-stage/scripts/test-docs.sh

# Standalone read-only runtime smoke check (zero Orca required; GET /health and GET /state only)
./orca-pet-stage/scripts/smoke.sh
```

| Document | Scope |
| --- | --- |
| [docs/connect.md](./docs/connect.md) | Hook installer, backups, rollback, and `--connection-id` handshake |
| [docs/events.md](./docs/events.md) | `POST /event` v2 wire contract and sensitive field denylist |
| [docs/sessions.md](./docs/sessions.md) | `(harness, session_id)` aggregation, TTLs, and `SessionStore` |
| [docs/hosts.md](./docs/hosts.md) | Host presets, process verification, and focus activation |
| [docs/pets.md](./docs/pets.md) | Skin discovery, `model-pets` contract, and security checks |
| [docs/settings.md](./docs/settings.md) | Native 3-tab Settings window and TTS trust confirmation |
| [docs/stage-v1.1.md](./docs/stage-v1.1.md) | Stage v1.1 31-row policy, persona bubbles/MCP, 26 VFX assets, collaboration choreography, and settings |
| [docs/stage060-optimization.md](./docs/stage060-optimization.md) | v0.6 reversible managed-pack Trash transaction, collapsible Settings lists, benchmark data, verification evidence, and GitHub research notes |
| [docs/menu.md](./docs/menu.md) | Menu bar icon, unified menu, single instance, and login item |
| [docs/stage.md](./docs/stage.md) | Stage projection, locomotion rules, and recall recovery |
| [docs/orca.md](./docs/orca.md) | Optional Orca bridge plugin protocol and error states |
| [docs/paseo.md](./docs/paseo.md) | Optional Paseo Phase 1 backend adapter, lease contract, overlap policy, and limitations |
| [docs/config.md](./docs/config.md) | `config.json` / `state.json` schema v2 and v1 migration |
| [docs/adapters.md](./docs/adapters.md) | `StageHelper` hook normalizer and loopback transport |
| [docs/release.md](./docs/release.md) | Standalone install, uninstall, `model-pets` manifest, and packaging |
| [docs/security.md](./docs/security.md) | Security architecture, HTTP route matrix, and audit guide |
| [docs/acceptance.md](./docs/acceptance.md) | Offline gates, standalone/Orca acceptance matrices, and gap rules |
| [docs/decisions-orca-pet-stage.md](./docs/decisions-orca-pet-stage.md) | v0.5.0 open-source improvement decisions, cross-track contracts, change catalog, and generic acceptance plan |

## Acknowledgments

Activity categories, cross-tool hook patterns, and procedural PCM alert waveform parameters draw inspiration from the MIT-licensed project [`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet). This repository contains zero CrossPet sprites or artwork.
