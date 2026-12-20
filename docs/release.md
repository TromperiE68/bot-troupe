# Release, Standalone Installation & First-Launch Resource Deployment (`v0.5.0`)

This document describes the standalone macOS packaging, installation, uninstallation, binary first-launch resource deployment, and signing/notarization workflow for **AI Pet Stage** (`OrcaPetStage.app`).

## 1. Branding & Compatibility

| Property | Value | Notes |
| --- | --- | --- |
| Display name (`CFBundleDisplayName` / `CFBundleName`) | `AI Pet Stage` | Neutral multi-tool desktop brand |
| Bundle filename | `OrcaPetStage.app` | Preserved for compatibility with existing installs and tools |
| Executable | `Contents/MacOS/OrcaPetStage` | Preserved for LaunchAgent/hook compatibility |
| Default bundle ID | `com.local.orca-pet-stage` | Overridable via `--bundle-id` for Developer ID distribution |
| Minimum OS | macOS 13.0 | `LSUIElement = true`, `NSHighResolutionCapable = true` |
| URL scheme | `orcapet://` | `CFBundleURLName = <CFBundleIdentifier>.url` in `Info.plist` |
| Config / state / token | `~/.config/orca-pet-stage/config.json`, `~/.local/share/orca-pet-stage/{state.json,auth.token}` | Existing data paths preserved verbatim |
| Stable helper directory | `~/.local/share/orca-pet-stage/bin/{notify-stage.sh,StageHelper}` | Co-located wrapper + Mach-O helper (never points into git clone dirs) |

Inside `OrcaPetStage.app`:

```text
OrcaPetStage.app/Contents/
├── Info.plist
├── MacOS/OrcaPetStage
├── Helpers/StageHelper
└── Resources/
    ├── bin/notify-stage.sh
    └── model-pets/          # Optional; approved manifest packs only
```

## 2. Standalone Installation (`scripts/install.sh`)

- **Zero Orca dependency**: Installs and starts without Orca CLI or Orca.app.
- **Source build or prebuilt bundle**: Builds both `OrcaPetStage` and `StageHelper` with `swift build -c release` by default, or installs from `--prebuilt-dir <dir>` / `--app-bundle <path>` (binary `--app-bundle` install does not require Xcode Command Line Tools).
- **Same-volume atomic replacement**: Stages the `.app` bundle and co-located helpers inside the destination directories, verifies device ID equality (`stat -f '%d'`), rejects symlinks/hardlinks/ownership mismatches/group-or-world-writable permissions, creates raw `0600` backups under `<install-dir>/backups/install-<timestamp>-<pid>/`, and rolls back app bundle, helpers, LaunchAgent plist, and metadata automatically on failure.
- **Login-item single source of truth (`RunAtLoad=false`, `KeepAlive=false`)**: Defaults to both `<key>KeepAlive</key><false/>` and `<key>RunAtLoad</key><false/>` and sets `ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD=0` in the plist environment (plus `"smAppServiceHandoff": true` in deployment metadata) so quitting never restarts and macOS 13+ `SMAppService.mainApp` remains the sole login-item source even when launched via `launchctl kickstart`. Initial launch runs via `launchctl kickstart` (or `open`). Legacy `KeepAlive=true` plists are backed up verbatim (`0600`) with metadata before switching to `KeepAlive=false`.
- **Legacy compatibility flags**: `--run-at-load` explicitly opts into `RunAtLoad=true` (sets `ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD=1`); `--smappservice-handoff` and `--no-run-at-load` remain accepted and keep `RunAtLoad=false`.
- **Optional Orca plugin (explicit opt-in only)**: Never installs, enables, or approves the Orca plugin by default. Even when `--with-orca-plugin` is passed, `--approve` is never invoked; exit code `3` logs `PLUGIN_APPROVAL_REQUIRED` and leaves permission approval strictly to the user.

## 3. First-Launch Resource Deployment (`ResourceInstaller.swift`)

`stage-app/Sources/OrcaPetStage/ResourceInstaller.swift` provides pure-Swift (`Foundation`, `CryptoKit`, `Darwin`, `ServiceManagement`) deployment for binary `.app` launches with zero CLT, Python, or Orca runtime dependencies:

- Deploys `notify-stage.sh` and `StageHelper` to the stable `bin/` directory via `openat(..., O_NOFOLLOW)`, cooperative directory `flock(LOCK_EX)`, same-volume `fstat` device check, `fchmod(0755)`, `fsync`, and `renameat`.
- Validates source Mach-O headers (`requireMachOHelper: true` in production) and rejects symlinks, hardlinks, ownership mismatches, and writable modes.
- Saves raw `0600` backups before upgrades and rolls back modified files only when `(dev, ino, sha256)` still matches what was written (avoiding clobbering concurrent external edits).
- Skips cleanly with `.skippedNoBundledHelper` during unbundled `swift run` development runs.
- Migrates legacy `KeepAlive=true` LaunchAgents safely: backs up exact raw bytes (`0600`), verifies `Label` and `ProgramArguments[0]` ownership, supports `SMAppService.mainApp` handoff (preserving the original plist if registration fails), sets `KeepAlive=false` so quitting never restarts, and defers `launchctl bootout` when running under the same LaunchAgent label to avoid self-`SIGTERM`.
- Exposes `inspectBundledModelPets()` and `verifyCoLocatedHelperHealth()`. Runtime launch-at-login status and toggling belong exclusively to `LoginController` (`OrcaPetStageCore.LoginItemStatus`); `ResourceInstaller` uses a migration-scoped `LegacyMigrationLoginStatus` strictly for one-time legacy `KeepAlive=true` handoff.

### Integration API Example (for `StageController` Wiring)

```swift
let config = try ResourceInstallerConfig.fromEnvironment()
let installer = ResourceInstaller(config: config)

let report = try installer.ensureResourcesAndReport(
    migrateLegacyAgent: true,
    enableLoginItem: nil // optional one-time handoff intent; runtime toggle lives in LoginController
)
// report.outcome: .installed | .upgraded | .upToDate | .skippedNoBundledHelper
// report.modelPets: approvedAssetIds, count, hasGap
// report.legacyAgentMigration: backupURL, outcome, pendingBootoutOnExit

let health = installer.verifyCoLocatedHelperHealth()
```

In `ORCA_PET_STAGE_ISOLATED=1` mode, `ResourceInstallerConfig.fromEnvironment()` requires explicit `ORCA_PET_STAGE_PORT` (not `19882`), `ORCA_PET_STAGE_ROOT`, `ORCA_PET_STAGE_CONFIG_PATH`, `ORCA_PET_STAGE_STATE_PATH`, `ORCA_PET_STAGE_TOKEN_PATH`, and `ORCA_PET_STAGE_PLIST_DIR` (not `~/Library/LaunchAgents`), enforces a non-live LaunchAgent label, and disables both real `launchctl` and real `SMAppService`.

## 4. Safe Uninstallation (`scripts/uninstall.sh`)

Strict order of operations:

1. **Revoke managed external entries first**: Runs `integrate-tools.py uninstall all` (or checks known tool configs for dangling helper references if `integrate-tools.py` is absent) and disables/uninstalls the optional Orca plugin if present. If any revocation fails or dangling references remain, `uninstall.sh` **aborts immediately and retains** `StageHelper`, `notify-stage.sh`, `OrcaPetStage.app`, plist, and backups with recovery instructions.
2. **Stop and remove LaunchAgent plist**: Calls `launchctl bootout` (mocked in `--isolated`), removes the plist, and reminds the user to remove the Login Item under System Settings if `SMAppService` handoff was recorded.
3. **Remove binaries**: Default removes `OrcaPetStage.app`, `bin/{notify-stage.sh,StageHelper}`, `plugin/`, and `auth.token` while preserving `config.json`, `state.json`, and `backups/`. `--purge` additionally deletes config, state, token, logs, and backups after rejecting unsafe paths (`/`, `$HOME`, `/tmp`, symlinks).

## 5. Optional Approved Model-Pet Assets (`assets/model-pets/`)

Both `install.sh` and `package-release.sh` support generic optional packs:

```text
assets/model-pets/
├── manifest.json
└── <asset-id>/
    ├── pet.json
    └── spritesheet.webp
```

No fixed 7-pack list is required, and LLM skins remain decoupled from tool identities. Validation fails closed when `assets/model-pets/` contains any entry:

- Requires `manifest.json` (`schemaVersion: 1`, no duplicate JSON keys, regular non-symlink single-link file).
- Every asset entry must have a strict lowercase slug matching `^[a-z0-9][a-z0-9_-]{0,63}$` (dots forbidden; reserved tool names/aliases, `stage-guide`, `__procedural__`, `auto`, `none`, `null`, `undefined`, `__none__`, and `model:`/`preinstalled:` prefixes rejected), matching `path`, `reviewStatus: "approved"`, `distribution: "public"`, `retracted: false`, an allowed non-NC/non-private `license`, and exact lowercase SHA-256 digests covering every file in `<asset-id>/`.
- Requires `pet.json` with matching `id` and `spritesheetPath: "spritesheet.webp"` alongside `spritesheet.webp` (`.png` and arbitrary spritesheet filenames are rejected).
- Rejects unmanifested directories/files (including `.DS_Store`), symlinks, hardlinks, group/world-writable permissions, disallowed extensions, and mismatched `pet.json` IDs.
- Missing `assets/model-pets/` succeeds in dev builds (runtime uses procedural fallback) and is explicitly reported as `gap: "missing_model_pets"` in `release-report.json` during formal releases (or exits non-zero when `--require-model-pets` is passed).

> **Loader alignment note**: `PetAssetLoader` loads independent `Contents/Resources/model-pets/<asset-id>/` packs alongside `Contents/Resources/harness-pets/<integrationKey>/` using the same strict slug, reserved-identifier, and `spritesheet.webp` contract. Packaging stages only approved `assets/model-pets/<asset-id>/` packs and never bundles private or retracted assets.

## 6. Release Packaging, Signing & Notarization (`scripts/package-release.sh`)

Offline ad-hoc builds and formal distributable releases are strictly separated:

| Flag / Mode | Architecture | Signing | Notarization / Gatekeeper | `releaseReady` |
| --- | --- | --- | --- | --- |
| `--mode dev` (default) | `universal`, `native`, `arm64`, or `x86_64` | Ad-hoc (`-`) with `--options runtime` | Skipped; writes `-dev-adhoc.zip` | Always `false` |
| `--mode release` | Strictly `universal` (`arm64` + `x86_64`) | Inside-out Developer ID Application, `--options runtime --timestamp` (no `--deep` on signing) | `notarytool submit --wait` (`Accepted`) -> `stapler staple` -> `stapler validate` -> `spctl --assess` | `true` only when real cert, notary, staple, and Gatekeeper all pass |
| `--isolated --tools-dir <mock>` | Mocked pipeline test only | Mocked tools | Mocked tools | Always `false` (`distributionClass: "mocked-test-only"`) |

`--mode release` fails closed (never falls back to ad-hoc) if any prerequisite is missing, and emits `release-report.json` listing exact gaps (`missing_developer_id_identity`, `developer_id_identity_not_in_keychain`, `missing_notarization_credentials`, `missing_model_pets`, `local_bundle_id`, etc.).

Supported notarization auth modes (never echoed):

1. `--notary-profile <name>` or `NOTARYTOOL_KEYCHAIN_PROFILE` (preferred)
2. `ASC_KEY_PATH` + `ASC_KEY_ID` + `ASC_ISSUER_ID`
3. `APPLE_ID` + `APPLE_TEAM_ID` + `APPLE_APP_SPECIFIC_PASSWORD` (ephemeral CI runners only)

Inside-out signing order:

1. `OrcaPetStage.app/Contents/Helpers/StageHelper`
2. `OrcaPetStage.app/Contents/MacOS/OrcaPetStage`
3. `OrcaPetStage.app`

Verification order: `codesign --verify --strict` (helper) -> `codesign --verify --deep --strict` (bundle) -> `notarytool submit --wait` -> `stapler staple` -> `stapler validate` -> `spctl --assess --type execute`.

Bundle hygiene rejects `.DS_Store`, `__pycache__`, `*.bak*`, `auth.token`, `config.json`, `state.json`, symlinks, and `orca/workspaces` references before signing.

## 7. Mandatory Isolation Flags

`install.sh`, `uninstall.sh`, `package-release.sh`, and `ResourceInstaller` share these environment variables (and matching CLI flags):

- `ORCA_PET_STAGE_ISOLATED=1` / `--isolated`
- `ORCA_PET_STAGE_PORT` (must differ from `19882` in isolated mode)
- `ORCA_PET_STAGE_ROOT`, `ORCA_PET_STAGE_BIN_DIR`
- `ORCA_PET_STAGE_CONFIG_PATH`, `ORCA_PET_STAGE_STATE_PATH`, `ORCA_PET_STAGE_TOKEN_PATH`
- `ORCA_PET_STAGE_PLIST_DIR`, `ORCA_PET_STAGE_PLIST_LABEL` (must differ from `com.local.orca-pet-stage`), `ORCA_PET_STAGE_LOG_PATH`
- `ORCA_PET_STAGE_LAUNCHCTL_BIN`, `ORCA_PET_STAGE_ORCA_BIN` (mock executables for isolated testing)
- `ORCA_PET_STAGE_DISABLE_SMAPPSERVICE=1`, `ORCA_PET_STAGE_NO_GUI=1`

## 8. Verification Scope vs. Unverified Items

- **Offline verified (`scripts/test-package.sh`)**: Zero-Orca install, bundle metadata (including `orcapet://` URL scheme via `PlistBuddy`), default `RunAtLoad=false`/`KeepAlive=false` and legacy `--run-at-load` opt-in, helper deployment, inside-out ad-hoc signing & `--app-bundle` `CDHash` preservation, legacy `KeepAlive=true` backup & rewrite, rollback on upgrade & fresh-install failure, symlink/hardlink/group-writable/permission-denied refusal, optional Orca plugin without auto-approve, managed-entry-first uninstall & fail-safe retention, `--purge`, `model-pets` manifest approval/rejection matrix, fail-closed release prerequisite checks, mocked inside-out signing/notarization/stapling/Gatekeeper sequence, and compiled Swift harness tests for `ResourceInstaller.swift`.
- **Not verified offline (requires real release environment / live GUI pass)**:
  - Actual `arm64` + `x86_64` cross-compilation of full AppKit `OrcaPetStage` + `StageHelper` on universal toolchain.
  - Real Developer ID Application certificate signing, Apple Notary Service submission, ticket stapling, and Gatekeeper assessment on a clean macOS machine.
  - Live `SMAppService.mainApp` registration/approval UI in System Settings -> Login Items.
  - Real `install.sh` / `uninstall.sh` execution against a live user session and `StageController` runtime integration.
  - Final approved `assets/model-pets/` packs (none bundled yet; gap reported honestly).

## 9. GitHub References Checked

Searched via `gh search` with generic keywords; zero external runtime dependencies were added:

- [`swiftlang/swift-package-manager`](https://github.com/swiftlang/swift-package-manager) — Referenced `--triple` release build workflow in SwiftPM docs.
- [`getagentseal/codeburn`](https://github.com/getagentseal/codeburn) and [`Saffsanity/sill`](https://github.com/Saffsanity/sill) — Referenced universal SwiftPM `.app` packaging patterns (scripts implemented cleanly from scratch).
- [`gnuradio/gnuradio`](https://github.com/gnuradio/gnuradio), [`99designs/aws-vault`](https://github.com/99designs/aws-vault), and [`turscar/macos-codesign-notarize`](https://github.com/turscar/macos-codesign-notarize) (`BSD-2-Clause`) — Referenced hardened-runtime inside-out `codesign`, `notarytool`, and `stapler` ordering.
- [`amebalabs/TRex`](https://github.com/amebalabs/TRex), [`alin23/Lunar`](https://github.com/alin23/Lunar), and [`alienator88/HelperToolApp`](https://github.com/alienator88/HelperToolApp) — Referenced macOS 13+ `SMAppService.mainApp` registration conventions.
- Note: GitHub code search rate limit (`HTTP 403`) was hit on follow-up code queries; repository search and prior matches were sufficient and no external code was copied.
