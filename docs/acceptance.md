# Acceptance Guide & Dual-Repository Verification Matrix (`v0.5.0`)

This handbook defines the offline gate, isolated read-only smoke verification, live macOS acceptance matrices (**standalone zero-Orca users** and **Orca users**), seven-harness / six-terminal checks, lifecycle & crash-recovery checklists, and honesty/gap-registration red lines for **AI Pet Stage** (`OrcaPetStage.app`).

---

## 1. Mandatory Isolation & Safety Rules

1. **Never point live references at a git worktree**: Live `~/.local/bin`, `~/Library/LaunchAgents`, hook configs, and Orca `plugins.lock.json` entries must never reference `orca/workspaces` or a temporary checkout.
2. **Use an isolated prefix, port, and label for tests**: Never run negative/destructive tests against live port `19882`, `~/.config/orca-pet-stage`, `~/.local/share/orca-pet-stage`, or `~/Library/LaunchAgents`. Always choose a random free port (`!= 19882`), a distinct `ORCA_PET_STAGE_PLIST_LABEL` (e.g., `com.local.orca-pet-stage.isolated`), and a `0700` temporary root:

```bash
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ai-pet-stage-accept.XXXXXX")"
chmod 700 "${TEST_ROOT}"
export ORCA_PET_STAGE_ISOLATED=1
export ORCA_PET_STAGE_PORT=29882                       # Must differ from 19882
export ORCA_PET_STAGE_ROOT="${TEST_ROOT}/share"
export ORCA_PET_STAGE_BIN_DIR="${TEST_ROOT}/share/bin"
export ORCA_PET_STAGE_APP_PATH="${TEST_ROOT}/share/OrcaPetStage.app"
export ORCA_PET_STAGE_CONFIG_PATH="${TEST_ROOT}/config/config.json"
export ORCA_PET_STAGE_STATE_PATH="${TEST_ROOT}/share/state.json"
export ORCA_PET_STAGE_TOKEN_PATH="${TEST_ROOT}/share/auth.token"
export ORCA_PET_STAGE_PLIST_DIR="${TEST_ROOT}/LaunchAgents"
export ORCA_PET_STAGE_PLIST_LABEL="com.local.orca-pet-stage.isolated"
export ORCA_PET_STAGE_LOG_PATH="${TEST_ROOT}/logs/stage.log"
export ORCA_PET_STAGE_DISABLE_SMAPPSERVICE=1
```

3. **Keep `scripts/smoke.sh` strictly read-only**: `smoke.sh` performs file/permission/signature checks, `GET /health`, unauthenticated `GET /state` (`401` guard), authenticated `GET /state` (`200` redacted v2 summary matching `SecurityCore.buildStatePayload`, without `active_interactions`), `LaunchAgents` `KeepAlive` inspection, and optional read-only Orca plugin status checks. Negative write/rejection tests (`POST /config -> 403`, uninstall, purge, rollback) belong strictly in isolated unit/script suites (`test-package.sh`, `test-smoke.sh`, `test-install-tools.sh`, `test-tools.sh`).
4. **Normalize trailing slashes**: Test runs should cover both `TMPDIR="$d"` and `TMPDIR="$d/"` (and env paths with trailing slashes or `//`).

---

## 2. Acceptance Red Lines (No Mock-for-Live Substitution)

The following items **must be recorded honestly in the Gap Register (§8)** whenever unverified on real hardware/infrastructure. Mocks, unit tests, ad-hoc signatures, or geometric fixtures **never** count as live sign-off:

1. **Uninstalled AI CLIs or terminal/editor apps**: Any harness CLI or terminal host not physically installed and exercised in an interactive session on macOS must be marked `NOT RUN (not installed)` — never inferred from hook JSON fixtures or candidate bundle IDs.
2. **Developer ID signing, notarization & Gatekeeper**: Offline ad-hoc signing (`codesign -s -`) and mocked `notarytool` / `stapler` / `spctl` runs (`distributionClass: "mocked-test-only"`) never satisfy release distribution. Only a real `arm64 + x86_64` universal build signed with Developer ID Application, `notarytool` `Accepted`, stapled, and passing `spctl --assess --type execute` on a clean macOS machine yields `releaseReady: true`.
3. **Final approved model-pet artwork (`assets/model-pets/`)**: Runtime geometric fallback packs and unit-test WebP fixtures verify the loader contract only. Missing or unapproved final art packs must remain flagged as `gap: "missing_model_pets"` until approved public packs with valid SHA-256 digests and non-NC licenses are bundled.
4. **Skipped checks in `scripts/check.sh` / `scripts/smoke.sh`**: Any check printing `SKIPPED` (such as `orca CLI not found`, `ORCA_PET_STAGE_CHECK_SKIP_ORCA=1`, missing `tsc`/`@types/node`, missing `gitleaks`, missing `test-docs.sh`, or unset `ORCA_PET_STAGE_PRIVATE_TERMS_FILE`) is **not verified** and must never be reported as passed.

---

## 3. Dual User Acceptance Matrices

### 3.1 Standalone Zero-Orca Open-Source User Matrix

Run with `PATH="/usr/bin:/bin:/usr/sbin:/sbin"` (or `ORCA_PET_STAGE_CHECK_SKIP_ORCA=1` / `ORCA_PET_STAGE_SKIP_ORCA=1`) so Orca is completely absent.

| # | Area | Command / Action | Expected Result | Status |
| --- | --- | --- | --- | --- |
| S1 | Offline gate (zero Orca) | `ORCA_PET_STAGE_CHECK_SKIP_ORCA=1 bash scripts/check.sh` | Swift tests, Release builds (`OrcaPetStage` + `StageHelper`), `shellcheck`, `py_compile`, `test-tools.sh`, `test-install-tools.sh`, `test-package.sh` (trailing-slash `TMPDIR`), `test-smoke.sh`, `gitleaks`, and path hygiene all run cleanly; Orca plugin checks explicitly print `SKIPPED`. | `[ ]` |
| S2 | Fresh install (zero Orca) | `bash scripts/install.sh` (or `--app-bundle <path>` without CLT) | Installs `OrcaPetStage.app` (`AI Pet Stage`), co-located `bin/{notify-stage.sh,StageHelper}`, `KeepAlive=false` and default `RunAtLoad=false` plist (single `SMAppService.mainApp` login-item source); never calls `orca` CLI or modifies plugin dirs. | `[ ]` |
| S3 | Read-only smoke check | `ORCA_PET_STAGE_SKIP_ORCA=1 bash scripts/smoke.sh` | Verifies `.app`, helpers (non-symlink, exec, SHA-256, signature summary), `0600` token, `GET /health` minimal JSON, unauth `GET /state -> 401`, auth `GET /state -> 200` redacted v2 summary (validates `runtime_state`, `connected_harness_count`, `total_active_sessions`, `total_badge_count`, `has_any_asking`, `orca_split_named_bots`, `orca_connection`, `harnesses`, no `active_interactions`), no legacy `KeepAlive=true` plist; explicitly prints Orca `SKIPPED`. | `[ ]` |
| S4 | First-run onboarding | Open app with 0 connected tools | App stays resident as a menu-bar icon (does not auto-open Settings on launch); clicking Settings in the menu bar or reopening the app opens the `Pets` tab with the first-run onboarding banner; procedural companion renders cleanly with zero external artwork; `stage-guide` never persists to `config.json`/`state.json`. | `[ ]` |
| S5 | Connect & handshake | Settings -> `Pets` -> preview diff -> `Backup & Apply` -> run real tool turn | Diff redacts `~/` and secrets; creates `0600` `.bak.*`; status stays amber `Waiting` (`pending_handshake`) until a real authenticated v2 event arrives, then turns green `connected`. | `[ ]` |
| S6 | Standalone uninstall | `bash scripts/uninstall.sh` (then optional `--purge`) | Revokes managed hooks **first**, stops LaunchAgent, removes `.app`, helpers, and token while keeping `config.json`, `state.json`, and `backups/` unless `--purge` is passed. | `[ ]` |

### 3.2 Orca User Matrix (Optional Bridge Plugin)

Run on a macOS host with Orca (`>= 1.4.300`) installed; plugin remains **explicit opt-in** and never auto-approves permission fingerprints.

| # | Area | Command / Action | Expected Result | Status |
| --- | --- | --- | --- | --- |
| O1 | Offline gate (with Orca) | `bash scripts/check.sh` | Runs full standalone suite plus isolated-copy `orca plugin validate`, `orca plugin test`, `orca plugin check` (and `tsc --noEmit` when `tsc` + `plugin/node_modules/@types/node` are present, else prints explicit `SKIPPED`). No `.orca/` pollution in repo. | `[ ]` |
| O2 | Opt-in plugin staging | `bash scripts/install.sh --with-orca-plugin` | Stages plugin and validates; never passes `--approve`. On exit code `3`, prints `PLUGIN_APPROVAL_REQUIRED` and leaves approval to user inside Orca UI. | `[ ]` |
| O3 | Minimal permissions & card | Inspect approved `local.orca-pet-stage` in Orca | Declares only `workspace:read` + `agent:read`, four `onError: "pass"` hooks, single minimal status card (`Running`/`Paused`/`Disabled`, connected count, active session count, `Open Pet Settings`, `Split Orca bots`). No removed v0.4 engineering controls. | `[ ]` |
| O4 | Read-only smoke check | `bash scripts/smoke.sh` | Checks `local.orca-pet-stage` via `orca plugin list` and verifies `plugins.lock.json` does not reference `orca/workspaces`. | `[ ]` |
| O5 | `Open Pet Settings` | Click button or status bar item inside Orca | Sends empty-body `POST /ui/open-settings`; brings native Settings window to front even when paused or disabled. | `[ ]` |
| O6 | `Split Orca bots` toggle | Flip toggle on Orca card | Sends `POST /orca/presentation` (`{"orca_split_named_bots": bool}` only), re-reads `GET /state`, expands `orca:<botId>` inside Orca only (or merges into `orca`) without losing active sessions or leaking `group-*` folders. | `[ ]` |
| O7 | Error persistence | Stop app or mismatch token / occupy port | Card displays persistent `auth_failed`, `port_conflict`, `incompatible`, or `unreachable` banner without auto-dismissing until recovery. | `[ ]` |
| O8 | Orca-mode uninstall | `bash scripts/uninstall.sh` | Revokes hooks **and** disables/uninstalls `local.orca-pet-stage` **before** removing LaunchAgent, helpers, and `.app`. If `orca plugin uninstall` fails, aborts and retains helpers/app/backups. | `[ ]` |

---

## 4. Seven-Harness Live Capability Table

Verify each tool physically installed on the test Mac (mark uninstalled tools `NOT RUN (not installed)`). Verify tool identity stays strictly separate from skin names and no LLM model name is guessed from a tool name.

| Harness (`canonical` / `key`) | Config Target | Expected Hook Contract | Live Checks Required | Installed? / Status |
| --- | --- | --- | --- | --- |
| Claude Code (`claude-code` / `claude`) | `~/.claude/settings.json` | `PreToolUse`, `PostToolUse`, `Stop`, `StopFailure`, `PreCompact`, `Notification` (`timeout: 5s`); empty stdout | Working activities (`reading`/`coding`/`running_cmd`/`searching`/`compacting`), structured `asking`, `Stop` -> `done`, `StopFailure` -> `failed`, existing user hooks preserved | `[ ]` |
| Codex (`codex` / `codex`) | `~/.codex/hooks.json` | `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Stop`, `Interrupt` (`timeout: 5s`); empty stdout; **never edits `config.toml`** | User confirms `/hooks` trust inside Codex before expecting events; handshake turns green only after first real v2 event; `Interrupt` -> `failed` | `[ ]` |
| DeepSeek Harness (`deepseek-harness` / `dsh`) | `~/.dsh/hooks.json` | `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PermissionRequest`, `PreCompact`, `Notification`, `Stop`, `Interrupt`; empty stdout | Requires hook bridge plugin (e.g., `@deepseek-ai/dsh-hooks-codex`); installer detects bridge read-only and never auto-installs it | `[ ]` |
| Antigravity (`antigravity` / `antigravity`) | `~/.gemini/config/hooks.json` | Top-level `"orca-pet-stage"` only: `PreInvocation`, `PostToolUse`, `Stop` (no `PreToolUse`); always prints `{}` | Sibling keys preserved; separate from Gemini CLI; noise tools ignored; cancel -> `idle`/`cancellation`; unclosed stdin pipe never hangs | `[ ]` |
| Cursor (`cursor` / `cursor`) | `~/.cursor/hooks.json` | `version: 1`, `failClosed: false`, `timeout: 2s`: `beforeSubmitPrompt` (`{"continue": true}`), `postToolUse`, `postToolUseFailure`, `preCompact`, `stop` (`{}`) | Never blocks Cursor even if Stage is stopped or token invalid; `cwd_basename` sanitized | `[ ]` |
| Gemini CLI (`gemini-cli` / `gemini`) | `~/.gemini/settings.json` | `BeforeAgent`, `BeforeTool`, `AfterTool`, `AfterAgent`, `PreCompress`, `Notification` (`timeout: 5000ms`, `name: "orca-pet-stage"`); prints `{}` | Strictly separate from `~/.gemini/config/hooks.json`; structured `ToolPermission` -> `asking` | `[ ]` |
| OpenCode (`opencode` / `opencode`) | `~/.config/opencode/plugins/orca-pet-stage.js` | Non-blocking ESM plugin spawning helper detached via argv (`unref()`) | Foreign `orca-pet-stage.js` rejected on install; clean removal on uninstall; `permission.asked` -> `asking`, `session.idle` -> `done` | `[ ]` |

---

## 5. Six-Terminal & Host Focus Verification Table

Verify follow visibility, exact PID/start-time matching, double-click jump-to-app, and **no fallback to Orca** on failure. Focus guarantees activating the owning `.app` only (never promises exact tab/pane switching or launching closed apps).

| Terminal / Editor Host | Bundle ID | Verification Checks | Installed? / Status |
| --- | --- | --- | --- |
| Apple Terminal | `com.apple.Terminal` | `follow` shows pet when frontmost; double-click focuses exact running instance; exit/PID change returns unavailable (no Orca fallback) | `[ ]` |
| iTerm2 | `com.googlecode.iterm2` | Same as above + `TERM_PROGRAM=iTerm.app` / ancestor `libproc` check | `[ ]` |
| Ghostty | `com.mitchellh.ghostty` | Same as above + multi-window instance behavior (refuses guessing on ambiguous multi-instance bundle-only match) | `[ ]` |
| Warp | `dev.warp.Warp-Stable` / `dev.warp.Warp-Preview` | Same as above; confirm bundle ID of installed channel | `[ ]` |
| VS Code | `com.microsoft.VSCode` / `com.microsoft.VSCodeInsiders` | Same as above + ensure Electron nested helpers are skipped in favor of top-level `.app` | `[ ]` |
| Cursor | `com.todesktop.230313mzl4w4u92` | Same as above + verify `TERM_PROGRAM=vscode` + `CURSOR_TRACE_ID` does not mis-bind to VS Code | `[ ]` |

**Supplementary host rows**:

| Context | Expected Behavior | Status |
| --- | --- | --- |
| SSH / Mosh / tmux / screen / zellij | Suppresses unreliable host metadata; active pet displays temporarily with concise `"未识别终端"` / `"Unrecognized terminal"` hint; double-click refuses focus without guessing Orca. | `[ ]` |
| Orca built-in terminal (`com.stablyai.orca`) | Independent CLI session *without* `parent_session_id` / `ORCA_AGENT_SESSION_ID` remains visible when Orca is frontmost and focuses Orca legitimately. | `[ ]` |
| Extra candidate terminals (`Alacritty`, `Kitty`, `WezTerm`, `Hyper`, `Tabby`, `Zed`, JetBrains) | Verified only if physically installed; otherwise register as `NOT RUN` (see `docs/hosts.md`). | `[ ]` |

---

## 6. Core Runtime & Desktop Acceptance Checklist

### 6.1 Multi-Session Concurrency (`×N`) & Arbitration
- [ ] Run `>= 2` concurrent sessions of the same harness across two terminals/windows:
  - `×N` badge counts **strictly** `asking` + `working` (`done`/`failed`/`idle` excluded); renders `×2`..`×99+` when `>= 2`, amber when `asking`.
  - Precedence strictly holds `asking > failed > working > done > idle`: a finishing background session never masks or clears an older `asking` session.
  - Double-click routes to the winning session's verified host binding; menu bar submenu shows at most `5` sessions with overflow routing to Settings -> `Pets`.
  - Stationary `working` session stays calm (no perpetual `.running` moonwalk); only actual horizontal displacement plays locomotion frames.

### 6.2 Nested Anti-Duplicate Rendering
- [ ] Child harness event carrying `parent_session_id` (or propagated from `ORCA_AGENT_SESSION_ID` inside an Orca-managed PTY) matching an active Orca session folds/suppresses creating a duplicate standalone harness pet.
- [ ] Delayed parent arrival within `500 ms` buffer merges cleanly without double-rendering.
- [ ] Two unrelated sessions sharing the same `cwd_basename` (without `parent_session_id` / `ORCA_AGENT_SESSION_ID`) do **not** fold together.
- [ ] Switching `Split Orca bots` (`orca:<botId>` <-> `orca`) leaves zero ghost duplicates and preserves all non-Orca harness pets.

### 6.3 Menu Bar, Settings Window, Login Item & Quit Without Respawn
- [ ] **Status bar icon**: `NSStatusItem` stays strongly retained; monochrome `isTemplate` pixel icon in normal/paused states (light & dark menu bars, notch displays); amber `!` non-template badge with localized VoiceOver readout on `asking`.
- [ ] **Unified menu**: Status bar and pet right-click share identical ordering, skin choices (`Auto (<name>)`, dynamic model packs, built-in pixel fallback), reversible hide/pin/free-roam/unpeek, pause 1h / resume, `Recall All Pets`, `Settings…` (`⌘,`, enabled even while paused/disabled), and `Quit` (`⌘Q`).
- [ ] **Single Settings window**: 3 tabs (`Pets`, `Behavior` with strictly 4 aligned controls, `Advanced` with field docs, safe redacted diagnostics copy, uninstall all, reset all); `⌘1`/`⌘2`/`⌘3`, `⌘W` hides without quitting, `Esc` closes sheets; `orcapet://settings?tab=pets|behavior|advanced` focuses window; second instance launch hands off via `SingleInstanceLock` + `DistributedNotificationCenter` and exits `0`.
- [ ] **Login item (`SMAppService.mainApp`)**: Single login-item source (installer defaults to `RunAtLoad=false` and `KeepAlive=false`, avoiding dual LaunchAgent auto-start); reflects live OS status (`enabled` / `requiresApproval` / `notFound`); never auto-registers on launch or unregisters on quit.
- [ ] **Quit never restarts**: With `KeepAlive: false`, quitting via `⌘Q`, `SIGTERM`, or `SIGINT` exits `0`, removes status item, releases `instance.lock`, and does **not** respawn.
- [ ] **Desktop polish & security**: Screen lock and fullscreen occlusion suppress stage while preserving anchors/pins/`asking`; `⌥ Option` hover passthrough clicks through cleanly; edge peek ignores multi-monitor inner seams; `asking` bubble never dims and suppresses live TTS overlay; `asking` sound dedups per `(entityId, sessionKey, turnId)`; custom TTS commands reject shells/metacharacters/redirects/untrusted events and re-verify revision-bound local `0600` receipt.

---

## 7. Install, Upgrade, Uninstall, Power-Loss Rollback & Dual-Repo Checklist

### 7.1 Lifecycle & Recovery
- [ ] **Clean install**: `install.sh` installs `OrcaPetStage.app`, `bin/{notify-stage.sh,StageHelper}`, `KeepAlive=false` / default `RunAtLoad=false` plist (single `SMAppService.mainApp` login source), and `0600` `state/resource-deployment.json`; rejects symlinks, hardlinks, group/world-writable dirs, and ownership mismatches.
- [ ] **Upgrade & legacy `KeepAlive: true` migration**: Existing `KeepAlive: true` plist is backed up verbatim (`0600`) with `legacy-launchagent.meta.json` (`"hadKeepAlive": true`) before rewriting to `KeepAlive: false`.
- [ ] **Mid-upgrade failure rollback**: Simulated `launchctl bootstrap` failure rolls back `.app`, `notify-stage.sh`, `StageHelper`, plist, and metadata to prior version without leaving partial state.
- [ ] **Power-loss / crash mid-upgrade recovery drill** (isolated test dir):
  1. Confirm backups exist under `<install-dir>/backups/install-<timestamp>-<pid>/` (`0700` dir, `0600` `.bak` files), hook backups under `~/.local/share/orca-pet-stage/backups/hooks/<harness>/` (or `<config>.bak.<timestamp>`), and config/state backups (`config.json.v1.bak`, `state.json.v1.bak`).
  2. Verify no leftover `.tmp-app-*`, `.tmp-bin-*`, `.tmp-*.plist.*`, or `.tmp-resource-deployment.json.*` directories/files remain after recovery.
  3. Restore `.app`, `bin/{notify-stage.sh,StageHelper}`, and `legacy-launchagent.plist` if needed, verify SHA-256 against `resource-deployment.json`, verify `plutil -lint`, verify token mode `0600`, and re-run `scripts/smoke.sh`.
  4. Confirm concurrent external edits to config/hooks are not silently overwritten during restore (`RevisionExpectation` / `(dev, ino, sha256)` checks).
- [ ] **Safe uninstall**: `uninstall.sh` revokes hooks and optional Orca plugin **before** removing helpers/app; injecting a hook JSON syntax error or plugin uninstall failure aborts immediately and retains helpers, `.app`, plist, and backups. Default uninstall preserves `config.json`, `state.json`, and `backups/`; `--purge` removes them after rejecting unsafe paths (`/`, `$HOME`, `/tmp`, symlinks).

### 7.2 Dual-Repository (Private Monorepo vs. Public Open-Source Repo) Release Checklist
- [ ] Confirm clean separation: internal monorepo history, governance files, and local ops scripts stay private; only the sanitized `orca-pet-stage/` contents are synced to the standalone public open-source repository.
- [ ] Run `ORCA_PET_STAGE_PRIVATE_TERMS_FILE=<external-blocklist> bash scripts/check.sh` (blocklist stored **outside** the repo) — zero hits for private names, host usernames, absolute paths, or worktree refs.
- [ ] Confirm `gitleaks detect --no-git --source orca-pet-stage --redact --no-banner` reports zero leaks.
- [ ] Inspect `release-report.json` produced by `scripts/package-release.sh --mode release --arch universal`:
  - `releaseReady == true`
  - Real inside-out signing (`StageHelper` -> `OrcaPetStage` -> `OrcaPetStage.app`, `--options runtime --timestamp`, no `--deep` on signing)
  - `notarytool submit --wait` returned `Accepted`, `stapler staple` + `stapler validate` passed, `spctl --assess --type execute` passed on a clean macOS machine
  - `preinstalledModelPets` matches approved public `manifest.json` packs only (zero private/retracted/NC-license assets)
- [ ] Confirm no `.DS_Store`, `__pycache__/`, `.build/`, `.swiftpm/`, `.orca/`, `node_modules/`, `dist/`, `auth.token`, `config.json`, or `state.json` exist inside the `.app` bundle or public tree.
- [ ] Never run `git push --all` or `git push --mirror`; push only explicit target branches after owner approval.

---

## 8. Verified Baseline & Gap Register

### Offline & Isolated Baseline Status (`v0.5.0`)

- **Swift unit tests**: `216+` tests passing offline (`swift test`, default concurrency) inside isolated temporary `HOME`/`TMPDIR`/SwiftPM scratch paths.
- **HTTP security & v2 state contract**: `GET /state` enforces Bearer auth (`401` unauthenticated, `200` redacted v2 summary without `active_interactions` or sensitive fields); `POST /config` (all `/config` HTTP routes) returns `403` because local `config.json` is strictly single-writer inside the native app.
- **Login & quit lifecycle**: Default `RunAtLoad=false` and `KeepAlive=false` keep `SMAppService.mainApp` as the single login-item source and ensure quitting (`⌘Q`/`SIGTERM`/`SIGINT`) never auto-restarts.
- **Nested anti-duplicate guard**: `ORCA_AGENT_SESSION_ID` propagation and `parent_session_id` folding prevent duplicate standalone pets inside Orca-managed sessions.
- **First-run UX**: Launches silently to the persistent menu-bar icon; opening Settings from the menu bar or reopening the app shows the first-run onboarding banner on `Pets`.

### Remaining Unverified / Live Gaps

Only items that have **not** been exercised on real hardware, credentials, or final assets are listed below:

| Item | Category | Status | Owner / Next Action |
| --- | --- | --- | --- |
| Uninstalled external CLIs (Claude Code, Cursor, Gemini CLI, OpenCode) & terminals (iTerm2, Ghostty, Warp, VS Code, Cursor) | Live hardware | `NOT RUN (not installed on test host; see docs/hosts.md)` | Real-machine interactive acceptance pass |
| Universal `arm64 + x86_64` Developer ID Application signing, Apple notarization, stapling & Gatekeeper | Release signing | `GAP` (offline ad-hoc / mocked tests only; `releaseReady: false`) | Release owner with Developer ID & Notary credentials |
| Live `SMAppService.mainApp` approval UX, native GUI & VoiceOver (`NSStatusItem`, light/dark/notch, multi-monitor fullscreen, lock/unlock, `DistributedNotificationCenter` reopen) | Live hardware | `NOT RUN (requires signed .app in live GUI session)` | Real-machine GUI acceptance pass |
| Live Orca `1.4.315` PTY `ORCA_AGENT_SESSION_ID` vs. bridge plugin `sessionId` field correlation | Live integration | `NOT RUN (requires live Orca 1.4.315 PTY + plugin session)` | Real-machine comparison against running Orca `1.4.315` |
| Local `tsc --noEmit` & external private-terms blocklist scan | Static / hygiene | `SKIPPED` when `tsc` + `plugin/node_modules/@types/node` are absent (see `docs/orca.md`) or `ORCA_PET_STAGE_PRIVATE_TERMS_FILE` / `ORCA_PET_STAGE_FORBIDDEN_TERMS_FILE` is unset | Run in CI/maintainer environment with `typescript@7.1.2`, `@types/node@26.6.12`, and external blocklist |
| Final approved `assets/model-pets/` packs | Artwork | `GAP` (`missing_model_pets`; runtime uses procedural fallback) | Artwork delivery & manifest review |

### Sign-Off Record (Copy per Release Candidate)

```text
Version / Commit SHA:
Tester / Machine (model, macOS version, arch):
Mode: [ ] Standalone zero-Orca   [ ] Orca (>= 1.4.300)
Offline gate (check.sh): PASS / FAIL / PASSED-WITH-SKIPS (list skipped items)
Smoke check (smoke.sh):  PASS / FAIL (Orca check: RUN / SKIPPED)
Release report ready:    true / false (list gaps)
Uninstalled CLIs/terminals recorded above: YES / NO
Remaining open gaps accepted by owner: YES / NO
```
