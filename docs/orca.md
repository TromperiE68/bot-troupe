# Orca Bridge Plugin (v0.5.0)

`plugin/` is a slim, optional Orca v2 bridge plugin for **Bot Troupe** (formerly **AI Pet Stage**). The native macOS app (`OrcaPetStage.app`, display name **Bot Troupe** / legacy **AI Pet Stage**) is the sole writer of local configuration and the single owner of `(harness, session_id)` aggregation.

The plugin does **not** install itself, auto-approve permission fingerprints, write configuration files, or aggregate sessions across panes.

---

## Responsibilities

- **Read-only minimal permissions (`orca-plugin.json`)**: Declares only `workspace:read` and `agent:read`, four non-blocking `onError: "pass"` hooks (`agent.tool.before`, `agent.tool.after`, `agent.prompt.before`, `terminal.send`), one jump command (`bot-pet-stage.openSettings`), one status bar item (`pet-stage-status`), and one panel (`pet-stage`).
- **Removed in v0.5.0**: All general management/engineering controls (`Host Mode`, `Dock`, `Trigger`, `Click Voice`, `Keep All`, `Sound`, `Edge Peek`, `Collab`, `Fullscreen Hide`, `Option Click-Through`, `Code Workspaces`, `Skins`, `Unpin`, `Show`, `Reset Positions`, `Demo`, `Refresh`), old commands (`toggle`, `resetPositions`, `demo`, `clear`), and all writes to `/config`, `/reset-positions`, `/pet/action`, `/simulate`, or `/reload`.
- **Single status card (`src/panel.tsx`)**:
  - Displays runtime status (`Running`, `Paused`, `Disabled`, or persistent offline/error state), connected harness count, and active session count.
  - Provides **Open Pet Settings** (`POST /ui/open-settings`, empty body).
  - Provides **Split Orca bots** toggle (`POST /orca/presentation`, boolean intent only) to split named Orca bots or merge them into one pet.
  - Errors persist until recovery (no auto-dismiss timer).
- **Multi-named Orca Bot mapping**: Maps only Orca named Bot workspaces (`~/.orca/bots/<id>` with a regular `bot.json` file and a verified directory path; excludes `group-*` and non-bot code repositories).
- **Cross-bot handoffs** belong to the desktop `OrcaInboxAdapter`. It polls `orca orchestration inbox --limit 100 --json` and resolves ownership with concise `worker-list`, `run-list` and Bot metadata. It never requests `--full`. Concise stdout still briefly contains a 200-character body preview in memory. The decoder skips that field entirely, so previews never enter events, logs, diagnostics, storage or outgoing requests. When sequence numbers are absent, the first successful poll anchors a bounded in-memory ID window. New IDs use first observation time. Only a numeric sequence cursor persists. Worker and run lists without coordinator metadata cannot establish ownership on their own. Unresolved endpoints are dropped. Switch to metadata-only output when the CLI supports it. The plugin filters status summaries and never infers handoffs from commands or prompts.
- **Non-blocking hooks & bounded delivery (`src/worker.ts`)**: Pass-through hooks call `next(event)` synchronously **first**, then enqueue fire-and-forget work onto a bounded queue (`maxQueue = 64`, `maxInFlight = 4`, `timeout = 1000 ms`, priority order `asking > terminal (done/failed/idle) > normal (working/sync)` so terminal bursts never evict `asking`). Queued events freeze `connection_id` at creation time and purge queued items bound to a disconnected or superseded `connection_id` whenever `GET /state` drops offline or rotates `connection_id`.
- **Loopback-only auth**: Strictly allows `http://127.0.0.1:<port>`, `http://localhost:<port>`, and `http://[::1]:<port>` with `redirect: "manual"`, rejects symlinked or oversized `auth.token` files, reads the token from `$ORCA_PET_STAGE_TOKEN_PATH` or `$HOME/.local/share/orca-pet-stage/auth.token`, and reloads `auth.token` **at most once** on HTTP `401` (never on `403`).

---

## Wiring Contract for App & HTTP Integration

All routes require loopback `Host` / `Origin` / `Sec-Fetch-Site` guards and `Authorization: Bearer <token>` matching the `0600` local token file.

### 1. `GET /state` (Redacted v2 Summary)

The plugin accepts either the full v2 `Snapshot` (`StageContracts.swift`) or a slimmed summary containing these fields:

| Field | Type | Required | Purpose |
| --- | --- | --- | --- |
| `schema_version` | `2` | Yes | Missing/other values produce `incompatible` (number `!= 2`) or `port_conflict`. |
| `ok` | `boolean` | Optional | When present and `false`, treated as `port_conflict`. |
| `runtime_state` | `"running" \| "paused" \| "disabled"` | Yes | Drives status badge (paused keeps card actions enabled). |
| `language` | `"en" \| "zh"` | Optional | Card localization. |
| `connected_harness_count` | `integer >= 0` | Yes | Verified connected Harness count. |
| `total_active_sessions` | `integer >= 0` | Yes | Total active session count across Harnesses. |
| `has_any_asking` | `boolean` | Optional | Highlights status badge/bar in warning tone. |
| `orca_split_named_bots` | `boolean` | Yes | Authoritative state of the Orca split/merge switch. |
| `orca_connection` | `HarnessConnectionSnapshot` | Optional | Direct Orca connection status (`state`, optional `connection_id`). |
| `harnesses` | `HarnessSnapshot[]` | Optional | Fallback lookup for `harnesses.find(h => h.harness === "orca")?.connection`. |

The plugin never exposes `sessions`, `cwd_basename`, `config_path_display`, or `connection_id` to `panel.tsx`.

### 2. `POST /ui/open-settings` (Empty Body)

- Request: `POST /ui/open-settings` with **0-byte empty body** and no `Content-Type` header.
- Response: `204 No Content` or `200 OK` JSON (`{ "ok": true }`). Returning `{ "ok": false }` or non-2xx displays a persistent error in the card until a retry succeeds or the stage reconnects.
- App wiring: opens and focuses the native Settings window on the default tab.

### 3. `POST /orca/presentation` (Boolean Intent Only)

- Request: `POST /orca/presentation` with JSON `{ "orca_split_named_bots": true | false }` (strictly one boolean field; no other config fields).
- Response: `204 No Content` or `200 OK` JSON (`{ "ok": true, "orca_split_named_bots": <bool> }`). The plugin immediately re-reads `GET /state` so the App stays the single source of truth.
- App wiring: validate the single boolean field, persist via `ConfigStore` in-process, and call `SessionStore.setOrcaSplitNamedBots(_:context:)`.

### 4. `POST /event` (Strict v2 Lifecycle Events & Legacy Non-Handshake Paths)

- **Live session lifecycle events** (from `agent.status.changed`, `agent.tool.before`, and `/compact` prompts) send strict v2 `StageEventV2` payloads (`v: 2`, `type: "agent.status"`, `source: "orca"`, `harness: "orca"`, `event_id`, `occurred_at_ms`, `state`, `bot`, `host_bundle: "com.stablyai.orca"`, plus optional `session_id`, `turn_id`, `seq`, `activity`, `display_name`, `call_id`, `parent_session_id`, `outcome`, `tool_count`, `big_task`, `connection_id`).
  - Raw tool names, prompts, tool arguments/outputs, directory paths, `workspace_id`, and `async_ask_ts` are never sent.
  - **`summary` field & TTS decoupling**: The `summary` field passed by the Orca plugin to `POST /event` only forwards the sanitized, truncated task title (`MAX_EVENT_SUMMARY_LEN = 40`, generic/bot-name titles dropped; for `asking` tool events, a sanitized short question/prompt summary capped at 40 chars). It never carries chat bodies or TTS output. The single standard, zero-external-dependency interface for a Bot to independently emit a short summary or persona bubble is `StageHelper say` / built-in stdio MCP `stage_say` (`StageHelper mcp`), which connects directly to the local stage without depending on any TTS service. Voice playback (TTS) is a completely optional, independent add-on and is off by default; when TTS is offline, uninstalled, or failing, there is zero impact on bubbles or any core desktop pet functionality.
  - `session_id` preserves sanitized raw IDs without private prefixes to support nested sub-agent deduplication: priority is `agentSessionId` -> `sessionId` (matching `ORCA_AGENT_SESSION_ID`, e.g. 36-char UUID) -> `terminalHandle` -> `terminalId` (matching `ORCA_TERMINAL_HANDLE`), falling back to `pane:<id>` or `ws:<id>` only when none of those are present. When `StageHelper` reads `ORCA_AGENT_SESSION_ID` or `ORCA_TERMINAL_HANDLE` from a child PTY and emits `parent_session_id`, `SessionStore` can fold the child event under the matching Orca session.
  - Nested deduplication depends on the host Orca exporting `ORCA_AGENT_SESSION_ID` / `ORCA_TERMINAL_HANDLE` into child PTY environments. `agentSessionId`, `terminalHandle`, and `parentSessionId` / `parent_session_id` are not yet declared in Orca Host API 1.10 typings for `agent.status.changed`, so the plugin reads them defensively when present and never fabricates them.
  - `parent_session_id` is forwarded only when explicitly supplied by a trusted host payload (`parentSessionId` / `parent_session_id`) and never equals `session_id`.
  - `host_pid` and `host_started_at` are intentionally omitted because the worker runs in a separate Node.js process, not the Orca GUI process.
  - Provisional terminal-ID cleanup (`state: "idle"` when a real `agentSessionId` / `sessionId` takes over a non-asking terminal) omits `connection_id`.
- **Handshake alignment with `SessionStore`**:
  - Server-side caller must attach `EventProvenance.authenticatedOrcaPlugin` after verifying loopback auth.
  - The plugin only reads `connection_id` from `GET /state` when `connection.state` is `"pending_handshake"` or `"connected"`, clears it immediately on `"not_connected"` / `"error"` / offline, and never invents or reuses a stale `connection_id`.
- **Non-handshake legacy paths**:
  - `type: "sync"` (reconcile from `agents.list`): sends the round start time as top-level `occurred_at_ms` and one entry per active session (`bot`, `display_name`, `session_id`, `state`, `occurred_at_ms`) with no `v: 2`, no `connection_id`, no `message`, and no cross-session aggregation. Only complete rounds with verified workspace membership publish `complete: true`.
  - `type: "workspace.changed"`: sends `source: "orca"`, `bot`, optional `display_name`, and `occurred_at_ms` with no `v: 2`, no `connection_id`, and no paths/workspace IDs.
  - The plugin does not call `POST /interaction`. HTTP clients can supply `source`, `event_id` and `occurred_at_ms`. IDs are scoped by source. Expired events and requests containing `summon` are rejected.
  - Voice/TTS events are not emitted by this plugin. Together with `SessionStore.applySync` and `applyInteractionSummary`, neither member sync nor handoffs/speech can trigger a handshake or overwrite `asking`.

---

## Error Diagnostics

| `errorKind` | Trigger | Card / Status Bar Behavior |
| --- | --- | --- |
| `auth_failed` | HTTP `401` (after one token reload retry) or `403`, or symlinked/invalid token | Persistent danger error until valid `GET /state` succeeds. |
| `port_conflict` | HTTP `404`, `3xx` redirect, empty `/state`, invalid JSON, or missing v2 schema | Persistent warning error until valid `GET /state` succeeds. |
| `incompatible` | Valid JSON with numeric `schema_version !== 2` | Persistent warning error asking to update the app. |
| `unreachable` | Network failure, timeout (`1000 ms`), non-loopback URL, invalid port, or `5xx` | Persistent warning error until `GET /state` recovers. |

---

## Verification (Offline & Isolated)

No installation, live hooks, or real user config are touched during offline verification:

```sh
orca plugin types orca-pet-stage/plugin
orca plugin validate orca-pet-stage/plugin --json
orca plugin test orca-pet-stage/plugin
orca plugin check orca-pet-stage/plugin --json
```

### Reproducible TypeScript Type Check (CI / Release)

The Orca-generated `.orca/types/tsconfig.json` sets `"typeRoots": ["."]` and `"types": ["orca", "orca-host", "orca-frame", "orca-worker", "orca-services", "orca-testing"]`, which blocks `./node_modules/@types/node` and causes `TS2591` on `node:*` imports and `process` in `worker.ts` / `worker.test.ts` even when `@types/node` is present. `plugin/tsconfig.json` overrides `typeRoots` to include `./node_modules/@types` and `types` to include `"node"` alongside all six official Orca type packages (keeping strict checking intact, zero stubs, zero generated-file edits, and zero runtime dependencies). Note: if a future Orca CLI adds another package under `.orca/types/`, add it to `plugin/tsconfig.json`'s `types` array (TypeScript replaces arrays across `extends`).

Verified offline with pinned dev tool versions `typescript@7.1.2` and `@types/node@26.6.12` (no `package.json` or `node_modules/` committed; `.gitignore` already ignores `.orca/` and `node_modules/`):

```sh
# 1) Stage a clean isolated copy (or run directly inside plugin/ in an ephemeral CI checkout).
CLEAN="$(mktemp -d)"
trap 'rm -rf "$CLEAN"' EXIT
cp -R orca-pet-stage/plugin "$CLEAN/plugin"
orca plugin types "$CLEAN/plugin"

# 2) Provide standard dev type dependencies at plugin/node_modules (no global install, no --save).
#    In CI or when uncached:
npm --prefix "$CLEAN/plugin" install --ignore-scripts --no-save typescript@7.1.2 @types/node@26.6.12
#    (When reusing a local cache offline, copy or link both node_modules/@types/node and its sibling node_modules/undici-types into "$CLEAN/plugin/node_modules/".)

# 3) Run tsc directly against plugin/tsconfig.json (no wrapper/extending tsconfig).
"$CLEAN/plugin/node_modules/.bin/tsc" -p "$CLEAN/plugin/tsconfig.json" --noEmit
```

Note that `orca plugin test` and `orca plugin check` validate mocked host/panel behavior offline; end-to-end live verification against the running macOS app requires the app HTTP routes to be wired and manual user approval.

---

## GitHub References Checked

Generic `gh search` queries were run before rewriting the bridge:

- [`stablyai/orca-plugins`](https://github.com/stablyai/orca-plugins) — Official Orca plugin marketplace checked for plugin manifest and worker conventions (no external code adopted; zero new dependencies added).
- [`stablyai/orca`](https://github.com/stablyai/orca) — Official Orca host repository checked via search; local typings generated by `orca plugin types` remain the authoritative API surface.
