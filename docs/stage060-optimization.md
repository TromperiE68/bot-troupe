# Stage v0.6 Settings / Managed Pack Deletion Optimization

Baseline: `3d905c4` (`stage060-opt`). All changes stay inside `orca-pet-stage/` (sources, tests, and docs); no merge, push, release, or live-user data mutation.

## 1. Safety and UX changes

### P0 — Reversible managed-pack removal

- **Stable identity, no fuzzy lookup**: `ManagedPetPackRow` now carries a stable ID (`origin + canonical directory`, or managed `managed|canonicalPath` with separate device/inode and manifest digest checks), the exact filesystem path (never shown raw), exact `botPets` bindings and an ambiguity flag. The old `findUserPack` redacted-path/alias fallback and the reducer's looks-like matching by `id`/`selectionId`/`directoryName` are gone. Selection uses the stable ID. Refresh clears it on identity replacement and cancels confirmation on any row or binding change.
- **Ownership and scope**: only direct, independent child directories under the managed root (`~/.config/orca-pet-stage/pets` in production; injected temp root in tests), owned by the current UID, mode without group/other write, non-symlink, non-hardlinked regular file tree and valid regular `pet.json` are eligible. External dirs, custom sidekicks, `stamps/pets`, config sources, preinstalled/model packs, explicit import paths and generated procedural packs stay read-only.
- **Serialized, revalidated Trash move**: `ManagedPetPackDeletionService` performs an in-process canonical-path guard plus `flock(LOCK_EX|LOCK_NB)` on the actual pack directory, revalidates root/containment, directory-entry identity, device/inode, manifest id + SHA-256 and the full independent file tree immediately before moving. `trashItem` is injectable; production uses `FileManager.trashItem(at:resultingItemURL:)`. There is no `removeItem` fallback. The entire directory (including original extra files) moves and the returned Trash URL is preserved.
- **Snapshot / CAS config cleanup**: config is rechecked against the confirmed snapshot revision before touching disk. On success the write uses `RevisionExpectation.matches` and clears only the exact confirmed raw `botPets` keys whose current value still matches the confirmed raw value; unrelated bots/tools with the same pack-like name remain untouched. Full `botPets` (tools, online/offline Orca bots, legacy aliases) is resolved through the real `PetResolver`; any ambiguous raw token that could target the pack rejects deletion until config is explicit.
- **Rollback / recovery**: a failed config write moves the pack back from Trash and verifies the restored manifest/tree. If the original path is occupied or the Trash copy/location is missing, the UI reports the original directory, the returned Trash location (or that it was unavailable) and the failure reason instead of hard-deleting anything.
- **Discovery generation**: `PetResolver` issues monotonic discovery generations; `publishDiscovery(_:generation:)` rejects older scans. Both `SettingsModel` and `StageController.reloadAssetsAndBots` publish through it, so a slow older scan cannot overwrite a newer result. `StageController` refreshes resolver consumers, `SettingsModel` thumbnails/selection/pending row, resident bots and visible stage windows after publication.

### P1 — Settings layout and collapsible lists

- When setup is needed, onboarding comes first in `Pets`. Pending registration shows an inline wait for first activity; only one primary connect action is emphasized, and `Skin` / `换装` actions stay secondary. Skin picker try-on remains transient (Save persists, Cancel restores).
- Orca Bot list and Advanced installed-pack list are independently collapsible with always-visible counts (including 0). Collapse state lives in `SettingsViewState` and survives refreshes. The Orca `Split named bots` switch sits outside the collapsible content so it remains reachable.
- Advanced rows use stable IDs, show long names with tail truncation and paths with middle truncation, show a short bilingual read-only hint for external packs, and an ambiguity hint instead of a destructive button. Move-to-Trash confirmation lists the pack name, directory name and every affected binding; Cancel has no filesystem/config side effects.
- Offscreen UI evidence (generic synthetic fixtures, temp paths only): `tests/ux/evidence-stage060/` — light/dark, 760×620 and 480×420 narrow, onboarding empty state, expanded/collapsed lists, read-only/ambiguous rows. `tests/ux/settings_fixture_harness.swift` also verifies the SettingsModel delete/cancel/fake-Trash/callback flow end-to-end.

### P2 — Hot-path reduction

- `SettingsModel` caches per-discovery-version pack display/provenance/stable identity (`originKind` + managed identity) instead of re-walking the filesystem on every sync.
- Bindings are resolved once per sync into a reverse path → bindings index instead of scanning the full Orca roster for every pack.
- `PetResolver` builds explicit-id/dir/name lookup indexes once per discovery publication; duplicate auto-resolve for harness cards is skipped when no explicit skin is set.
- Cache keys include canonical path/source so same-name different-origin packs do not collide and thumbnails invalidate on real replacement.

## 2. Benchmark (same machine, synthetic 50-bot roster + 0/50/200 packs)

Reproducible harness: `tests/perf/settings_sync_bench.swift`; raw rounds: `tests/perf/results/baseline-round{1,2,3}.json` and `post-round{1,2,3}.json`. Each round measures per-operation main-thread elapsed; values below are the **median of the three round p95s**. Baseline source was extracted from `3d905c4`; only a temp-copy env hook supplied the synthetic managed root so packs classified as managed (no production code changed). Post runs use the injectable temp root. Every fixture uses `TMPDIR` temp dirs and never opens live config/state/pets.

| Packs | Operation | Baseline p95 | Final p95 | Change |
| --- | --- | ---: | ---: | ---: |
| 0 | Open Pets + render | 110.01 ms | 111.94 ms | +1.7% |
| 0 | Refresh | 4.18 ms | 4.25 ms | +1.5% |
| 0 | Expanded Advanced render | 20.88 ms | 22.89 ms | +9.7% |
| 0 | Collapse Orca / Advanced + render | n/a | 103.63 / 23.70 ms | — |
| 50 | Open Pets + render | 133.38 ms | 114.28 ms | -14.3% |
| 50 | Refresh | 17.66 ms | 5.19 ms | -70.6% |
| 50 | Expanded Advanced render | 72.72 ms | 67.57 ms | -7.1% |
| 50 | Collapse Orca / Advanced + render | n/a | 110.43 / 26.74 ms | — |
| 200 | Open Pets + render | 176.31 ms | 120.25 ms | -31.8% |
| 200 | Refresh | 55.27 ms | 8.61 ms | -84.4% |
| 200 | Expanded Advanced render | 2275.62 ms | 196.10 ms | -91.4% |
| 200 | Collapse Orca / Advanced + render | n/a | 103.94 / 25.87 ms | — |

The final Swift sources and harness were compiled with `swiftc -O`. Three sequential runs followed the offline checks in a temporary HOME and TMPDIR. Both harnesses warm up with Pets and Advanced renders at 760×620 and a refresh. These are wall times for warm main-thread operations including PNG encoding for renders, not frame times. Each sample uses 50 synthetic Bot directories, synthetic in-memory images and no explicit skin bindings. Disk decoding, a fully populated binding map and live pointer interactions were not measured.

The archived baseline uses 12 opens, 20 refreshes and 12 Advanced renders per round. Final runs use 20, 40 and 25 respectively, plus 25 collapses per list. With nearest-rank p95, 12 observations yield the maximum. Treat small differences as directional. The baseline toggle did not collapse the visible list, so it is excluded. Median final batch CPU seconds for 0 / 50 / 200 packs were 10.09 / 11.31 / 14.26. There is no matching baseline CPU measurement.

## 3. Verification

| Check | Result |
| --- | --- |
| `swift test` | **327 tests / 24 suites passed on rerun**. The first run under concurrent compilation exceeded the 500 ms HookAdapter server join limit (550 ms). |
| `bash orca-pet-stage/scripts/check.sh` (isolated temp HOME/TMPDIR) | **14 passed, 2 skipped, 0 failed** — skips: `tsc` not installed; private-terms blocklist env unset |
| `bash orca-pet-stage/scripts/accept-isolated.sh --mode isolated` | **passed** (empty/single/multi generic fixtures + docs registry check) |
| Isolated E2E fixture (`settings_fixture_harness.swift`) | **passed**: cancel has no side effects; confirm moves whole pack to fake Trash; clears Codex + offline Bot bindings; preserves external/other bindings and external pack; invokes config/discovery callbacks; collapse survives refresh |
| Core regression suite (`ManagedPetPackDeletionTests`) | **11 tests passed**: same-name/different-origin, offline Bot/tool binding resolution, ambiguous rejection, symlink/hardlink/permissions/traversal rejection, replacement rejection, restore, write-failure rollback, unrecoverable recovery hint, config snapshot rejection, concurrent serialization |
| UI evidence | 11 synthetic PNGs + `e2e-summary.json` under `tests/ux/evidence-stage060/` |

**Not exercised here**: real Finder Trash/Put Back UI (production `FileManager.trashItem` wrapper is compile-checked; tests intentionally use a fake Trash so no real files move), full VoiceOver/mouse traversal, real 200-pack expanded SwiftUI frame smoothness beyond offscreen render timing, live Orca host process/Finder interaction, and the two skipped `check.sh` sub-checks. The `StageController` live window refresh path was built and reviewed, while the E2E fixture validates the shared `SettingsModel`/`PetResolver` callback and fake-Trash transaction boundary.

### Review limits

- The fixture ran against an injected fake Trash. Sending Escape directly to the confirmation sheet closed it without a move. The test window did not become key, so Command-1 and Command-3 were inconclusive.
- The managed root check rejects a symlink at the root entry. It does not independently reject every ancestor symlink. The final path-based Trash call and the restore using plain rename still have races with external replacements. No adversarial swap during those calls was tested.
- Ambiguity detection counts user paths after filtering out built-ins. Case-only path differences on case-sensitive volumes and active desktop previews require additional coverage. The fixture verifies explicit tool and offline Bot bindings.

## 4. GitHub research and trade-offs

Searches used generic keywords only (e.g. `FileManager trashItem Swift`, `trashItem issue macOS`, `O_NOFOLLOW Swift`, `SwiftUI DisclosureGroup settings`), via `gh search` / `gh api` on 2026-12-21. No third-party dependency was added (zero-dependency SwiftPM posture preserved).

| Reference | License / maintenance | Decision |
| --- | --- | --- |
| [`macmade/Memories` `AppModel.swift`](https://github.com/macmade/Memories/blob/1f9a577d3cd8547ff0183dcc9e59001df41c491b/Memories/App/AppModel.swift) | MIT, pushed 2026-07-11 | Reference for injecting the `trashItem` closure at the app boundary; implemented in-repo, not adopted as a dependency. |
| [`Time-Appliances-Project/Time-Card` `ProfileLibrary.swift`](https://github.com/Time-Appliances-Project/Time-Card/blob/df22efdb3205eadf0a3fd70d1ff96499284819ec/DRV/MacOS/App/ProfileLibrary.swift) | NOASSERTION, pushed 2026-12-21 | Reference for re-reading/verifying before trashing; not adopted (unclear SPDX metadata). |
| [`samalone/Hasami` issue #4](https://github.com/samalone/Hasami/issues/4) | No SPDX metadata, active 2026-12 | Confirms `FileManager.trashItem` is Darwin-only; no dependency added. |
| [`sindresorhus/trash`](https://github.com/sindresorhus/trash) | MIT, pushed 2026-09-18 | Mature Node CLI; not adopted (Node runtime vs native Swift; no shelling out). |
| [`nivekuil/rip`](https://github.com/nivekuil/rip) | GPL-3.0, pushed 2024-04 | Not adopted (GPL + Rust CLI); only reviewed Trash UX expectations. |
| [`OpenEmu/OpenEmu` `BIOSFile.swift`](https://github.com/OpenEmu/OpenEmu/blob/1d205104640d8410659d321809889cbfd06b99a9/OpenEmu/BIOSFile.swift) | No SPDX metadata, pushed 2025-10 | Reference for `trashItem(at:resultingItemURL:)`; not adopted (license metadata missing). |
| [`KKeygen/idv-login` `cloud_sign_enclave.swift`](https://github.com/KKeygen/idv-login/blob/ed16eeee83a6648268f1832c298213e96fa0e333/tools/cloud_sign_enclave.swift) | GPL-3.0, pushed 2026-12-15 | Reference for descriptor-anchored `open/openat` + `O_NOFOLLOW` path checks; not adopted (GPL + unrelated signer); reimplemented with Darwin POSIX APIs. |
| [`FuzzyIdeas/Clop` `MCPSettingsPane.swift`](https://github.com/FuzzyIdeas/Clop/blob/94cdc5115559ed5a3ea0873e7ad2c65acaa134c6/Clop/MCPSettingsPane.swift) | GPL-3.0, pushed 2026-12-16 | Reference for collapsible settings sections; not adopted (GPL + external app dependency); native SwiftUI DisclosureGroup used. |

[Apple SwiftUsd](https://github.com/apple/SwiftUsd) and [Orchard](https://github.com/andrew-waters/orchard) provided examples of binding native DisclosureGroup expansion. Stage uses its own reducer and imports no example code.

## 5. Backend hardening follow-up (`37b33f0`)

This follow-up keeps all view, frontend copy and display logic untouched; only backend operation layers, backend tests and this report changed.

### 5.1 Verified/fixed findings

1. **Managed-root ancestor symlinks**: `openValidatedManagedRoot` now walks every path component from `/` descriptor-relative with `O_NOFOLLOW` and rejects any symlink that is not a root-owned macOS standard top-level alias with its exact canonical target (`/var -> private/var`, `/tmp -> private/tmp`, `/etc -> private/etc`, `/home -> System/Volumes/Data/home`). Standard `/var/folders/...` temp paths and `/tmp/...` paths still work; user-created ancestor or nested symlinks are rejected before any identity/Trash operation. `verifyManagedUserPackForDeletion` now reuses this validated root descriptor (`openat(rootFD, …)`), preserving symlink-pack error precedence.
2. **Final-verification → Trash TOCTOU**: the verified pack is exclusively renamed (`renameatx_np(..., RENAME_EXCL)`) into a unique private 0700 staging directory (`.orca-pet-stage-staging-<uuid>/pack`) under the trusted managed root. Its device/inode, manifest id/SHA-256 and full independent tree are re-verified through the staging descriptor; only then is the staging path passed to the injectable `trashItem`. If staging verification or Trash fails, the staged entry is restored exclusively to the original path only when free; if the original path is occupied (including an empty directory), the pack remains at a findable staging path and `stagedPackRecoveryRequired(path:detail:)` is thrown. Original-path replacements are never trashed and survive untouched.
3. **Trash/restore overwrite safety**: restore from Trash uses `renameatx_np(RENAME_EXCL)` directly against the trusted root descriptor; an existing destination of any type (including an empty directory created after the precheck) is refused with the Trash copy preserved. Cross-volume/exclusive-unsupported restore fails closed (pack remains at the reported Trash path); no recursive or overwrite fallback exists, and config bindings are cleared only after successful trash + CAS config write.
4. **Binding ambiguity with built-in candidates**: `PetPackBindingResolver.candidateMatches` now tracks a case-exact identity set for user, model and preinstalled candidates plus the actual resolver result (no `compactMap` dropping non-user entries). `PetPackBindingResolution.candidateCount` exposes the full count; built-in + user collisions are ambiguous, while a single built-in-only candidate remains unambiguous and never targets a user row.
5. **SettingsModel identity, occupancy and confirmation revalidation**:
   - Display cache keys are exact-case raw path/selection/id; canonical-path dedup is only after exact-case resolution, and fallback stable IDs keep case/path/selection/id. Two distinct case-only paths are no longer merged.
   - Settings skin-picker preview and a new injectable `occupiedManagedPackPathsProvider` (wired from `StageController` active desktop previews + visible live stage pets) block both request and confirmation with no side effects.
   - Request/confirm require the current managed row set to contain exactly one full `ManagedPetPackRow` equal to the confirmed row (not only stable ID), recheck occupancy again immediately before planning, compare complete fresh bindings (key/entity/name/raw value/resolved path) and keep the config revision check; binding changes invalidate old confirmations.
   - `SettingsModel` remains the sole pack deletion operation layer; StageController only supplies occupancy and refreshes after discovery publication.

### 5.2 Targeted verification

- Core suite: `swift test --filter ManagedPetPackDeletionTests` — **17 tests passed**, including new cases for standard `/var` + `/tmp` vs untrusted ancestor symlinks, final-verify→staging replacement restored and never trashed, private staging path + original replacement survival, restore empty-directory race refused, staged Trash failure recoverable path, built-in/user ambiguity.
- Backend SettingsModel harness: `HOME=<temp> TMPDIR=<temp> <compiled tests/backend/settings_model_deletion_harness.swift>` — **`BACKEND_E2E_OK`** for case-only path dedup, occupied provider/preview guards, binding-change confirmation invalidation, and same-path replacement confirmation refusal.
- Full Swift suite: **333 tests / 24 suites passed, 0 failed**.
- Benchmark recheck after the SettingsModel dedup change (same synthetic 50-bot + 0/50/200 packs harness): refresh p95 4.14 / 4.97 / 8.42 ms, Advanced expanded render p95 26.43 / 75.60 / 199.42 ms, collapse Advanced 24.53 / 25.29 / 25.98 ms — no regression versus the recorded post rounds.
- `check.sh` — **14 passed, 2 skipped, 0 failed** (skips: `tsc` not installed, private-terms blocklist env unset); `accept-isolated.sh --mode isolated` — **passed**; docs index, privacy scan, and gitleaks green.

### 5.3 GitHub evidence (generic searches only, 2026-12-21; no new dependency)

- [`runsecure/hkdfguard-native-mac` `main.swift`](https://github.com/runsecure/hkdfguard-native-mac/blob/c0e6b8b17d407d6530f6dc858e93c41dabdca95e/hkdfguard-cli/Sources/hkdfguard/main.swift) — MPL-2.0, pushed 2026-12-20. Comments and implementation document `renameatx_np RENAME_EXCL` as one atomic step so an entry appearing after a check is never clobbered and a symlink is never followed. Pattern reimplemented with Darwin APIs; not adopted (no external dependency, MPL crate not needed).
- [`ximing/agent-hub` `AnchoredRoot.swift`](https://github.com/ximing/agent-hub/blob/b010e4c2667d0410930573199e27c4b1b444f3fd/swift/FileBackend/Sources/FileBackend/AnchoredRoot.swift) — no SPDX metadata, pushed 2026-12-09. Reference for descriptor-walk component identity checks plus `renameExclusive(from:to:)` using `renameatx_np(RENAME_EXCL)`. Pattern only; not adopted (unrelated backend and missing license metadata).
- [`LunchBox951/pokeemerald-rs` issue #1282](https://github.com/LunchBox951/pokeemerald-rs/issues/1282) — closed issue documenting the exact Unix/macOS gap where a directory created between a `symlink_metadata` refusal and `rename` is still replaced when empty, and recommending `renameat2(RENAME_NOREPLACE)` / `renameatx_np(RENAME_EXCL)` with a regression test. Confirms the restore conflict test and exclusive-rename design; no code adopted.

## 6. Follow-up (`92b4027`): descriptor-relative Trash move and recovery state

### 6.1 Descriptor-relative move into the system Trash directory

- Production no longer calls path-based `trashItem` on a staging path. `PetAssetLoader.systemTrashDirectory(for:)` resolves the volume-appropriate system Trash directory via `FileManager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor:create:)` (macOS 13+ `URL.trashDirectory` fallback). The directory is opened once with `O_NOFOLLOW` and verified as a directory on the **same device** as the verified pack.
- The already-open private staging parent descriptor is retained. The move is `renameatx_np(stagingFD, "pack", trashFD, candidate, RENAME_EXCL)`; the staging parent path is never re-resolved. Candidate names preserve the original directory name (`orbit-pack`) and retry `"name 2"`, `"name 3"`, … with `RENAME_EXCL`, so an existing Trash entry (including an empty directory) is never overwritten.
- After the move, the destination entry is opened relative to `trashFD` and re-verified against the held identity: device/inode, manifest id/SHA-256, independent file tree, selection id, plus source-entry absence. Config bindings are cleared only after this verification and the CAS config write.
- On move failure or destination mismatch, the moved object is restored to staging/original only with `RENAME_EXCL`; if the original path is occupied the pack remains at a findable private staging path (`stagedPackRecoveryRequired(path:detail:)`, with `/.vol/<dev>/<ino>/pack` fallback if the staging parent path itself was replaced). The result retains the Trash directory path/entry and directory device/inode for anchored restore.
- Restore from Trash opens the recorded Trash parent directory, verifies its recorded device/inode and the Trash entry identity, then uses `renameatx_np(trashFD, entry, rootFD, directoryName, RENAME_EXCL)`. A precheck is not trusted alone: an empty directory created after the check is refused by the exclusive rename, and a replaced Trash entry is refused by identity verification. Post-restore identity is verified; a mismatch is moved back to Trash exclusively rather than left at the original path.
- No hard-delete path, no permission change, no cross-volume copy fallback, and no Finder Put Back dependency were added. The explicit legacy test hook (`SettingsDependencies.trashItem` / `deleteManagedUserPack(trashItem:)`) remains only for test-double compatibility and addresses the staged entry through the macOS inode-addressed `/.vol/<dev>/<ino>/pack` path, followed by the same destination verification; production paths with no injected hook use the descriptor-relative system Trash move.

### 6.2 Recovery outcome propagation

- `ManagedPetPackDeletionService` maps `stagedPackRecoveryRequired(path:detail:)` to the existing `ManagedPetPackDeletionOutcome.Status.recoveryRequired(reason:recoveryHint:trashedPath:)` (not `.rejected`), with the recoverable staging path populated and no config write attempted.
- `SettingsModel` now triggers discovery publication for `.recoveryRequired` even when no `PetPackDeleteResult` exists, then refreshes the list/selection: stale pending/selected rows are cleared by `syncData`, the existing `botPets` bindings remain untouched, and `actionErrorMessage` carries the recoverable location and reason through the existing error banner (no frontend view/copy change).
- The backend harness covers the full SettingsModel path: occupied original + failing Trash provider → recoveryRequired, staging copy findable, selectedPackID cleared, row removed, config binding preserved.

### 6.3 Targeted verification

- `swift test --filter ManagedPetPackDeletionTests` (22 tests in suite; 31 with `PetPackDeletionAndNamingTests`): descriptor Trash directory original-name/collision/no-overwrite, original-path replacement survival, last-minute staging-parent swap, staged pack replacement after verification, legacy hook wrong returned object, move failure + occupied original mapping to `recoveryRequired`, restore empty-directory race, restore replaced Trash entry, plus prior root/binding/rollback/concurrency cases.
- Backend harness `tests/backend/settings_model_deletion_harness.swift`: `BACKEND_E2E_OK` for case dedup, occupied/preview guards, binding/replacement confirmation invalidation, and staged recovery state propagation (action error contains staging path, list row removed, selectedPackID cleared, binding intact). Astra UX harness still passes with its injected legacy fake Trash (`E2E_OK` verified with evidence written outside the repo).
- Full Swift suite: **338 tests / 24 suites passed**; `check.sh` 14 passed / 2 skipped / 0 failed; `accept-isolated.sh --mode isolated` passed.
- No real Trash/pet/config was touched: all deletion tests use controlled temp roots and injected fake Trash directories or hooks.

### 6.4 GitHub evidence for this follow-up (generic keywords only)

- [`orchetect/swift-extensions`](https://github.com/orchetect/swift-extensions/blob/4c3246698bcb782b08feb3c3f0136e0a273a15f1/Sources/SwiftExtensions/Extensions/System/FilePath%20and%20URL.swift) — MIT, pushed 2026-09-30; confirms `URL.trashDirectory` usage on macOS 13+.
- [`peryaudo/nashi` Foundation probe](https://github.com/peryaudo/nashi/blob/4de5fe6e198f0e8a0ce4acb7b295989124c05c99/conformance/probes/Foundation/SandboxDirectories/url_trash_precondition.swift) — Apache-2.0, pushed 2026-12-21; compares `URL.trashDirectory` with `FileManager.urls(for: .trashDirectory…)`, supporting the volume-appropriate lookup.
- [`runsecure/hkdfguard-native-mac`](https://github.com/runsecure/hkdfguard-native-mac/blob/c0e6b8b17d407d6530f6dc858e93c41dabdca95e/hkdfguard-cli/Sources/hkdfguard/main.swift) — MPL-2.0; atomic `renameatx_np RENAME_EXCL` comment/pattern (not adopted as a dependency).
- [`ximing/agent-hub` `AnchoredRoot.swift`](https://github.com/ximing/agent-hub/blob/b010e4c2667d0410930573199e27c4b1b444f3fd/swift/FileBackend/Sources/FileBackend/AnchoredRoot.swift) — no SPDX metadata; descriptor-relative exclusive rename pattern (pattern only, no code copied).
- [`LunchBox951/pokeemerald-rs` issue #1282](https://github.com/LunchBox951/pokeemerald-rs/issues/1282) — documents the empty-directory replacement window between refusal check and rename and recommends `RENAME_EXCL`; no code adopted.
- macOS `/.vol/<dev>/<ino>/...` (volfs) is used only as an inode-addressed recovery/hook path when a replaceable parent path may have changed; production Trash movement uses held directory descriptors.

### 6.5 Remaining limits / Astra display notes

- Real Finder Trash / Put Back UX is not exercised (all tests use controlled fake Trash); system Trash directory permissions or external-volume `.Trashes` access failures fail closed into recoverable staging instead of falling back.
- Cross-volume or filesystems without `RENAME_EXCL` fail closed and keep the pack findable; no copy/overwrite fallback is attempted.
- If the staging parent path itself is replaced, the recovery path may be an inode-addressed `/.vol/...` path (terminal-accessible, not a normal Finder-style folder); normal failures retain the nominal managed-root staging path.
- One full `check.sh` attempt hit the unrelated pre-existing `HookAdapterTests` timing assertion (`serverElapsedMs < 500`); the immediate retry passed all 338 Swift tests and the full gate cleanly.
- **Astra display note**: existing error banner already receives the accurate `自动恢复未完成…` / `Automatic recovery did not complete…` message from `SettingsModel` with the recoverable path; no new view is required. `SettingsDependencies` gains optional `trashDirectoryProvider: (URL) -> URL?` for tests; legacy `trashItem` remains supported for existing UX harness compatibility.

## 7. Recovery correctness follow-up (`7817d38` → lease-backed original identity)

### 7.1 Reproduced blocker (before fix)

`ManagedPetPackDeletionTests` originally moved the real staged pack to `originalBackup`, replaced the staged entry with `replacement-pack`, and then asserted that the reported recovery path was the replacement. The assertion was first changed to require the held original's `(st_dev, st_ino)` and original manifest/content. Against `7817d38` this failed reproducibly:

- recovery-path inode `13427003` vs original identity inode `13426996`;
- recovery-path `pet.json` contained `replacement-pack` instead of `orbit-pack`.

Root cause: recovery branches used path-based moves/old Trash paths or moved whatever was named `pack`, instead of consulting the still-open original pack descriptor and verifying the object before moving or reporting it.

### 7.2 Fix: one original-identity recovery path

- `PetPackOriginalLease` owns the open original pack directory descriptor (`O_NOFOLLOW`, locked while staging) and its `ManagedPetPackIdentity`. `verifiedLocation()` uses `F_GETPATH` (with `/.vol/<dev>/<ino>` inode-addressed fallback), then requires the reported path to still be a directory with the same device/inode and re-validates manifest id/SHA-256/tree through the held descriptor. An external rename/move is found at its real location; a replacement or deleted original yields no verified location.
- `PetPackTrashTransaction` keeps the lease open through the config write so rollback can still find the original if the Trash entry was renamed or replaced while the config update was in flight.
- Single recovery judgment: `assessOriginalRecovery` classifies `.inStaging`, `.externalVerified`, `.alreadyAtOriginal`, or `.unconfirmed`; `trashFailureRecoveryError` restores only a verified in-staging original via exclusive rename, reports a verified externally moved original at its real path, never moves a replacement to the original path, and returns the distinct `.originalLocationUnconfirmed(detail)` state with no guessed path when the original cannot be verified. `restoreVerifiedOriginalFromLease` is the config-rollback path: it opens the source parent descriptor, verifies the source entry, uses `RENAME_EXCL`, and re-verifies both destination and held lease after the move; destination objects (including empty directories) are never overwritten.
- Service maps `.stagedPackRecoveryRequired(path:detail:)` to existing `.recoveryRequired` with the verified path; maps `.originalLocationUnconfirmed` to the new distinct `.recoveryLocationUnconfirmed(reason:)` (no path). SettingsModel handles that state by triggering rediscovery publication, rescanning/clearing stale selected rows via existing `syncData`, preserving `botPets` bindings, and showing a no-guessed-path recovery message through the existing error banner.
- Public `restoreTrashedManagedPack` without a lease now verifies the recorded Trash entry anchor: occupied destination returns `.stagedPackRecoveryRequired` at the verified Trash location; a replaced/renamed Trash entry returns `.originalLocationUnconfirmed` instead of moving an unrelated object or reporting the old path.

### 7.3 Targeted coverage and evidence

| Case | Test evidence |
| --- | --- |
| 1. Original replaced by `replacement-pack` | `testStagedPackReplacementAfterVerificationIsRecoverable` + `testReplacementAfterFinalVerificationIsNotTrashed`: recovery path has original device/inode/manifest/content; replacement remains in staging; both preserved |
| 2. Replacement + Trash unavailable | `testReplacementWithUnavailableTrashPreservesBoth`: original verified at its actual moved path; replacement preserved; no false success/no fake Trash move |
| 3. Config failure after Trash original renamed + same-name replacement | `testConfigRollbackAfterTrashRenameAndSameNameReplacement`: lease/F_GETPATH locates renamed original; original restored with `RENAME_EXCL`; wrong same-name Trash replacement untouched; `rolledBack`; binding retained |
| 4. Original cannot be located | `testRollbackOriginalUnlocatableReportsUnconfirmedState` (`recoveryLocationUnconfirmed`, no path, binding retained) and backend SettingsModel harness `testUnconfirmedOriginalStateThroughSettingsModel` (row removed, `selectedPackID == nil`, binding retained, error has no staging/`/.vol` guessed path, no fake Trash state) |
| Additional | staging pack verification replacement; restore empty-directory race; replaced Trash entry; unavailable Trash with occupied original mapping to `recoveryRequired` |

- Targeted: `swift test --filter 'ManagedPetPackDeletionTests|PetPackDeletionAndNamingTests'` — **34 tests passed**.
- Backend harness `tests/backend/settings_model_deletion_harness.swift`: **`BACKEND_E2E_OK`** with staged-recovery and unconfirmed-original SettingsModel scenarios.
- Full Swift suite: **341 tests / 24 suites passed** (one initial run hit the unrelated pre-existing `HookAdapterTests` 500 ms timing assertion; immediate rerun passed cleanly).
- `check.sh` — **14 passed, 2 skipped, 0 failed** (same two environment skips); `accept-isolated.sh --mode isolated` — **passed**; all tests use temporary roots and fake Trash only; no real Trash/pet/config touched.
- Benchmark not rerun: this follow-up changes only failure/recovery branches, not the list sync/render hot path.

### 7.4 GitHub evidence for this follow-up (generic searches only)

- [`keybase/client` `ShareFiles.swift`](https://github.com/keybase/client/blob/1b25959bc055068074a0b40f33f97577905f8408/rnmodules/kb-common/src/ShareFiles.swift) — BSD-3-Clause, pushed 2026-12-19; uses `fcntl(fd, F_GETPATH, …)` to obtain real paths for open descriptors (pattern only, no dependency).
- [`gnachman/iTerm2` `KittyImageController.swift`](https://github.com/gnachman/iTerm2/blob/156c65f7cf6bbf9cda886673313d3c14214c5777/sources/InlineImages/KittyImageController.swift) — GPL-2.0, pushed 2026-12-21; documents `F_GETPATH` path-resolution caveats and descriptor-first checks (pattern only, no code copied).
- Prior §6.4 references (`renameatx_np(RENAME_EXCL)` and empty-directory rename race) remain the basis for no-overwrite restore and pre/post verification.

### 7.5 Remaining limits / Astra display notes

- The verified original path can be an externally moved location (including a Trash-renamed entry or inode-addressed `/.vol/...` fallback) if automatic restore is impossible because the destination is occupied; this is reported as the recovery location rather than a guessed old path.
- When the original cannot be found/verified, `recoveryLocationUnconfirmed` intentionally reports **no path**; settings shows the unconfirmed message, rescans the list and keeps bindings. The original may require manual inspection of Trash/staging/backup locations.
- **Astra display note**: new backend `SettingsModel` message for `.recoveryLocationUnconfirmed` is `自动恢复未完成，无法确认原件位置。原件可能已被外部移动或替换；已保留现有绑定并重新扫描列表。原因：…` / English equivalent, sent through existing `actionErrorMessage`; no new view/copy change was made in frontend. No UI files were modified.
