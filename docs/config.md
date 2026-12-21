# Configuration & Persistence Reference (`schemaVersion: 2`)

`OrcaPetStage` treats the native macOS app process as the **single writer** for local configuration and layout state:

- Config file: `~/.config/orca-pet-stage/config.json` (override with `ORCA_PET_STAGE_CONFIG_PATH` or `ORCA_PET_STAGE_CONFIG`)
- Layout state file: `~/.local/share/orca-pet-stage/state.json` (override with `ORCA_PET_STAGE_STATE_PATH`)

Both files use `schemaVersion: 2`, `0700` parent directories, and `0600` atomic replacements.

## Schema v2 Additions (`config.json`)

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `schemaVersion` | `Int` | `2` | Config schema version (`>= 1`). Future versions (`> 2`) are opened read-only and never overwritten. |
| `displayMode` | `"follow" \| "desktop"` | `"follow"` | Primary display policy: follow active AI application windows (`"follow"`) or stay visible on desktop (`"desktop"`). |
| `paused` | `Bool` | `false` | Recoverable pause flag replacing the legacy dead-end `enabled: false`. |
| `pauseUntil` | `Double \| null` | `null` | Optional Unix epoch timestamp (seconds) when a timed pause automatically expires. `null` while paused requires manual resume. |
| `pinnedBots` | `[String]` | `[]` | Sorted, normalized bot/harness IDs marked "always show". |
| `ttsCommandConfirmedHash` | `String \| null` | `null` | Local-only SHA-256 hex digest of the user-confirmed `ttsSpeakCommand`. |
| `ttsCommandPendingConfirmation` | `Bool` | `false` | `true` when `ttsSpeakCommand` was migrated from v1 or modified without explicit confirmation. |
| `pixelParticlesEnabled` | `Bool` | `true` | Global **Stage Effects** toggle (Stardew-style state emotes, work props, and collaboration VFX). Always gated by macOS Reduce Motion and paused while `animationActivity` is `off`. |
| `animationActivity` | `"off" \| "low" \| "medium" \| "high"` | `"medium"` | **Animation Activity** tier. `off` freezes pets in place and disables roaming, hopping, frame animation, and stage effects; `low`/`medium`/`high` scale stroll pauses (`1.85×`/`1.25×`/`0.85×`), micro-motion amplitude (`0.50`/`0.72`/`1.0`), and VFX cadence (`0.55`/`0.75`/`1.0`). Fuzzy aliases such as `static`, `default`, `calm`, and `lively` are normalized on load. |

Legacy v1 fields (such as `enabled`, `hostMode`, `showDiscoveredBots`, `dockEdge`, `appearanceScope`, `botPets`, `botColors`, `customHostApps`, `ttsStatusUrl`, `ttsSpeakUrl`, `ttsSpeakCommand`, `allowNonLoopbackTts`, `petsDirs`, `crosspetBridgeEnabled`, `crosspetStateDir`, and desktop polish flags) remain readable for compatibility. Unknown top-level JSON keys are preserved verbatim across loads, migrations, and saves, and are never exposed over sanitized HTTP responses.

## Legacy v1 -> v2 Migration Rules

Migration runs explicitly via `ConfigStore.loadAndMigrateIfNeeded()` (and `PetStateStore.loadAndMigrateIfNeeded()`). Calling `load()` only migrates in memory without modifying disk.

1. **Raw-bytes backup before replace**: Exact original bytes are written to `<file>.v1.bak` with mode `0600` before replacing the file. If a canonical backup already exists with identical bytes, it is reused idempotently; if bytes differ, the original backup is kept intact and a timestamped sibling backup is created.
2. **`hostMode` -> `displayMode`**:
   - `"hosts"` or `"orca"` -> `displayMode: "follow"` (`hostMode: "hosts"`).
   - `"standalone"` -> `displayMode: "desktop"` (`hostMode: "standalone"`).
3. **Legacy `enabled: false` -> recoverable pause**: Migrates to `paused: true`, `pauseUntil: null` (keeping `enabled: false` synchronized for legacy callers until resumed). Resuming sets `paused: false`, `pauseUntil: null`, and `enabled: true`.
4. **Legacy `showDiscoveredBots: true` -> known Orca pins only**: Sets `showDiscoveredBots: false` and adds **only known Orca bot IDs** (from `bot.json` directories under the Orca bots directory or the caller-supplied provider) to `pinnedBots`. External harness entries in `botPets` are never auto-pinned, while existing explicit `pinnedBots` are preserved.
5. **Legacy `ttsSpeakCommand` confirmation gate**: Preserves the command string but clears `ttsCommandConfirmedHash` and sets `ttsCommandPendingConfirmation: true`. `effectiveTTSSpeakCommand()` returns `nil` for file-configured commands until the user explicitly confirms the exact command hash in-process (`confirmTTSCommand()`). Any subsequent command change invalidates the confirmation automatically.
6. **Preserved state**: Skins (`botPets`, `botColors`, `petsDirs`, `dutyBot`), custom hosts (`customHostApps`), explicit pins (`pinnedBots`), placements (including relative-to-Orca offsets and unknown per-placement fields), `hiddenBots`, `peekEdges`, and unknown top-level JSON keys survive migration unchanged.
7. **Idempotency**: Running migration again on an already-migrated v2 file returns `.upToDate` without rewriting the file or creating additional backups.

## Rollback

Use `restoreBackup(from:expectation:)` on `ConfigStore` or `PetStateStore` (with optional `listBackups()` discovery) to atomically restore the exact raw bytes of a validated backup file at mode `0600`. Passing `RevisionExpectation.matches(rev)` ensures concurrent external edits are never clobbered.

## Safety & Concurrency Guarantees

- **Ownership, permissions, and non-symlink checks**: Reads and writes open parent directories with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` and files with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, rejecting symlinks (file or parent dir), hardlinks (`st_nlink > 1`), non-regular files (e.g., FIFOs), mismatched owner UIDs, and group/world-writable modes (`0o022`). Owner-only readable files (`0644`) are tightened in-place via `fchmod(fd, 0o600)`, and owner-only directories (`0755`) are tightened to `0700` during writes/migrations.
- **0600 atomic replacement**: Temporary files are created with `openat(..., O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)`, explicitly `fchmod`ed to `0600`, written completely, `fsync`ed, atomically renamed with `renameat`, and followed by `fsync(dirFD)`.
- **Serial CAS & external edits**: Store operations execute on a serial queue and acquire a cooperative `flock(dirFD, LOCK_EX)` lock (retrying `EINTR`, failing closed if locking fails) across the full read-validate-transform-backup-atomic-rename cycle for `update`, `write`, `loadAndMigrateIfNeeded`, and `restoreBackup`. Callers pass `RevisionExpectation` (`.any`, `.missing`, or `.matches(FileRevision)` including device, inode, size, mtime, mode, and SHA-256) to reject conflicting external changes with `ConfigStoreError.versionConflict`. Note: cooperative `flock` cannot block non-cooperative external editors that bypass locking during the instant between the final check and `renameat`; `FileRevision` comparison catches all external modifications occurring before the locked write begins.
- **Corrupt files & future versions**: Invalid UTF-8, malformed or non-object JSON, invalid/conflicting `schemaVersion`, or any `schemaVersion > 2` are never overwritten (even `forceOverwriteCorrupt: true` refuses future schema versions). The store retains and returns its last valid in-memory config/state.
- **Parent directory watcher**: `startWatching(debounceInterval:queue:onChange:)` monitors the parent directory (handling atomic renames, creates, and deletes) plus the current regular file inode (handling in-place edits and `chmod`), debounces event bursts, excludes the store's own writes by exact `(inode, sha256, mode)` revision match (without suppressing later A -> B -> A external changes), and emits `ConfigChangeEvent` / `StateChangeEvent` asynchronously outside internal locks.

## HTTP Privilege Boundary

During backward compatibility with existing callers, **no new privileged HTTP write endpoints** are exposed. `StageConfigPatch.fromHTTPJSONObject` continues rejecting all legacy local-only keys (`ttsStatusUrl`, `ttsSpeakUrl`, `ttsSpeakCommand`, `allowNonLoopbackTts`, `petsDirs`, `customHostApps`, `crosspetBridgeEnabled`, `crosspetStateDir`, and filesystem paths in `botPets`) and also rejects `schemaVersion`, `schema_version`, `ttsCommandConfirmedHash`, `tts_command_confirmed_hash`, `ttsCommandPendingConfirmation`, and `tts_command_pending_confirmation`, while dropping arbitrary unknown top-level keys.

## Integration Hooks (for App Wiring)

- `ConfigStore.loadAndMigrateIfNeeded() -> ConfigMigrationResult`
- `ConfigStore.loadResult() -> ConfigLoadResult`
- `ConfigStore.write(_:expectation:forceOverwriteCorrupt:) throws -> ConfigWriteResult`
- `ConfigStore.update(expectation:_:) throws -> ConfigWriteResult`
- `ConfigStore.confirmTTSCommand(expectation:) throws -> ConfigWriteResult`
- `ConfigStore.restoreBackup(from:expectation:) throws -> ConfigRestoreResult`
- `ConfigStore.startWatching(debounceInterval:queue:onChange:) -> Result<Void, ConfigStoreError>` / `stopWatching()`
- Matching lifecycle, backup, rollback, CAS, and watcher methods exist on `PetStateStore` for `state.json`.
- `StageConfig.isPaused(at:)`, `paused(until:)`, `resumed()`, `resumingIfPauseExpired(at:)`, `pinning(botId:pinned:)`, `isTTSCommandConfirmed`, and `confirmingTTSCommand()` provide pure in-memory helpers.
- `PersistedEntityKey` (`case orcaBot(slug: String)` / `case flat(id: String)`) preserves namespaced Orca bot keys (`"orca:<slug>"`) losslessly across `ConfigStore` (`dutyBot`, `botPets`, `botColors`, `botClickPhrases`, `pinnedBots`) and `PetStateStore` (`placements`, `hiddenBots`, `peekEdges`) without rewriting `:` to `-` or colliding with flat IDs (`"orca-foo"`) or harness IDs (`"codex"`). Any non-`orca:` colon key, nested colon (`"orca:a:b"`), path separator (`/`, `\`), traversal (`..`), control character, or reserved empty slug is rejected (`nil`), and `discoverKnownOrcaBotIds` ignores directory names containing `:`, `/`, `\`, `..`, or control characters. Unambiguous legacy flat slugs remain untouched without guessing ownership; during v1 `showDiscoveredBots: true` migration, known Orca bot slugs that collide with a harness ID/alias (e.g., `codex`) are stored as `"orca:<slug>"` so they never pin the harness.
- **Boundary notes for Stage/App wiring (`StageStateMachine` / slice 13)**: `hiddenBots`, `placements`, and `peekEdges` already key split Orca entities by `"orca:<slug>"`; `StageStateMachine.setPinned(target:pinned:now:)` should pass `target.identifier` (`"orca:<slug>"`) instead of stripping `:` via `BotIdNormalizer.normalize`, and `applySnapshot` should match `config.pinnedBots.contains(entityId)` in addition to unambiguous legacy non-harness flat slugs. Stand-ins (`unknownFields["proxyBots"]`) round-trip untouched and `PetAssetLoader` already checks `config.botPets["orca:<slug>"] ?? config.botPets[slug]`.

## Reference Notes (Open-Source Patterns Reviewed)

Standard POSIX/Darwin primitives (`openat`, `O_NOFOLLOW`, `fstat`, `lstat`, `S_ISLNK`, `renameat`, `fsync`, `flock`, `DispatchSource.makeFileSystemObjectSource`) were used directly with zero third-party dependencies. Relevant public references checked:

- [`apple/swift-system` `FileDescriptor.swift`](https://github.com/apple/swift-system/blob/main/Sources/System/FileDescriptor.swift) (`O_NOFOLLOW` open flag semantics)
- [`apple/swift-system` `Constants.swift`](https://github.com/apple/swift-system/blob/main/Sources/System/Internals/Constants.swift) (POSIX constant bindings)
