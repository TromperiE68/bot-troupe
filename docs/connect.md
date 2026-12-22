# Hook Connection & Installer Contract (`HookInstaller` / `integrate-tools.py`)

This document describes the v0.5.0 hook installation, preview/apply, generation handshake, backup/restore, and security contract implemented by `OrcaPetStageCore/HookInstaller.swift` and the compatible developer CLI `scripts/integrate-tools.py`.

The native macOS GUI uses `HookInstaller` directly with **zero Python, Orca, or developer-tool runtime dependencies** (pure `Foundation`, `CryptoKit`, and `Darwin`).

---

## 1. Stable Production Helper Path

Production hook commands written by `HookInstaller` and by default in `scripts/integrate-tools.py` reference **only**:

```text
~/.local/share/orca-pet-stage/bin/notify-stage.sh
```

with `StageHelper` co-located in the same directory:

```text
~/.local/share/orca-pet-stage/bin/StageHelper
```

- Source checkout / git clone / worktree paths are **never** emitted as defaults.
- Paths containing spaces, apostrophes, or shell metacharacters are POSIX single-quoted (`shellQuotePOSIX` / `shlex.quote`).
- OpenCode uses `node:child_process` `spawn(NOTIFY_SCRIPT, args, ...)` with direct argv passing (no shell interpolation).
- Both `notify-stage.sh` and `StageHelper` are checked before planning/applying in production mode: regular file, no symlink, single link (`nlink == 1`), owner matches current UID, not group/world-writable (`mode & 0o022 == 0`), and owner-executable (`0o100`).
- Legacy hook entries pointing to an old clone path or missing `--connection-id` are flagged with `needsMigration = true` and cleanly migrated to the stable path with a fresh generation ID.

---

## 2. Supported Tools (7 Harnesses)

Each tool may only touch its designated configuration file under `~`:

| Harness ID | Installer key | Target path | Format & registered events | Tool-specific limitations / behavior |
| --- | --- | --- | --- | --- |
| `claude-code` | `claude` | `~/.claude/settings.json` | JSON `hooks`: `PreToolUse`, `PostToolUse` (matcher `*`), `Stop`, `StopFailure`, `PreCompact`, `Notification` (`timeout: 5` s) | Preserves all user hooks, `env`, and unknown keys. |
| `codex` | `codex` | `~/.codex/hooks.json` | JSON `hooks` (or existing top-level events): `UserPromptSubmit`, `PreToolUse`, `PostToolUse` (matcher `.*`), `Stop`, `Interrupt` (`timeout: 5` s) | **Never edits `config.toml` or any TOML file.** User must run `/hooks` inside Codex to trust newly added hooks before events fire. |
| `deepseek-harness` | `dsh` | `~/.dsh/hooks.json` | JSON `hooks`: `UserPromptSubmit`, `PreToolUse`, `PostToolUse` (matcher `.*`), `PermissionRequest`, `PreCompact`, `Notification`, `Stop`, `Interrupt` (`timeout: 5` s) | Requires a hook bridge plugin (e.g. `@deepseek-ai/dsh-hooks-codex`) to load `hooks.json`. Read-only detection under `~/.dsh/`; **never auto-installs the bridge.** |
| `antigravity` | `antigravity` | `~/.gemini/config/hooks.json` | JSON top-level `"orca-pet-stage"` block: `PreInvocation`, `PostToolUse` (matcher `*`), `Stop` (`timeout: 5` s) | Strictly separate from Gemini CLI (`~/.gemini/settings.json`). No `PreToolUse` hook; preserves sibling top-level keys. |
| `cursor` | `cursor` | `~/.cursor/hooks.json` | JSON `version: 1` + `hooks`: `beforeSubmitPrompt`, `postToolUse`, `postToolUseFailure`, `preCompact`, `stop` (`timeout: 2` s, `failClosed: false`) | Explicit fail-open (`failClosed: false`) so Cursor is never blocked. |
| `gemini-cli` | `gemini` | `~/.gemini/settings.json` | JSON `hooks`: `BeforeAgent`, `BeforeTool`, `AfterTool` (matcher `.*`), `AfterAgent`, `PreCompress`, `Notification` (`name: "orca-pet-stage"`, `timeout: 5000` ms) | Strictly separate from Antigravity (`~/.gemini/config/`). Detection checks `~/.gemini/settings.json` or `gemini` in `PATH` (never `~/.gemini/config` alone). |
| `opencode` | `opencode` | `~/.config/opencode/plugins/orca-pet-stage.js` | Non-blocking ESM plugin (`OrcaPetStagePlugin`) spawning helper detached with `unref()` and silenced error handlers | Only modifies or removes files carrying the explicit `// orca-pet-stage` managed header plus plugin signature. |

Note: Orca is not configured via `HookInstaller` (`unsupportedHarness`); Orca uses its optional plugin bridge.

---

## 3. Security, Conflict Handling & Atomic Writes

1. **Allowlisted locations & directory-FD traversal**: Every path component from `~` downward is traversed via `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` and verified via `fstat` (`S_IFDIR`, owner == current UID, `(mode & 0o022) == 0`). Missing parent directories are created component-by-component with `mkdirat(..., 0o700)`.
2. **File validation**: Target files reject symlinks (including dangling symlinks), hardlinks (`nlink > 1`), non-regular files, ownership mismatch, group/world-writable modes (`mode & 0o022 != 0`), oversized files (`> 4 MiB` JSON / `> 256 KiB` JS), invalid UTF-8, invalid JSON, and **duplicate JSON keys**.
3. **TOCTOU defense (preview -> apply)**:
   - `previewInstall` / `previewUninstall` / `previewRestore` records `parentDir` `(dev, ino)` plus target `FileRevision` `(dev, ino, mode, sha256)` (or `existed == false`).
   - Plans are single-use and expire after `planTTLMs` (default 15 minutes).
   - `apply(planId:)` re-opens parent directories with `O_NOFOLLOW`, acquires `flock(LOCK_EX)`, re-reads the target under the lock, and aborts with `concurrentModification` if the file, inode, mode, SHA-256, or parent directory changed after preview.
4. **Explicit managed-entry matching & unknown conflicts**:
   - Entries are recognized as managed only via the explicit `orca-pet-stage` marker (`name` / Antigravity key / OpenCode managed header) or a strict POSIX-parsed simple invocation of `notify-stage.sh` (or stable `StageHelper`) with that tool's exact hook flag and optional known event / `--connection-id`.
   - Unmanaged user hooks (including commands that merely mention `orca-pet-stage` as an argument to another program) and unknown JSON keys are preserved verbatim.
   - Ambiguous or malformed entries referencing `notify-stage.sh` / `StageHelper` / `orca-pet-stage` (e.g., shell chaining `&&`, unknown flags, foreign items inside the Antigravity `orca-pet-stage` block, non-object `hooks`, foreign `orca-pet-stage.js`) **refuse to write** and explain the conflict.
5. **Private raw-byte backup, same-volume atomic replace & safe rollback**:
   - `HookInstaller` stores raw original bytes (`0600`) and integrity metadata (`*.meta.json`, `0600`, SHA-256) in `~/.local/share/orca-pet-stage/backups/hooks/<harness>/` (`0700`).
   - `scripts/integrate-tools.py` stores private raw-byte backups (`0600`) next to the target as `<name>.bak.<timestamp>`.
   - Updates write to a unique temp file created via `openat(..., O_CREAT | O_EXCL | O_NOFOLLOW)` in the **same directory** (same volume), call `fchmod` (preserving existing safe mode or `0600`/`0644` for new files), `fsync(tempFD)`, re-verify the target entry, call `renameat`, and `fsync(parentDirFD)`.
   - Directory `flock(LOCK_EX)` retries `EINTR` (bounded at 1024 retries) and refuses to execute or write on any other lock error; `LOCK_UN` is invoked only after `LOCK_EX` succeeds.
   - On any partial failure — including post-replace/post-unlink failures on the **current** item before finalize (e.g., backup metadata or state persistence failure) and prior items in `uninstallAll()` / multi-tool Python `install`/`uninstall`/`disconnect` — rollback runs **outside** the original `flock` descriptor in strict reverse order, restoring raw original bytes/modes or unlinking newly created files. It verifies `(dev, ino, mode, sha256)` (or absence for unlinked files) before touching disk so external concurrent edits are never overwritten, leaves recoverable backups intact on skipped or failed rollbacks (reported in `rollbackSkippedConcurrentChanges`, `rollbackFailedPaths`, and `retainedBackupPaths`), and suppresses observer notifications, generation changes, and stdout success lines for rolled-back items.
6. **Redacted previews**: `IntegrationFileChange.unifiedDiff`, `targetPath`, `backupPath`, and `stableHelperPath` redact home prefixes (`~/...`). Context and removed lines in `unifiedDiff` also redact `Bearer` tokens, common token prefixes (`sk-`, `ghp_`, `gho_`, `github_pat_`, `xoxb-`, `xoxp-`, `AKIA`), and string values of keys matching sensitive names (`token`, `secret`, `password`, `api_key`, `authorization`, `credential`, `private_key`, `cookie`, `access_key`).

---

## 4. Generation (`--connection-id`), Idempotency & Handshake Contract

Each installed hook command passes `--connection-id <id>` (validated strictly: `1...128` chars from `[A-Za-z0-9._-]`).

- **Idempotency**: Re-previewing or re-applying on an already-valid config referencing the stable helper path with a current `--connection-id` and zero drift reuses that ID, sets `changeKind = .unchanged`, emits no backup, leaves the file untouched, does not bump `generation`, and preserves a verified `.connected` state.
- **Generation rotation**: Any effective change (first install, migration from old clone path, missing `--connection-id`, duplicate/outdated entry repair) mints a fresh `connection_id` (excluding retired IDs), bumps `generation`, retires the previous ID, clears `lastHandshakeAtMs`, and sets `state = .pendingHandshake`.
- **Disconnect / Uninstall**: Retires the previous `connection_id`, bumps `generation`, clears `connectionId` / `hookWrittenAtMs` / `lastHandshakeAtMs`, and sets `state = .notConnected` — even if the config file had already been removed externally.
- **Real handshake only**: Neither file existence nor helper checks nor health probes ever transition a harness to `.connected`. Only `recordVerifiedHandshake(harness:connectionId:eventOccurredAtMs:)` (invoked by the app wiring layer upon accepting a real authenticated v2 event matching the current `connection_id` with `eventOccurredAtMs >= hookWrittenAtMs`) transitions `.pendingHandshake` -> `.connected`.
- **State persistence**: Lightweight generation metadata is persisted privately (`0600`) at `~/.local/share/orca-pet-stage/state/hook-connections.json` (when `persistConnectionState == true`). On `detectStatus(for:)`, a saved `.connected` state is honored **only** if the on-disk config still exists cleanly without migration/conflict and carries that exact `connection_id`.

### Public Integration API for Slices 11 (UI) and 13 (App / `SessionStore` Wiring)

```swift
// Initialization (zero Python / Orca / dev-tool dependency)
let installer = HookInstaller(config: HookInstallerConfig())

// 1. Subscribe to generation & handshake changes (called outside internal lock)
let token = installer.addConnectionObserver { event in
    // event.harness, event.previous, event.current, event.reason, event.changedAtMs
    // Bridge to SessionStore:
    //   .installedPendingHandshake / .reconnectedPendingHandshake ->
    //       sessionStore.beginPendingHandshake(harness:connectionId:hookWrittenAtMs:note:)
    //   .disconnected / .uninstalled / .restored ->
    //       sessionStore.disconnect(harness:clearSessions:reason:)
    //   .error ->
    //       sessionStore.markConnectionError(harness:errorCode:note:)
}

// 2. Preview -> user confirms diff -> apply
let status = installer.detectStatus(for: .codex)
let plan = try installer.previewInstall(for: .codex)
// Render plan.files[*].unifiedDiff, plan.trustInstruction, plan.bridgeNote, plan.warnings
let result = try installer.apply(planId: plan.planId) // result.connectionState == .pendingHandshake

// 3. Validate incoming event generation / verify handshake (Slice 13)
if installer.isCurrentConnectionId(connId, for: harness) {
    installer.recordVerifiedHandshake(
        harness: harness,
        connectionId: connId,
        eventOccurredAtMs: event.occurredAtMs
    )
}

// 4. Read current generation / snapshots (Slice 11)
let rec = installer.currentConnection(for: .codex)
let snap = installer.currentConnectionSnapshot(for: .codex)
let allSnaps = installer.allConnectionSnapshots()

// 5. Disconnect, uninstall all (with rollback), backup & restore
let disc = try installer.disconnect(harness: .codex)
let batch = installer.uninstallAll()
let backups = installer.listBackups(for: .claudeCode)
let restorePlan = try installer.previewRestore(backupId: backups[0].backupId)
let restored = try installer.apply(planId: restorePlan.planId)

installer.removeConnectionObserver(token)
```

---

## 5. Developer Python CLI (`scripts/integrate-tools.py`)

Retains full backward compatibility with the original commands while sharing the same merge, validation, escaping, redaction, and generation semantics:

```sh
python3 orca-pet-stage/scripts/integrate-tools.py status [--json]
python3 orca-pet-stage/scripts/integrate-tools.py preview <tool|all> [--json]
python3 orca-pet-stage/scripts/integrate-tools.py install <tool|all> [--dry-run] [--connection-id <id>] [--json]
python3 orca-pet-stage/scripts/integrate-tools.py uninstall <tool|all> [--dry-run] [--json]
python3 orca-pet-stage/scripts/integrate-tools.py disconnect <tool|all> [--dry-run] [--json]
python3 orca-pet-stage/scripts/integrate-tools.py restore <tool> --backup <path> [--dry-run]
```

Options:
- `--home <dir>`: Override target home directory (for isolated offline tests).
- `--notify-script <path>`: Override helper path (dev/offline tests only; default is always `<home>/.local/share/orca-pet-stage/bin/notify-stage.sh`, never the script's directory). Prints a warning to stderr when a non-canonical path is used (suppressed under `--json`).
- `--connection-id <id>`: Pass an explicit generation ID; otherwise reused on identical config or minted fresh (`conn_<16 hex>`) on install/migration.
- `--expected-sha256 <hex>`: Abort write if the existing target file digest changed after preview (single-tool install/uninstall/restore).
- `--diff` / `--dry-run`: Print planned action (and redacted unified diff for `preview` / `--diff`) without writing files or backups.

`status --json` preserves all existing fields (`home`, `notify_script`, `tools[*].{tool,detected,config_path,config_exists,installed,hook_entries,error,note}`) and adds `config_path_display`, `connection_id`, `connection_state` (never `"connected"` from disk inspection), `needs_migration`, `legacy_paths`, `has_conflict`, and `bridge_detected` (for `dsh`).

---

## 6. Offline Verification vs. Unverified Scope

- **Offline verified in this slice**:
  - `HookInstallerTests` (`swift test`): all 7 formats, legacy clone path migration, simulated clone removal/move while invoking the installed hook, spaces/quotes/metacharacters in `HOME`, conflict refusal, duplicate JSON keys, idempotency, disconnect + reconnect generation rotation, handshake verification gating, symlink/dangling-symlink/parent-symlink/hardlink/ownership/writable-mode rejections, TOCTOU swap after preview, partial-failure rollback skipping concurrent edits, backup/restore integrity, observer notifications, and preservation of user hooks & unknown keys.
  - `scripts/test-install-tools.sh`: isolated fake `HOME` tests for `scripts/integrate-tools.py` covering all 7 tools, preview redacted diff, legacy migration, simulated clone move, idempotency, conflict/symlink/hardlink/permission/TOCTOU guards, `--expected-sha256`, backup/restore, generation rotation, OpenCode JS syntax check (`node --check` when available), and cross-check against a temp copy of commit `719fc78`'s `StageHelper` + `notify-stage.sh` + `scripts/test-tools.sh` (when run from a repo checkout with `719fc78` available).
- **Not verified in this slice (requires integration/live pass)**:
  - Native UI rendering (Slice 11) and `SessionStore` live event wiring (Slice 13).
  - Real `install.sh` deployment into `~/.local/share/orca-pet-stage/bin/`.
  - Real interactive Codex `/hooks` trust prompt, DSH bridge loading, and live tool invocations across all 7 apps.

---

## 7. GitHub References & Reuse Decisions

Searched via `gh search` using generic keywords only:

- **Official tool specs referenced**:
  - https://github.com/openai/codex (`codex-rs/hooks/src/declarations.rs`, `codex-rs/tui/src/bottom_pane/hooks_browser_view.rs`, `codex-rs/tui/src/startup_hooks_review.rs`, `Apache-2.0`) — Confirmed matcher-group `hooks.json` layout and `/hooks` trust review flow.
  - https://github.com/google-gemini/gemini-cli (`docs/hooks/reference.md`, `Apache-2.0`) — Confirmed `settings.json` hook keys (`name`, `type`, `command`, `timeout` in ms, `description`) and `BeforeTool`/`AfterTool` matcher schema.
  - https://github.com/deepseek-ai/deepseek-harness (`docs/config-catalog.md`, `MIT`) — Confirmed `@deepseek-ai/dsh-hooks-codex` and `@deepseek-ai/dsh-hooks-claude-code` experimental bridge plugins.
  - https://github.com/anomalyco/opencode (`services/site/src/docs/v1/content/plugins.mdx`, `MIT`) — Confirmed global local plugin directory `~/.config/opencode/plugins/` and `tool.execute.before` hook contract.
  - https://github.com/anthropics/claude-code — Official Claude Code repository reference.
- **Swift libraries evaluated and not adopted**:
  - https://github.com/apple/swift-system (`Apache-2.0`), https://github.com/mcudich/HeckelDiff (`MIT`), https://github.com/jflinter/Dwifft (`MIT`) — **Not adopted** to preserve `OrcaPetStage`'s zero external dependency posture; Darwin POSIX `*at()` calls and Swift stdlib `CollectionDifference` provide the required security and diffing behavior directly.
- **Community references noted (not adopted)**:
  - https://github.com/safedep/gryph (`agent/cursor/hooks.go`) — Public code-search confirmation of Cursor `beforeSubmitPrompt` / `failClosed` hook contract.
