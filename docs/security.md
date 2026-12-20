# Security Architecture, HTTP Route Matrix & Audit Guide (`v0.5.0`)

`orca-pet-stage` treats the native macOS application process (`OrcaPetStage.app`) as the **sole local configuration writer**, the **single owner of `(harness, session_id)` aggregation**, and the **only runtime controller of `SMAppService.mainApp`**.

All HTTP endpoints listen strictly on IPv4 loopback (`127.0.0.1:<port>`, default `19882`) via `NWParameters.tcp.requiredLocalEndpoint`. No external network listeners, proxies, redirects, or shell-based command execution are used.

---

## 1. HTTP Transport & Request Guards (`SecurityCore.swift` / `LocalHTTPServer.swift`)

Every incoming HTTP request passes strict parsing and security checks before reaching `StageRouteDispatcher`:

1. **Loopback-only binding**: `LocalHTTPServer` binds strictly to `127.0.0.1:<port>` with `maxConcurrentConnections = 32` and `idleReadTimeoutSec = 5`.
2. **Strict parser limits (`HTTPRequestParser`)**:
   - Maximum header block: `16 KiB` (`431` when exceeded).
   - Maximum request body: `256 KiB` (`413` when exceeded).
   - Rejects `Transfer-Encoding` (`501`), negative/malformed/conflicting `Content-Length` (`400`), unknown HTTP versions (`400`), non-ASCII methods (`400`), targets not starting with `/` (`400`), and ASCII control characters in request targets or headers (`400`).
   - Preserves raw path segments without collapsing `..` so `/config/../health` can never alias public `/health`.
3. **Host / Origin / Fetch-Site guards (`HTTPSecurityGuard`)**:
   - `Host` must exactly match `127.0.0.1:<port>`, `localhost:<port>`, or `[::1]:<port>` (`403` anti-DNS-rebinding).
   - `Sec-Fetch-Site: cross-site` is rejected (`403`).
   - `Origin`, when present, must be `http`/`https` loopback or `orca://` / `app://` with non-empty host and no userinfo (`null` and external origins return `403`).
4. **Strong local Bearer authentication**:
   - Token file: `~/.local/share/orca-pet-stage/auth.token` (override: `ORCA_PET_STAGE_TOKEN_PATH`), written atomically via `openat(..., O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)` + `fchmod(0600)` + `fsync` + `renameat`.
   - `AuthTokenManager.loadValidToken()` / `tokenHealth()` open with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and reject symlinks, hardlinks (`st_nlink > 1`), non-regular files, owner UID mismatches, and writable permissions (`tokenHealth()` requires strict `0600`).
   - Constant-time comparison (`AuthTokenManager.constantTimeEqual`) checks `Authorization: Bearer <token>` or `X-Orca-Pet-Token`. If both headers are present and disagree, the request fails closed with `401`.
   - Every endpoint **except** `GET /health` requires valid authentication (`401`).
5. **Content-Type & response hardening**:
   - `POST` / `PUT` / `PATCH` / `DELETE` require `application/json` (`415`), except `POST /ui/open-settings` which allows an omitted `Content-Type` strictly when the body is 0 bytes (matching `docs/orca.md`).
   - All responses set `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, and `Connection: close`.

---

## 2. HTTP Route Authorization Matrix

| Method & Path | Auth | Content-Type / Body Rule | Behavior & Security Boundary |
| --- | --- | --- | --- |
| `GET /health` | Public (Host/Origin/Fetch-Site guarded) | Empty | Minimal liveness payload: `{ ok, status, schema_version, version }`. Never exposes paths, tokens, PID, port, sessions, or config. |
| `GET /state` | Required (`401`) | Empty | Slim redacted v2 summary matching `plugin/src/protocol.ts` and `docs/orca.md`. Includes `orca_connection.connection_id` **only** when Orca state is `pending_handshake` or `connected`. Never exposes tokens, raw payloads, `sessions`, `session_id`, `named_bots`, `display_name`, `cwd_basename`, full paths, `config_path_display`, `last_config_error`, non-Orca `connection_id`, or prompts. |
| `POST /event` | Required (`401`) | `application/json` | Decodes through `EventDecoder` (v2 strict & v1 compat), rejects duplicate keys, depth `> 32`, sensitive fields (`prompt`, `message`, etc. -> `400`), and forged config/attestation keys (`403`). Feeds `SessionStore.ingest` serially on the main thread. External events never modify config or execute TTS commands. |
| `POST /sync` | Required (`401`) | `application/json` (v1 only, `source: "orca"`) | Calibrates Orca members via `SessionStore.applySync`. Rejects `v: 2` (`400`), non-Orca sources (`403`), duplicate keys (`400`), and forged config keys (`403`). Never overwrites `asking` or generation-bound sessions and never triggers handshake. |
| `POST /interaction`, `POST /handoff` | Required (`401`) | `application/json` | Cross-bot handoff overlay via `SessionStore.applyHandoff`. Rejects forged config keys (`403`). Never overwrites `asking`, triggers handshake, or writes config. |
| `POST /bubble` | Required (`401`) | `application/json` | Non-sensitive speech overlay via `SessionStore.applySpeechOverlay`. Uses `EntityKeyBridge` (`PersistedEntityKey`). Never stores raw transcripts, executes local TTS commands, overwrites `asking`, or triggers handshake. |
| `POST /ui/open-settings` | Required (`401`) | 0-byte empty body (no `Content-Type` ok) or `{}` | Opens and focuses the single native Settings window (works while paused or disabled). Rejects non-empty objects, arrays, and invalid JSON (`400`). |
| `POST /orca/presentation` | Required (`401`) | `application/json`, strictly `{ "orca_split_named_bots": <Bool> }` | Persists the single boolean presentation intent in `ConfigStore` (`unknownFields["orca_split_named_bots"]`) and updates `SessionStore.setOrcaSplitNamedBots`. Rejects missing/extra keys (`400`), non-booleans (`400`), duplicate keys (`400`), and forged/privileged config keys (`403`). |
| `* /config` | Required (`401` if unauth) | Any | **Unconditionally rejected (`403 config_write_forbidden`)** without parsing or mutating `ConfigStore`. |
| `POST /simulate`, `/reload`, `/reset-positions`, `/pet/action`, `/tts-preview` & all others | Required (`401`) | Any | **Removed**; return `404 not_found` with zero side effects. |

---

## 3. Handshake Generation Ordering & Anti-Preemption

1. On startup recovery (before `LocalHTTPServer.start()`) and whenever `HookInstaller` emits `.installedPendingHandshake` or `.reconnectedPendingHandshake`, `StageController` calls `SessionStore.beginPendingHandshake(...)` **first** to register the generation ID before exposing HTTP or publishing state.
2. Reinstall (`.reconnectedPendingHandshake`) and backup restore (`.restored` with pending state) explicitly pass `clearPreviousGenerationSessions: true`, purging retired sessions and rejecting superseded `connection_id` values permanently (`409`).
3. `HookInstaller.recordVerifiedHandshake(...)` is invoked **strictly when** an authenticated, non-synthetic v2 event passes `SessionStore.ingest` with `result.isAccepted == true` and `result.handshake == .verified` (never on `.refreshed`, duplicate deliveries, `GET /health`, `POST /config`, `POST /sync`, `/interaction`, `/bubble`, v1 events, pre-hook timestamps, or mismatched/superseded IDs).
4. Disconnect/uninstall calls `SessionStore.disconnect(harness:clearSessions:true, ...)`, retiring the generation and clearing sessions.

---

## 4. Persistence, `PersistedEntityKey` & Single-Source Controls

- **Dual-store migration & hot watchers**: `StageController` runs `ConfigStore.loadAndMigrateIfNeeded()` and `PetStateStore.loadAndMigrateIfNeeded()` before constructing `SessionStore` or `StageStateMachine`. Directory watchers debounce at `150 ms`, exclude self-writes by revision match, never overwrite corrupt/future-version/insecure files, retain last valid in-memory state, and surface redacted errors.
- **Reversible entity keys (`EntityKeyBridge`)**: Conversions from persisted `pinnedBots`, `hiddenBots`, `placements`, and `peekEdges` dispatch exclusively through `PersistedEntityKey(raw:)` (`.orcaBot(slug)` vs `.flat(id)`), never calling `PetTarget.fromLegacyBotId` on `"orca:<slug>"`. `MenuBuildOptions.pinnedOrcaBots` is always non-`nil` and excludes all first-class harness IDs/aliases (`codex`, `claude`, `orca`, etc.). Split Orca entities keep `.harness(.orca)` and `.orcaBot(botId:)` hide states independent so `countHiddenPets` never double-counts.
- **Ephemeral guide pet**: `stage-guide` is stripped by `EntityKeyBridge.sanitizePersistedState` before any state write and is never registered in `BotRegistry` or persisted.
- **Single `SMAppService.mainApp` controller**: `SettingsDependencies.launchAtLogin` adapts `AppDelegate.loginController` (fallback `NoOpLaunchAtLoginController` when no `AppDelegate` exists). `ResourceInstaller` never manipulates runtime login items.
- **Single sound alert channel**: `StageController` consumes `report.soundAlerts` only (never also calling `drainSoundAlerts()`).

---

## 5. Dynamic TTS Trust Model

- `TTSSpeaker` is always configured with `commandConfirmedByUser: false` and the live revision-bound `trustValidator` returned by `TTSCommandAuthorization.makeLiveTrustValidator(configStore:trustStore:)`.
- `LocalTTSCommandTrustStore` binds `(commandSHA256, configFileSHA256, inode, device, size)` in a private `0600` receipt file (`O_NOFOLLOW`). Any external modification to `config.json` immediately revokes execution trust until re-confirmed in-process.
- `StageController` rebinds the receipt only during its own non-command config writes (e.g., pause/resume/pin/skin/presentation) when `ttsSpeakCommand` is unchanged.
- `TTSCommandAuthorization.canExecute` always fails closed when `invocationSource == .untrustedEvent` (even if a receipt exists and a legacy static flag is `true`). External/HTTP/hook/CrossPet events never invoke `TTSSpeaker.speak`.

---

## 6. Isolation Rules & Offline Verification Checklist

Automated tests and builds must never touch live `~/.config`, `~/.local`, `~/Library/LaunchAgents`, `~/Library/Logs/orca-pet-stage.log`, default port `19882`, `main`, real GUI windows, real `SMAppService`, real `launchd`, or real TTS commands.

Always run checks inside an isolated temporary directory with explicit overrides:

- `HOME`, `CFFIXED_USER_HOME`, `TMPDIR`
- `CLANG_MODULE_CACHE_PATH`, `SWIFTPM_MODULECACHE_OVERRIDE`
- `swift test --scratch-path ... --cache-path ...`
- `swift build -c release --scratch-path ... --cache-path ...`
- In runtime isolation tests, also pass `ORCA_PET_STAGE_ISOLATED=1` and non-live `ORCA_PET_STAGE_PORT`, `ORCA_PET_STAGE_ROOT`, `ORCA_PET_STAGE_CONFIG_PATH`, `ORCA_PET_STAGE_STATE_PATH`, `ORCA_PET_STAGE_TOKEN_PATH`, `ORCA_PET_STAGE_PLIST_DIR`, `ORCA_PET_STAGE_PLIST_LABEL`, and `ORCA_PET_STAGE_DISABLE_SMAPPSERVICE=1`.

### Audit Focus Areas

- Confirm zero routes mutate `ConfigStore` other than strictly validated `POST /orca/presentation`.
- Confirm `GET /health` contains strictly `{ ok, status, schema_version, version }` and `GET /state` leaks no sessions, paths, tokens, or internal bot names.
- Confirm `RouteTests.swift` passes with `0` failures and `0` compiler warnings alongside the full `OrcaPetStageCoreTests` suite.
- Verify real end-to-end loopback sockets, live AppKit menu bar/Settings/focus behavior, `SMAppService` approval, and audio/TTS playback during dedicated live-host acceptance.
