# Session State Machine & Event Decoder (`SessionStore` / `EventDecoder`)

This document describes the v0.5.0 centralized session aggregation state machine (`SessionStore.swift`), strict v2/legacy v1 decoder (`EventDecoder.swift`), offline tests (`SessionTests.swift`), and the public consumption API for the native UI slice (09) and App/HTTP wiring slice (13).

## Files in This Slice

| File | Responsibility |
| --- | --- |
| `stage-app/Sources/OrcaPetStageCore/EventDecoder.swift` | Strict v2 JSON validation, legacy v1/`notify-stage.sh` alias normalization, sensitive/forged-config rejection, `cwd` basename extraction, 24-char bubble sanitizer, duplicate-key scanner, and SHA-256 fingerprint computation |
| `stage-app/Sources/OrcaPetStageCore/SessionStore.swift` | Serialized single-writer `(harness, session_id)` state machine, injectable sleep-advancing clock, 500ms nested parent buffer & late merge, handshake verification, bounded dedup/tombstone/active caches, immutable `Snapshot` projection, sweep/wake timer, and disconnect handling |
| `stage-app/Tests/OrcaPetStageCoreTests/SessionTests.swift` | Offline Swift Testing suite covering strict v2, v1 compatibility, multi-terminal concurrency, Orca projection split/merge, anonymous fallback, handshake security, parent folding, overlays, ordering/resurrection, sleep/wake/disconnect, full table bounds, and concurrent ingest |

## Core Semantics & Limits

| Rule | Value / Behavior |
| --- | --- |
| Active session cap | `512` (full table rejects new sessions with `.capacityExceeded`; never evicts `asking` or existing active sessions) |
| Explicit `event_id` dedup | Keyed by `(harness, event_id)`, retained `600s` on `continuousMs`, capped at `1024` per harness (`StageContracts`) and `4096` total |
| Missing `event_id` dedup | Stable SHA-256 fingerprint (excluding timestamp jitter), retained `2s` (`2_000 ms`) on `continuousMs` |
| Tombstones (session + turn) | Combined cap `4096`, retained `600s` on `continuousMs`; prevents resurrection and old-turn end |
| Watchdog TTLs | `asking`: `600s`, `failed`: `12s`, `working`: `180s`, `done`: `6s`, `idle`: `0s` |
| Urgency precedence | `asking > failed > working > done > idle`, then newer `occurred_at_ms`, then lexicographically smaller `event_id`, then `SessionKey.canonicalKey` |
| `×N` badge count | Counts **only** `asking` and `working`; displays `×N` when `badgeCount >= 2` |
| Bubble basename | Stripped of slashes, control chars, and Unicode bidi overrides; dot segments rejected; hard-capped at `24` chars |
| Future skew / stale ingest | Reject `occurred_at_ms > wallMs + 30_000` (`.futureTimestamp`) and `wallMs - occurred_at_ms > 600_000` (`.expiredOnIngest`) |
| Nested parent folding | Confirmed `parent_session_id` referencing an active Orca parent (or unambiguous same-harness parent); `500ms` short buffer before standalone promotion and late merge on delayed parent arrival; same `cwd_basename` alone never folds |
| Anonymous fallback | `session_id` -> `anon:conn:<connection_id>` -> `anon:host:<pid>:<started_at>` -> `anon:default`; never clears known `asking` sessions |
| Hook generation gate | Runs before dedup, tombstones, session mutation, folding/buffering, focus, or snapshot callbacks; rejects superseded, mismatched, pre-hook, and disconnected `connection_id` events with zero side effects |
| Legacy missing `connection_id` | When a current generation is known, strict v2 events without `connection_id` are rejected (`.missingConnectionId`); legacy v1 events without `connection_id` run in an isolated `legacy:` / `anon:legacy:` lane with separate dedup keys and never verify/refresh handshake or touch generation-bound sessions/parents |
| Reconnect & ID reuse | `beginPendingHandshake` rejects reusing active or superseded `connection_id` values; new unique generations advance a monotonic `harnessGeneration` counter and allow reusing `session_id`, `event_id`, and `turn_id` cleanly (even within the same millisecond as disconnect) |
| Host binding clearing | `SessionStore.resolveStrictHostBinding(from:)` validates reverse-DNS bundle IDs via `WindowTrackerCore.validateReverseDNSBundleId` and rejects partial PID/start-time pairs; in legacy v1, `EventDecoder.resolveLegacyHostIdentity` rejects invalid (`-1`, `0`, out-of-range, wrong-typed), conflicting (across aliases or `null` vs value), or half-paired process identities by clearing all host fields `(nil, nil, nil)` instead of scrubbing down to `bundleOnly` (legitimate v1 pure bundle hints with absent/consistently-null process fields and valid paired identities remain compatible). In v2, invalid/out-of-range/wrong-typed/aliased host fields fail decoding strictly without mutating session state. Subsequent valid accepted events never carry over stale `exactPID` or `bundleOnly` |
| Overlays | `sync`, handoff/interaction summaries, and speech/TTS overlays never overwrite `asking`; unauthenticated/simulated `sync`/`workspace.changed` are ignored, and authenticated Orca `sync` never overwrites or prunes generation-bound Orca sessions |
| Clock | `SystemSessionClock` uses `mach_continuous_time()` (advances during macOS sleep) plus `CLOCK_UPTIME_RAW` (gap detection); `ManualSessionClock` supports deterministic `advance`, `sleep`, and `jumpWallClock` |

## Consumption API for Slice 09 (Menu Bar & Settings UI)

UI consumers read immutable `Snapshot` values and non-sensitive projections:

- `store.snapshot(context: SnapshotContext) -> Snapshot`: returns the complete v2 `Snapshot` (`harnesses`, `namedBots`, `activeInteractions`, `hasAnyAsking`, `totalActiveSessions`, `totalBadgeCount`, `connectedHarnessCount`, `firstRunOnboardingNeeded`, `diagnostics`).
- `store.setOrcaSplitNamedBots(_ split: Bool, context:) -> Snapshot`: switches Orca named-bot projection only; underlying sessions stay isolated.
- `store.bubbleProjection(for harness: HarnessID, context:) -> HarnessBubbleProjection`: provides sanitized `<= 24`-char basename, formatted bubble text, `badgeLabel` (`"×N"` when `>= 2`), `speechOverlayActive`, and `speechSuppressedByAsking`.
- `store.connectionSnapshot(for harness: HarnessID) -> HarnessConnectionSnapshot`: reports `not_connected`, `pending_handshake`, `connected` (verified green only when `isHandshakeVerified == true`), or `error`.
- `store.hostBinding(for key: SessionKey) -> HostBinding?`: returns real owning host bundle/PID/start timestamp (never falls back to Orca).
- `store.foldedChildren(for parentKey: SessionKey) -> [SessionSnapshot]`: inspects confirmed folded sub-agent sessions under a parent.
- `store.metrics() -> SessionStoreMetrics`: exposes active, folded, buffered, dedup, fingerprint, tombstone, and overlay counts for diagnostics.
- `BasenameSanitizer.sanitizeForBubble(_ raw: String?, maxLength: Int = 24) -> String?`: standalone bubble basename sanitizer.

## Consumption API for Slice 13 (App Controller & HTTP Wiring)

Server/controller wiring attaches server-side `EventProvenance` (never derived from wire JSON) and feeds `SessionStore` serially:

1. **Event ingest (`POST /event`)**:
   - Build `EventProvenance` from auth/transport state (`authenticatedHookHTTP`, `authenticatedOrcaPlugin`, `manualCLI`, `unauthenticated`, `simulated`, `replay`).
   - Call `store.ingest(data: rawBody, provenance: provenance, context: currentContext) -> SessionIngestResult` (or `EventDecoder.decode(...)` + `store.ingest(decoded, context:)`).
   - Inspect `result.outcome` (`.acceptedActive`, `.acceptedTerminalClosed`, `.acceptedExpiredTerminal`, `.acceptedFolded`, `.acceptedBufferedPendingParent`, `.appliedLegacySync`, `.appliedLegacyWorkspaceChanged`, `.rejected(reason)`), `result.handshake`, and `result.snapshot`.
2. **Overlays (`POST /interaction`, TTS polling)**:
   - `store.applyHandoff(...)` / `store.applyInteraction(_:context:)`
   - `store.applySpeechOverlay(target:isSpeaking:utteranceId:durationMs:context:)` / `store.clearSpeechOverlay(target:context:)`
3. **Hook integration lifecycle & generation API (Slice 13)**:
   - Recommended call order: (a) on uninstall/teardown, call `store.disconnect(harness:clearSessions:reason:context:)`; (b) on install/reconnect, mint a fresh unique `connectionId` (never reuse active or superseded IDs); (c) call `store.beginPendingHandshake(harness:connectionId:hookWrittenAtMs:note:clearPreviousGenerationSessions:) -> Bool`; (d) check the return value (`false` means invalid, duplicate active, or retired `connectionId` and leaves existing verified state untouched — abort or mint a fresh ID); (e) ingest v2 events carrying the new `connectionId` with `occurred_at_ms >= hookWrittenAtMs` so only verified fresh events transition `pending_handshake -> connected`.
   - Automatic retired-generation purge on rotation/reconnect: even with default `clearPreviousGenerationSessions: false`, any real generation rotation or post-disconnect reconnect (`beginPendingHandshake` returning `true` after a prior generation) automatically purges that harness's retired generation-bound `activeSessions`, `foldedChildren`, `pendingParentBuffer`, and `hostBinding`s without affecting other harnesses or unverified `legacy:` sessions. `sweepLocked` and `reconcileChildrenForParentLocked` also skip retired generation-bound records as defense in depth so stale buffered children never resurrect on `sweep()`, `wake()`, or late parent arrival. Passing `clearPreviousGenerationSessions: true` additionally wipes unverified/legacy sessions and speech overlays for that harness.
   - On install error: `store.markConnectionError(harness:errorCode:note:)` (blocks connection-bearing events until a fresh `beginPendingHandshake`).
   - On disconnect/uninstall: `store.disconnect(harness:clearSessions:reason:context:)` or `store.disconnectAll(...)` (retires current `connection_id`, bumps generation, records monotonic `disconnectedAtWallMs` floor, and clears sessions/folded/buffered/overlays when `clearSessions == true`).
   - Diagnostics / guards: `store.currentConnectionId(for:)`, `store.currentGeneration(for:)`, `store.isConnectionIdSuperseded(_:for:)`.
   - Reject reasons emitted before any store mutation: `.supersededConnectionId`, `.mismatchedConnectionId`, `.missingConnectionId`, `.preHookTimestamp`, `.disconnected`, `.unverifiedEvent`.
   - Strict host binding helper (aligned with Track 04): `SessionStore.resolveStrictHostBinding(from event: Event) -> HostBinding?` returns `nil` for unbound events, bare slugs/non-reverse-DNS IDs, or partial `(host_pid, host_started_at)` pairs, and strips stale PIDs when only a valid `host_bundle` is supplied.
   - Note on `legacy:` compatibility lane: when a current generation is active and a legacy v1 payload arrives without `connection_id`, its `SessionSnapshot.key.sessionId` is prefixed with `"legacy:"` (or `"anon:legacy:"`) and its `connectionSnapshot.isHandshakeVerified` stays unchanged. Slice 13/09 must not treat those isolated sessions as verified handshakes.
4. **Sleep/wake & 1 Hz sweep**:
   - Start background timer: `store.startPeriodicSweep(intervalSec: 1.0, contextProvider:)`; stop on shutdown with `store.stopPeriodicSweep()`.
   - On `NSWorkspace.didWakeNotification`: call `store.wake(context:)`.
5. **Change subscription**:
   - Pass `onSnapshotChange` in `SessionStore.init(...)` (invoked asynchronously on `callbackQueue` outside the internal serial queue, avoiding lock re-entrancy).

## Security & Protocol Boundaries

- **Strict v2 rejection**: Any forbidden sensitive key (`StageProtocol.forbiddenSensitiveFieldNames` plus camelCase/auth variants) or duplicate JSON key fails decoding without echoing raw values.
- **Forged config rejection**: Privileged config keys (`ttsSpeakCommand`, `customHostApps`, `schemaVersion`, `enabled`, etc.) and forged attestation keys (`verified`, `trusted`, `authenticated`, `hook_written_at_ms`, etc.) are rejected in both v1 and v2 payloads.
- **Handshake gating**: Requires v2 + authenticated eligible transport (`.loopbackHTTP` or `.orcaPlugin`) + non-simulated/non-replay/non-manual + matching `source` (`hook` for the 7 tools, `orca` for Orca) + exact current `connection_id` (not superseded) + `occurred_at_ms >= hook_written_at_ms` + fresh accepted event.
- **Zero persistence / zero AppKit coupling**: `SessionStore` and `EventDecoder` are pure `Foundation` / `CryptoKit` / `Darwin` types inside `OrcaPetStageCore`.

## Open-Source References Checked

Searched GitHub via `gh search` with generic Swift keywords; zero third-party dependencies were added:

- [`apple/swift-collections`](https://github.com/apple/swift-collections) (`Apache-2.0`) — **Not adopted** to preserve this package's zero external dependency, fast offline build posture; bounded dictionaries with monotonic `insertOrder` suffice for the fixed `512`/`4096` caps.
- [`pointfreeco/swift-clocks`](https://github.com/pointfreeco/swift-clocks) (`MIT`) — **Not adopted** for the same zero-dependency requirement; a minimal `SessionClock` protocol with `SystemSessionClock` (`mach_continuous_time()` + `CLOCK_UPTIME_RAW`) and `ManualSessionClock` captures macOS sleep vs uptime gaps directly.
