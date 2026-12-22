# StageHelper Hook Adapter & Transport

> Status: **Offline verified**. `StageHelper` runs the stateless seven-tool v2 event normalizer, local GUI host metadata resolver, secure token reader, and direct IPv4 loopback Bearer HTTP transport. `scripts/notify-stage.sh` is a thin wrapper executing the co-located `StageHelper` binary in the same directory. Live app integration, installer deployment (`install.sh` / `integrate-tools.py`), and real terminal/GUI hook tests are verified separately during runtime acceptance.

## Targets & Files

| File | Responsibility |
| --- | --- |
| `stage-app/Sources/OrcaPetStageCore/HookAdapter.swift` | Stateless stdin reader, JSON depth/event inspector, seven-tool v2 `Event` normalizer, GUI ancestor / env host resolver, `parent_session_id` env collector, `O_NOFOLLOW` token reader, POSIX loopback HTTP transport, legacy CLI parser, and `LoopbackHookDispatcher` |
| `stage-app/Sources/StageHelper/main.swift` | Headless executable entry point wired to `LoopbackHookDispatcher()` (ignores `SIGPIPE`, passes process environment, writes stdout/stderr safely, exits with contract code) |
| `stage-app/Tests/OrcaPetStageCoreTests/HookAdapterTests.swift` | Offline Swift Testing suite covering all 7 tools, v2 allowlist, host metadata guards, `parent_session_id` env priority/sanitization, token permissions, real loopback listener (`200` / `302` / `401` / refused), unclosed/delayed/early-close pipes, truncation, depth limits, idempotent joins, and secret redaction |
| `scripts/notify-stage.sh` | Thin wrapper that `exec`s co-located `${SCRIPT_DIR}/StageHelper`, with non-blocking fail-open stdout fallback if the binary is absent |
| `scripts/test-tools.sh` | Isolated offline integration suite staging co-located `bin/{notify-stage.sh,StageHelper}` against ephemeral loopback listeners (`200` + `302`), proxy trap env vars, fake `HOME`, and `integrate-tools.py` |

Zero AppKit or third-party dependencies are linked into `StageHelper`.

## Integration Interfaces

### Hook Installer & Handshake
- **Co-located binary layout**: Install `StageHelper` and `notify-stage.sh` in the same stable directory (for example `~/.local/share/orca-pet-stage/bin/`). `notify-stage.sh` strictly executes `${SCRIPT_DIR}/StageHelper` with no env-override hijack surface.
- **Generation handshake flag**: Pass `--connection-id <id>` on each installed hook command to associate incoming authenticated v2 events with the current `IntegrationPlan.expectedConnectionId`. Validated strictly (`1...128` chars, no slashes, whitespace, or control characters).
- **Example**: `StageHelper --codex-notify --connection-id <id>` or `notify-stage.sh --claude-hook --connection-id <id>`.
- **Missing binary behavior**: If `StageHelper` is absent beside `notify-stage.sh`, hook invocations still fail open (exit `0`, `{}` or `{"continue": true}` for Cursor `beforeSubmitPrompt` when passed on argv, empty stderr).

### App Host Binding & Focus Verification
- **Metadata emitted on v2 `POST /event`**:
  - `host_bundle`: Reverse-DNS macOS bundle ID only (never a harness slug such as `codex` or `claude-code`, never falls back to `com.stablyai.orca`).
  - `host_pid` & `host_started_at` (Unix epoch ms): Emitted **strictly as a validated pair** (`pid > 0`, `0 < started_at <= 2^53 - 1`, `record.pid == queriedPID`, and readable valid `Info.plist` bundle ID) only when discovered from a real local GUI `.app` ancestor via `libproc` (`proc_pidinfo(PROC_PIDTBSDINFO)` + `proc_pidpath`). If either value is missing/unknown/out-of-range, PID conflicts, or the enclosing `.app` bundle cannot be verified, **all** host fields (`host_bundle`, `host_pid`, `host_started_at`) are omitted without downgrading to a bundle-only binding and without re-inferring from `__CFBundleIdentifier` / `TERM_PROGRAM` (allowing temporary unbound visibility on the App side). Electron/macOS nested helpers under `/Contents/Frameworks/`, `/Contents/PlugIns/`, `/Contents/XPCServices/`, `/Contents/Helpers/`, and `/Contents/Library/` are skipped so the main app PID and start timestamp are reported.
  - Safe env hints (`__CFBundleIdentifier`, `TERM_PROGRAM` allowlist): Emit `host_bundle` only (no fabricated PID/start time).
  - Remote & multiplexer guards: `SSH_CONNECTION`, `SSH_TTY`, `SSH_CLIENT`, and `MOSH_CONNECTION` suppress all host metadata; `TMUX`, `STY`, `ZELLIJ`, `ZELLIJ_SESSION_NAME`, and `TERM_PROGRAM=tmux|screen` suppress env hints; `TERM_PROGRAM=vscode` with `CURSOR_TRACE_ID` is rejected as ambiguous.
- `HookHostMetadataResolver.resolve(overrideBundle:environment:processProvider:)` exposes the resolver for reuse or testing.

### Parent Session Attribution (`parent_session_id`)

To prevent nested sub-agents spawned inside an Orca agent PTY from appearing as duplicate standalone pets, `HookEventNormalizer` resolves `parent_session_id` using this strict priority order:

1. Explicit CLI flag `--parent-session-id <id>`.
2. Hook JSON payload field (`parent_session_id`, `parentSessionId`, `parent_conversation_id`, `parentConversationId`, `properties.parentID`, `properties.parent_session_id`, `properties.parentSessionId`).
3. Environment variable `ORCA_AGENT_SESSION_ID` (exact sanitized raw value, no extra prefix, matching the Orca plugin's `session_id` directly).
4. Environment variable `ORCA_TERMINAL_HANDLE` (only when `ORCA_AGENT_SESSION_ID` is absent or empty ASCII spaces).

Rules:
- Every candidate is strictly validated against `StageProtocol.maxIdentifierLength` (`128` chars): leading/trailing ASCII spaces are trimmed; control characters (ASCII C0/DEL, C1), bidi/invisible format characters, path separators (`/` and `\`), internal whitespace, and `"default"` are rejected.
- If `ORCA_AGENT_SESSION_ID` is present (non-empty after trimming ASCII spaces) but invalid, `parent_session_id` resolves to `nil` instead of masking the invalid value with `ORCA_TERMINAL_HANDLE`.
- Self-parenting (`parent_session_id == session_id`) is suppressed.
- Legacy CLI events with `source == "orca"` do not auto-fill `parent_session_id` from environment variables.
- `parent_session_id` is **never** guessed from `cwd` or merely detecting that Orca is running; when all four sources are absent, it remains omitted (`nil`).

### Runtime Wiring
- **Production dispatcher**: `StageHelper/main.swift` invokes `StageHelperRuntime.run(..., dispatcher: LoopbackHookDispatcher())` passing `ProcessInfo.processInfo.environment`.
- **Reusable core types**:
  - `HookToolMode` (`rawValue` matches `HarnessID.integrationKey` 1-to-1; `.harnessID` returns canonical `HarnessID`).
  - `HookHarnessResolver.resolve(raw:)` maps legacy aliases (`claude`, `claude_code`, `gemini`, `gemini_cli`, `dsh`, `deepseek_harness`, etc.) and isolates unknowns to `.external`.
  - `HookEventNormalizer.normalizeHook(...)`, `HookEventNormalizer.normalizeLegacyEvent(...)`, `HookEventNormalizer.resolveEnvironmentParentSessionId(environment:)`, `HookEventNormalizer.encodeEvent(_:)`.
  - `HookTokenReader.read(from:)` (`O_NOFOLLOW`, regular file, owner == `getuid()`, mode `& 0o077 == 0`, 32..256 chars `[0-9a-fA-F_-]`).
  - `LoopbackHookHTTPClient` (raw IPv4 `127.0.0.1` TCP socket, allowlisted `/event`, `/bubble`, `/interaction`, `0.5s` connect / `1.2s` total timeout, no DNS, no proxies, no redirect following).
  - `NoOpHookDispatcher` remains available for isolated unit tests.

### Paseo Adapter Corroboration & Overlap Safety

When an optional daemon adapter such as Paseo (`source: "paseo"`, `harness: "paseo"`) runs on the same host alongside standalone CLI hooks, `StageHelper` keeps standalone hooks independent and fail-open without any blanket environment kill switch:

- **Adapter endpoints (loopback only)**: The backend exposes `GET /adapters/capabilities`, `POST /adapters/register`, `POST /adapters/renew`, and `POST /adapters/release` under the same `Host` / `Origin` / `Sec-Fetch-Site` and bearer-token guards. `matching_key` is never exposed in `GET /state`, `GET /health`, logs, or disk files; helpers cache it only in memory after authenticated capability negotiation. See [docs/paseo.md](./paseo.md) for full request/response schemas.
- **Optional `provider_session_digest` corroboration**: On v2 `POST /event`, `StageHelper` may attach `provider_session_digest` (64-char lowercase hex HMAC-SHA256 of canonical length-delimited `["provider-session", canonicalProvider, rawProviderSessionId]` under `matching_key`). Raw provider session IDs and environment variables are never sent, and legacy payloads remain unchanged when unsupported.
- **No blanket env suppression**: Hooks never suppress solely based on `SUPPRESS_HOOKS=1`, `PASEO_AGENT_ID`, `PASEO_TERMINAL_ID`, workspace, cwd, PID, title, or provider name. Unverified provider overlap with an installed (or unknown-status) standalone hook conservatively defers to the standalone CLI (`adapter_provider` on Paseo events returns `200` `{ "ok": true, "accepted": false, "reason": "unverified_overlap_deferred_to_standalone" }`).
- **Fail-open claim arbitration**: Only a single fresh active lease carrying a certified claim matching `(harness.rawValue, provider_session_digest)` suppresses a standalone status event before ingest/handshake (`200` `{ "ok": true, "accepted": true, "suppressed": "adapter_claim" }`). First-event races, immediate standalone latching, and fail-open rules follow the canonical policy in [docs/paseo.md](./paseo.md#standalone-cli-overlap--corroboration) while preserving hook stdin, stdout JSON, exit `0`, and `say`/MCP behavior.

### Built-in Agent Persona Bubble (`stage.say`) & MCP stdio Server
- **CLI**: `StageHelper say --text '<persona line>' [--bot <id>] [--session <id>] [--turn <id>] [--tool <name>] [--quiet]` posts a v2 `POST /event` with `bubble_source: "agent_say"` and a sanitized 48-char `summary`. Default target is `deepseek-harness` (override with `--bot` or `ORCA_PET_STAGE_BOT`); any non-harness `--bot` value is treated as an Orca named Bot slug. Session defaults to `ORCA_PET_STAGE_SESSION_ID` → `ORCA_AGENT_SESSION_ID` → `ORCA_SESSION_ID`.
- **Wrapper**: `scripts/notify-stage.sh --say '<persona line>'` forwards to the co-located `StageHelper say --text ...` (same token/port env resolution).
- **Built-in MCP stdio**: `StageHelper mcp` runs a zero-dependency newline-delimited JSON-RPC 2.0 server exposing a single lightweight tool `stage_say` (`text: string`, optional `bot_id?: string`) with `initialize`, `tools/list`, and `tools/call`. It reuses the same loopback `/event` delivery (`AgentSay.swift`), so no external tool or runtime is required.
- **Settling semantics**: the persona bubble stays pinned while the turn is `working` (120s safety watchdog), and only a `done`/`failed` event starts its dwell countdown (>= 8s). Optional TTS remains backward compatible: it never stacks a duplicate subtitle or hijacks a suspended `agent_say` bubble.
- **TTS is optional**: built-in persona bubbles render with `Voice: Off`; no speech engine or plugin is required. Enabling System/Custom voice keeps persona, TTS, and asking bubbles on separate priorities so speech never overwrites a suspended persona line or an active `asking` state.

```bash
# Direct helper (stable installed path)
~/.local/share/orca-pet-stage/bin/StageHelper say --text '收到，正在处理。' --bot my-bot --session sess-01 --turn turn-03

# Wrapper at the same stable path
~/.local/share/orca-pet-stage/bin/notify-stage.sh --say '收到，正在处理。'
```

Minimal MCP client entry (stdio, newline-delimited JSON-RPC 2.0):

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

`stage_say` arguments: `{ "text": "一句自然的角色台词", "bot_id": "optional-bot" }`. The server handles `initialize`, `tools/list`, and `tools/call`; malformed JSON-RPC requests return structured JSON-RPC errors without crashing.

## Event Protocol v2 Alignment (`docs/events.md`)

`HookEventNormalizer` encodes `StageContracts.Event` directly, guaranteeing compile-time exclusion of all `StageProtocol.forbiddenSensitiveFieldNames` (`prompt`, `message`, `last_assistant_message`, `last-assistant-message`, `transcript`, `tool_input`, `tool_output`, `args`, `arguments`, `stdout`, `stderr`, `cwd`, `full_path`, `env`, `command`, `token`, `authorization`, `api_key`, `secret`).

- **Protocol constants**: Reuses `StageProtocol.eventVersion` (`2`), `defaultPort` (`19882`), `maxPayloadBytes` (`262144`), `maxEventIdLength` (`128`), `maxIdentifierLength` (`128`), `maxBasenameLength` (`64`), `maxDisplayNameLength` (`48`), `maxBundleIdLength` (`128`), `maxSafeJSONInteger` (`2^53 - 1`), and `allowHostFallbackToOrca` (`false`).
- **Stateless emission**: Zero turn files, zero temp dirs, zero `flock`, zero `tool_count` / `big_task` / `proud` synthesis. `tool_count` and `big_task` are sent only when explicitly supplied upstream or via CLI flags.
- **No fabricated asking or session**:
  - Missing `session_id` is omitted so the App performs anonymous fallback (`docs/events.md` §4).
  - `Notification` emits `asking` only for structured asking `notification_type` values (for example `permission_prompt`, `elicitation_dialog`, `ToolPermission`); `auth_success`/`info` emit `working`/`thinking`, `idle_prompt` emits `idle`, and ambiguous notifications without `notification_type` are ignored.
  - Completing an asking tool (`PostToolUse` on `AskUserQuestion`) downgrades activity to `thinking` instead of re-emitting `asking`.
- **Upstream fields extracted when present**: `event_id` (else fresh `evt_<uuid>`), `occurred_at_ms` (else current wall clock ms), `seq` (including `invocationNum`), `session_id` (including Codex `thread-id`), `turn_id` (including Codex `turn-id` and Cursor `generation_id`), `call_id` (tool events only), `parent_session_id` (see priority above), `cwd_basename` (prefix discarded; rejects `.`, `..`, `/`, `\`, control chars, `~`, and bare `/Users/<name>` or `/home/<name>`).
- **Orca namespacing**: Non-Orca hook events always emit `source = "hook"` and omit `bot`. Legacy CLI emits `source = "orca"` and `bot` only when `--source` is `orca` / `orca-plugin` / `orca_plugin`.

## Per-Tool Stdout & Exit Contracts

| Tool mode | Canonical `harness` | CLI flag | Stdout contract | Exit code | Official reference |
| --- | --- | --- | --- | --- | --- |
| `claude` | `claude-code` | `--claude-hook [state]` | Empty | `0` | https://github.com/anthropics/claude-code |
| `codex` | `codex` | `--codex-notify [state \| json-arg]` | Empty | `0` | https://github.com/openai/codex |
| `antigravity` | `antigravity` | `--antigravity-hook [event]` | `{}` | `0` | Local contract (`PreInvocation`/`PostToolUse`/`Stop`) |
| `cursor` | `cursor` | `--cursor-hook [event]` | `{"continue": true}` for `beforeSubmitPrompt`; `{}` otherwise | `0` | Cursor Agent Hooks contract |
| `gemini` | `gemini-cli` | `--gemini-hook [event]` | `{}` | `0` | https://github.com/google-gemini/gemini-cli |
| `dsh` | `deepseek-harness` | `--dsh-hook [event]` | Empty | `0` | https://github.com/deepseek-ai/deepseek-harness |
| `opencode` | `opencode` | `--opencode-hook [event]` | Empty | `0` | https://github.com/anomalyco/opencode |

Legacy `--bubble` and `--handoff` continue posting to `/bubble` and `/interaction` over the same fixed loopback Bearer client (exit `0` with `--quiet`/`--best-effort`, exit `1` on delivery/token failure in strict mode, exit `2` on syntax errors).

## Security & Transport Guarantees

- **Loopback only**: Connects directly to IPv4 `127.0.0.1:<port>` via `AF_INET` TCP socket (zero DNS resolution).
- **No proxies / no redirects**: Ignores `http_proxy`, `https_proxy`, `ALL_PROXY`, and system proxy settings; rejects all non-2xx responses including `301`/`302`/`303`/`307`/`308`.
- **Short timeouts & fail-open**: Stdin reads (`poll(2)`): `350ms` initial / `120ms` chunk / `550ms` total / `256 KiB` cap / depth `32` cap. HTTP transport: `0.5s` connect / `1.2s` total timeout. Hook modes always exit `0` with empty stderr.
- **Secure token read**: `O_NOFOLLOW`, `S_ISREG`, `st_uid == getuid()`, `(st_mode & 0o077) == 0`, `32...256` chars `[0-9a-fA-F_-]`, max `512` bytes.
- **Zero sensitive output**: Static parser errors, `Bearer` and home-path redaction on strict runtime errors, redacted `CustomStringConvertible` descriptions.

## GitHub Research & Reuse Decisions

Searched with generic keywords via `gh search`:

- Official vendor repositories:
  - https://github.com/anthropics/claude-code — Claude Code hook lifecycle reference
  - https://github.com/openai/codex (`Apache-2.0`) — Codex CLI hook lifecycle reference
  - https://github.com/google-gemini/gemini-cli (`Apache-2.0`, `docs/hooks/reference.md`) — Gemini CLI hook stdout contract reference
  - https://github.com/anomalyco/opencode (`MIT`) — OpenCode plugin event reference
  - https://github.com/deepseek-ai/deepseek-harness (`MIT`) — DeepSeek Harness reference
- macOS `libproc` (`PROC_PIDTBSDINFO`) Swift references:
  - https://github.com/microsoft/Procexp-Mac (`Sources/ProcexpModel/ProcessLifetime.swift`) and https://github.com/jamf/aftermath (`processes/Pids.swift`, `processes/Processes.swift`) — Referenced for standard `proc_pidinfo`/`PROC_PIDTBSDINFO` usage on macOS; implemented minimal `DarwinProcessProvider` directly with zero added dependency.
- `TERM_PROGRAM` / terminal bundle ID references:
  - https://github.com/ohmyzsh/ohmyzsh (`plugins/bgnotify/bgnotify.plugin.zsh`) and https://github.com/raycast/extensions (`extensions/agent-inbox/src/core/terminal.ts`) — Referenced for common macOS terminal identifiers (`Apple_Terminal`, `iTerm.app`, `ghostty`, `WarpTerminal`, etc.).
- Networking / CLI libraries evaluated and **not adopted**:
  - https://github.com/apple/swift-argument-parser (`Apache-2.0`) — Kept zero external dependencies and exact legacy/fail-open parsing.
  - https://github.com/apple/swift-nio (`Apache-2.0`) — Too heavy for a fast short-lived hook CLI; raw POSIX IPv4 loopback sockets give strict zero-DNS, zero-proxy, zero-redirect guarantees with instant startup.
  - https://github.com/openclaw/openclaw — Surveyed `URLSession` `connectionProxyDictionary`/`willPerformHTTPRedirection` pattern; chose direct POSIX `127.0.0.1` socket to eliminate proxy/CFNetwork/DNS overhead completely.
  - https://github.com/yuriteixeira/agent-notifier (`GPL-3.0`) — License mismatch.
  - https://github.com/hamzafer/cursor-hooks (`MIT`) and https://github.com/CorridorSecurity/hookshot — Cursor `beforeSubmitPrompt` `{"continue": true}` code-search reference.

## Verification Scope vs. Unverified Items

- **Offline verified**: Swift unit tests (`HookAdapterTests`, `ContractTests`, `MigrationTests`, `OrcaPetStageCoreTests`), isolated `test-tools.sh` with co-located `bin/{notify-stage.sh,StageHelper}`, ephemeral loopback `200`/`302` listeners, proxy trap env vars, fake `HOME`, `shellcheck`, and `integrate-tools.py` offline matrix.
- **Not verified offline (requires live runtime acceptance)**:
  - Real `install.sh` deployment into `~/.local/share/orca-pet-stage/bin/`
  - Live `OrcaPetStage.app` ingestion, `HostBinding` focus/jump validation, and Codex `/hooks` trust handshake
  - Real interactive terminal sessions across Ghostty, iTerm2, Warp, Terminal.app, VS Code, Cursor, SSH, and tmux
