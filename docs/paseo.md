# Paseo Adapter (Phase 1)

`paseo-plugin/` is an optional, server-only Paseo plugin that connects **AI Pet Stage** to a local Paseo daemon over authenticated loopback HTTP. **AI Pet Stage** works standalone with zero Orca dependency: you can run Paseo without Orca, Orca without Paseo, or both together on the same Mac.

Phase 1 introduces `paseo` as a first-class backend wire identity (`EventSource.paseo` / `HarnessID.paseo`) with lease-based multi-instance arbitration and zero frontend UI changes. All active agents tracked by a Paseo adapter appear under one aggregate Paseo stage entity whose badge counts concurrent `working` and `asking` sessions.

---

## Architecture Overview

- **First-class wire identity**: `EventSource.paseo` and `HarnessID.paseo` are separate from `HarnessID.sevenTools` (the 7 CLI hook tools), `orca`, and `external`.
- **Server-only plugin + SDK directory subscription**: The plugin pairs lightweight notification hooks (to capture short turns and typed outcomes) with the Paseo SDK directory subscription (`api.agents.list({ subscribe: {} })`) to reconcile long turns, multi-permission sets, removals, and reconnects.
- **No blocking hooks**: Blocking gates (`agent.permission.before` and `agent.message.before`) are never registered. Permission state is derived from `pendingPermissions` (with `permission.after` only as a refresh hint).
- **Zero Orca dependency**: Registration, leases, event ingestion, and session tracking never probe Orca, never require Orca CLI/app/plugin installation, and never touch `POST /sync` (which remains strictly Orca-only).
- **Zero frontend changes in Phase 1**: The app projects active Paseo sessions into a single aggregate Paseo stage entity using existing fallback assets and badge rules.

---

## Installation & Setup

### Requirements

- **AI Pet Stage** (`OrcaPetStage.app`) running locally on macOS 13+ (no Orca required).
- **Paseo** `>= v0.22.2` on the same host (see [Version Differences](#version-differences--honest-limitations) below for lazy vs eager startup behavior).
- Explicit plugin opt-in inside Paseo settings (Paseo treats server plugins as trusted local code and keeps them disabled until enabled by the user).

### Install & Enable

1. Start **AI Pet Stage** so its loopback HTTP listener (`127.0.0.1:19882` by default) and `0600` bearer token (`~/.local/share/orca-pet-stage/auth.token`) are active.
2. Enable plugins in Paseo settings.
3. Install the server-only plugin package from your local checkout or release artifact:

   ```bash
   paseo plugin install <path-to-paseo-plugin>
   ```

4. No Orca installation, Orca plugin, or standalone CLI hook is required when running Paseo-only.

### Optional Configuration

The plugin connects strictly to IPv4 loopback (`127.0.0.1`) with no DNS lookups, redirects, or proxy usage. Because Paseo `0.22.2`/`0.22.3` strips unknown manifest keys such as `settings` and the plugin keeps zero external runtime dependencies, configuration uses environment variables:

| Environment variable | Default | Notes |
| --- | --- | --- |
| `ORCA_PET_STAGE_PORT` | `19882` | Must match the running AI Pet Stage loopback port. |
| `ORCA_PET_STAGE_TOKEN_PATH` | `~/.local/share/orca-pet-stage/auth.token` | Regular non-symlink file, owned by current UID, mode `0600` (`mode & 0o077 == 0`). |

- Same-host MVP only: inside a remote Paseo daemon, `127.0.0.1` resolves to that remote host, not your local Mac.
- Tokens are never placed in CLI argv, logs, diagnostics, or agent environments.

---

## Wire & Lease Contract

All adapter routes are loopback-only and enforce standard `SecurityCore` checks (`Host`, `Origin`, `Sec-Fetch-Site`, `Authorization: Bearer <token>` or `X-Orca-Pet-Token`, `Content-Type: application/json` for POST bodies, size cap). `matching_key` and lease secrets are **never** exposed in `GET /state`, `GET /health`, logs, or diagnostics.

### Adapter Registry Endpoints

The backend indexes adapter leases in a dedicated registry keyed by `(source, instance_id)` with lookup by opaque `connection_id` (never a singleton Paseo slot).

#### `GET /adapters/capabilities`

Returns server epoch, installation-scoped matching key (for optional `StageHelper` digest corroboration), supported adapters, and overlap policy:

```json
{
  "ok": true,
  "v": 1,
  "server_epoch": "<opaque-process-epoch>",
  "matching_key": "<64-char-hex-installation-scoped-key>",
  "matching_algorithm": "hmac-sha256-tuple-v1",
  "supported_adapters": ["paseo"],
  "certified_overlap_providers": [],
  "overlap_policy": "conservative_standalone_on_unverified"
}
```

#### `POST /adapters/register`

Registers one writer process for a `(source, instance_id)` profile.

Request:

```json
{
  "v": 1,
  "source": "paseo",
  "instance_id": "<1..128 opaque stable profile id>",
  "writer_nonce": "<16..128 random hex per writer process>",
  "capabilities": ["directory_v1", "hooks_v1"]
}
```

Semantics:

- Same `(source, instance_id, writer_nonce)` while the lease is live is idempotent (returns the same `connection_id`, `generation`, and refreshed expiry).
- Different `writer_nonce` while another lease for `(source, instance_id)` is live returns `409` `{ "ok": false, "error": "writer_conflict" }`.
- An expired or revoked previous lease permits a new registration with an incremented `generation` and a new opaque `connection_id`.

Response `200`:

```json
{
  "ok": true,
  "v": 1,
  "source": "paseo",
  "instance_id": "<echo>",
  "connection_id": "<opaque-adapter-conn-id>",
  "generation": 1,
  "lease_duration_ms": 30000,
  "renew_interval_ms": 10000,
  "server_epoch": "<opaque-process-epoch>",
  "matching_key": "<64-char-hex>",
  "supported_features": ["directory_v1", "hooks_v1", "claim_arbitration_v1"]
}
```

#### `POST /adapters/renew`

Extends the lease by `30000 ms` (recommended renewal interval `10000 ms`), reconciles active sessions owned **only** by this `(source, instance_id)` (dropping owned sessions omitted from `active_session_ids` without touching other instances), refreshes claims, and evaluates overlap policy per provider.

Request:

```json
{
  "v": 1,
  "source": "paseo",
  "instance_id": "<id>",
  "connection_id": "<conn-id>",
  "writer_nonce": "<nonce>",
  "active_session_ids": ["paseo_s_..."],
  "claims": [
    {
      "session_id": "paseo_s_...",
      "agent_id_digest": "<64-hex>",
      "provider": "claude-code",
      "provider_session_digest": "<64-hex>",
      "certified": false
    }
  ]
}
```

- Unknown `connection_id` or mismatched `(source, instance_id, writer_nonce)` returns `409` distinguishing `lease_revoked`, `lease_expired`, and `writer_conflict`.

Response `200`:

```json
{
  "ok": true,
  "connection_id": "<conn-id>",
  "generation": 1,
  "lease_duration_ms": 30000,
  "reconciled_dropped": 0,
  "overlap_diagnostics": [
    {
      "provider": "claude-code",
      "action": "suppress_paseo_unverified_overlap",
      "reason": "standalone_hook_installed_and_provider_unverified"
    }
  ]
}
```

#### `POST /adapters/release`

Marks the lease explicitly `revoked` (distinct from expiry) and immediately clears all sessions and claims owned by this `(source, instance_id)`.

Request:

```json
{
  "v": 1,
  "source": "paseo",
  "instance_id": "<id>",
  "connection_id": "<conn-id>",
  "writer_nonce": "<nonce>"
}
```

Response `200`: `{ "ok": true, "revoked": true, "cleared_sessions": 0 }`.

---

### `POST /event` v2 Contract for Paseo

Strict pair validation applies on v2 events:

- `source == "paseo"` **must** have `harness == "paseo"`, and `harness == "paseo"` **must** have `source == "paseo"`. Mismatches return `400 invalid_source_harness_pair`.
- Legacy v1 unknown-source fallback never maps arbitrary strings to `paseo`, and non-Paseo transports cannot impersonate `source: "paseo"`.
- `POST /sync` remains strictly Orca-only and rejects `paseo`.

Example payload:

```json
{
  "v": 2,
  "type": "agent.status",
  "source": "paseo",
  "harness": "paseo",
  "connection_id": "<from /adapters/register>",
  "session_id": "paseo_s_<hex32>",
  "turn_id": "paseo_t_<hex32>",
  "seq": 1,
  "event_id": "paseo_e_<hex32>",
  "occurred_at_ms": 1797927700000,
  "state": "working",
  "outcome": "success",
  "adapter_provider": "claude-code"
}
```

Field and enforcement rules:

- `outcome` is included **only** on terminal or cancellation transitions (`done` -> `success`, `failed` -> `failure`, `idle` on cancel -> `cancellation`).
- `turn_id` and `seq` are included for turn-scoped transitions; omitted or generation-scoped for close/archive.
- `adapter_provider` is an optional canonical provider string (`[a-z0-9_-]{1,48}`), permitted only when `source == "paseo"`, allowing per-event conservative overlap enforcement.
- **Forbidden in Phase 1 Paseo events**: `bot`, `display_name`, `parent_session_id`, `summary`, `cwd_basename`, `host_bundle`, and `host_pid`.
- Missing, unknown, expired, or revoked `connection_id` on `source: "paseo"` returns `409` (`missing_connection_id`, `lease_expired`, or `lease_revoked`) **before** deduplication.
- If a `POST /event` references a `session_id` currently owned by a different live adapter instance, the backend returns `409` `{ "ok": false, "error": "session_owner_conflict" }`. Clients must drop **only** that conflicting event without re-registering or clearing unrelated actors' queues.
- If `adapter_provider` has an installed (or unknown-status) standalone CLI hook and is not in `certified_overlap_providers`, the backend returns `200` `{ "ok": true, "accepted": false, "reason": "unverified_overlap_deferred_to_standalone" }`.
- Always inspect `accepted` and `error` even on HTTP `200`. On `401`, reload the token file at most once. On `409`, distinguish `writer_conflict`, `lease_revoked`, `session_owner_conflict`, and explicit `lease_expired` / `missing_connection_id` before re-registering.

---

### Canonical Length-Delimited HMAC-SHA256 Tuple IDs

Both the Swift backend (`CryptoKit`) and Node plugin (`crypto`) compute deterministic, privacy-preserving identifiers using exact UTF-8 byte lengths (preserving case and punctuation):

```text
canonicalTuple(parts: string[]): bytes
  For each string s in parts:
    segment = UTF8(String(byteLength(UTF8(s)))) + ":" + UTF8(s)
  Join segments with a single 0x00 byte.

hmacHex(key: string, parts: string[]): string
  return lowercaseHex(HMAC-SHA256(UTF8(key), canonicalTuple(parts))) // 64 lowercase hex chars
```

Pinned identifier formats (all `<= 128` chars, strictly `[a-z0-9_]`):

| Identifier | Formula | Length |
| --- | --- | --- |
| `session_id` | `"paseo_s_" + hmacHex(profileKey, ["session", instanceId, serverId, agentId]).slice(0, 32)` | `40` |
| `turn_id` | `"paseo_t_" + hmacHex(profileKey, ["turn", sessionId, nativeTurnIdOrGeneration]).slice(0, 32)` | `40` |
| `event_id` | `"paseo_e_" + hmacHex(profileKey, ["event", sessionId, turnId, transition, String(ordinal)]).slice(0, 32)` | `40` |
| `agent_id_digest` | `hmacHex(matchingKey, ["paseo-agent", instanceId, serverId, agentId])` | `64` |
| `provider_session_digest` | `hmacHex(matchingKey, ["provider-session", canonicalProvider, rawProviderSessionId])` | `64` |

Canonical provider normalization for `provider_session_digest`:

| Input | Canonical provider |
| --- | --- |
| `"claude"`, `"claude-code"` | `"claude-code"` |
| `"codex"` | `"codex"` |
| `"opencode"` | `"opencode"` |
| `"cursor"` | `"cursor"` |
| `"gemini"`, `"gemini-cli"` | `"gemini-cli"` |
| `"deepseek"`, `"deepseek-harness"` | `"deepseek-harness"` |
| `"antigravity"` | `"antigravity"` |
| Any other non-empty provider | Exact trimmed lowercase ASCII string |

---

### State Transition Mapping (Plugin Reducer)

| Paseo signal | Emitted state / outcome | Notes |
| --- | --- | --- |
| `agent.turn.before` or directory `running` | `state: "working"` | Starts or confirms an active turn generation. |
| Non-empty `pendingPermissions` set | `state: "asking"` | Tracks the full set of permission IDs; clearing one of several never exits `asking`. Returns to `working` only when the set is empty and `running`/active is confirmed. |
| `agent.turn.after` (`outcome.kind === "completed"`) | `state: "done"`, `outcome: "success"` | Terminal linger (`6s` store TTL). |
| `agent.turn.after` (`outcome.kind === "failed"`) | `state: "failed"`, `outcome: "failure"` | Terminal linger (`12s` store TTL). |
| `agent.turn.after` (`outcome.kind === "canceled"`) | `state: "idle"`, `outcome: "cancellation"` | Never emitted as `done`. |
| Close / archive / directory removal | `state: "idle"` | Reconciles current generation; suppresses stale close after resume and avoids erasing a valid recent `done`/`failed` linger with an immediate redundant `idle`. |

Additional reducer rules:

- **Heartbeats**: Refresh confirmed live `working` every `60s` (before the `180s` watchdog) and `asking` every `60s` (before the `600s` watchdog). Never refresh from a disconnected or dead stream.
- **Directory filtering**: Exclude internal, archived, and effectively background agents by default (`agent.background === true` or workspace marked background). Require positive directory membership before export (briefly buffer short hook pairs while resolving membership; drop unknown scope).
- **Bounded delivery**: Per-actor FIFO with shared cap, coalescing only redundant work while prioritizing terminal and permission transitions. Retry with the same `event_id` on ambiguous network failures; resnapshot after overflow or lease re-registration.

---

### Standalone CLI Overlap & Corroboration

Standalone CLI hooks (`StageHelper`) remain independent and fail-open:

- `StageHelper` may attach optional `provider_session_digest` (64-char lowercase hex) to `POST /event` v2 using the installation-scoped `matching_key` cached only in memory from `GET /adapters/capabilities`. Raw provider session IDs and env vars are never sent.
- When a single fresh active adapter lease holds a **certified** claim matching `(harness.rawValue, provider_session_digest)` and the Paseo actor is admitted, the backend suppresses the duplicate standalone status atomically before ingest/handshake and returns `200` `{ "ok": true, "accepted": true, "suppressed": "adapter_claim" }`.
- When a standalone CLI event arrives for a **certified** provider with a valid `provider_session_digest`, a non-empty `turn_id`, and **zero** matching live leases, the server records a standalone latch (`600s` TTL for that `(provider, digest, turnId)` key) and admits the standalone CLI with no waiting window; late adapter events yield to that latch. Ambiguous multi-lease matches pass through to the standalone CLI without recording a latch. By default `certified_overlap_providers` is empty.
- On lease expiry, revocation, server restart, missing digest, old helper, or ambiguous multi-lease match, arbitration fails open to the standalone CLI.
- See [docs/adapters.md](./adapters.md) for the `StageHelper` wire contract.

---

## Version Differences & Honest Limitations

### Paseo `v0.22.2`/`v0.22.3` vs `main` Startup Activation

- **Paseo `v0.22.2` / `v0.22.3` (lazy initialization)**: The SDK (`context.paseo`) is passed to hooks rather than the activation context (`server`). The plugin default-exports `contribute(server)` returning an async cleanup function, registers notification hooks synchronously via `server.addHook(...)`, and initializes its `OwnedSubscription` directory stream (`entries`/`pageInfo`/`kind`) lazily on the first eligible notification. There is **no cold-start guarantee** on `v0.22.2`/`v0.22.3` for a silent turn already in progress before any hook fires.
- **Paseo `main` (`8e4c52a593bbe51cbc7fa5061698a88f640143a2`, eager activation)**: Exposes `server.paseo` during activation, enabling immediate directory subscription on cold start.
- Both `v0.22.2` and `main` report `0.22.2` in `package.json` (the published `@getpaseo/cli` tested live is `0.22.3`); pin fixtures and compatibility checks by revision/contract rather than version string alone.

### Phase 1 Aggregate Entity vs Phase 2 Per-Agent Targets

- **Phase 1 (current)**: One aggregate Paseo stage entity displaying the highest-urgency state across tracked agents and an `×N` badge counting concurrent `working`/`asking` sessions. No per-agent Paseo wardrobe slots, individual focus targets, or cross-agent interaction choreography are included yet.
- **Phase 2 (planned)**: Per-agent typed `(source, instance, actor)` targets, structured relationship edges, and metadata-only directed interactions once endpoints are independently addressable.

### Conservative Unverified-Overlap Policy

We explicitly refuse blanket environment-based suppression (such as `SUPPRESS_HOOKS=1` or suppressing solely on `PASEO_AGENT_ID`, `PASEO_TERMINAL_ID`, workspace, cwd, PID, title, or provider name):

- `PASEO_AGENT_ID` can outlive plugin removal or leak into nested child CLIs, hiding unrelated work.
- Without a certified, provider-specific exact session correlation, no algorithm can simultaneously guarantee zero duplicate pets and complete coverage from indistinguishable inputs.
- Therefore, for any provider that is **not** in `certified_overlap_providers` and has an installed (or unknown-status) standalone CLI hook, Phase 1 conservatively prefers the standalone CLI, suppresses the overlapping Paseo projection (`unverified_overlap_deferred_to_standalone`), and exposes a diagnostic.
- Known tradeoff: when a provider is uncertified and a global standalone hook is installed but never fires for managed runs, Paseo visibility for that provider is degraded until either the hook is absent or exact correlation is certified.
- When no competing standalone hook is installed for a provider, Paseo-only tracking works immediately.

### Privacy Guarantees

The Phase 1 Paseo adapter distinguishes **in-memory reading** from **outbound transmission**:

- **Local in-memory read only**: The adapter reads `runtimeInfo.sessionId` in memory solely to compute the keyed `provider_session_digest` (`HMAC-SHA256` under `matching_key`). It never transmits raw provider session IDs over HTTP, never logs them, and never persists them to disk.
- **Never read, forwarded, logged, or persisted**:
  - Prompts, chat messages, assistant replies, or transcripts
  - Agent titles or prompt-derived display names
  - Full filesystem paths, `cwd`, or `cwd_basename`
  - Error text, tool arguments, tool outputs, stdout/stderr, or arbitrary metadata
  - Environment variables or lease secrets / `matching_key` outside authenticated adapter endpoints and memory
- **Never transmitted outbound**: Raw agent IDs and raw provider session IDs never leave the plugin process. Only canonical HMAC-SHA256 digests, state/outcome enums, opaque connection IDs, turn/event sequences, timestamps, and optional canonical provider names cross the loopback boundary.

---

## Appendix: Upstream Paseo Proposal

To enable full cold-start reliability, exact coexistence with standalone CLI hooks, and privacy-safe Phase 2 cross-agent interactions without inspecting mixed-payload timelines or queues, the minimal upstream Paseo addition requested is:

1. **Read-only, versioned post-commit metadata-only subscription**:
   - Event ID, server-scoped resolved endpoints, message or assignment ID, kind, lifecycle stage (`queued` / `dispatched` / `dropped` / `settled`), typed outcome, timestamp, monotonic sequence, replay cursor, and scope checks.
   - Include relationship removal (detach/archive) and distinguish system notifications from user sends.
   - Omit all message bodies, prompts, titles, paths, and error text at the source.
2. **Public startup SDK capability**: Guarantee privileged daemon SDK availability at plugin activation across supported releases (matching `main`'s `server.paseo` contract) so cold-start recovery does not depend on lazy first-hook initialization.
3. **Metadata-only directory stream**: Expose active agent state, permission IDs, and parent/server edges without carrying prompt-derived text fields.
4. **Provider hook correlation capability**: Expose a stable, provider-scoped correlation identifier usable for certified, exact duplicate arbitration between daemon-managed runs and standalone CLI hooks.
