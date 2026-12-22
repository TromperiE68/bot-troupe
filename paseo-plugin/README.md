# Bot Troupe Stage Bridge (Paseo Server Plugin)

Standalone, open-source, server-only Paseo plugin (`bot-troupe-stage-bridge`) that forwards sanitized agent lifecycle events to Bot Troupe Stage over loopback HTTP (`127.0.0.1`).

## Features

- **Zero external runtime dependencies**: Uses Node built-in modules only (`node:crypto`, `node:fs`, `node:http`, `node:os`, `node:path`).
- **Dual-version Paseo support (`>=0.22.2`)**:
  - **Paseo M (`main`)**: Starts directory and workspace subscriptions immediately when `server.paseo` is provided at activation (full cold-start recovery).
  - **Paseo R (`v0.22.2` / `v0.22.3`)**: Captures `context.paseo` lazily on the first eligible notification hook via `server.addHook(...)` and cleans up owned subscriptions via the cleanup function returned from the default-exported `contribute(server)` function without disposing the host API.
- **Notification-only hooks**: Registers only `agent.create.after`, `agent.turn.before`, `agent.turn.after`, `agent.permission.after`, `agent.close.after`, and `agent.archive.after`. Never registers blocking `agent.permission.before`, `agent.message.before`, or `agent.open.before`.
- **Privacy & security by design**:
  - Never emits `title`, `display_name`, `cwd`, `cwd_basename`, `summary`, prompts, error text, metadata, `bot`, or `parent_session_id`.
  - Validates the Stage bearer token file (`lstatSync`, regular file, no symlink, current UID, private `0600` mode).
  - Sends requests strictly to `127.0.0.1:<port>` with `Host: 127.0.0.1:<port>`, no redirects, and bounded per-actor FIFO queueing.

## Configuration

Configured via environment variables (Paseo `0.22.2`/`0.22.3` manifests do not declare a `settings` JSON schema; zero-dependency runtime avoids importing `zod`):

| Environment Variable | Default |
| --- | --- |
| `ORCA_PET_STAGE_PORT` | `19882` |
| `ORCA_PET_STAGE_TOKEN_PATH` | `~/.local/share/orca-pet-stage/auth.token` |

## Offline Verification

Requires Node.js >= 22.6 (with native TypeScript strip-types support). No `npm install` is needed.

```sh
cd orca-pet-stage/paseo-plugin
npm test
```

## Phase 1 Boundaries

- One independent Paseo Stage entity (`source: "paseo"`, `harness: "paseo"`).
- Parent-child labels (`paseo.parent-agent-id`) are tracked internally in memory for Phase 2 and not sent over Phase 1 wire payloads.
- Uncertified provider claims are sent with `certified: false` so the Stage backend can apply its conservative standalone-hook overlap policy.
