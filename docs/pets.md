# Pet Catalog, Independent Model Skins, Security & Renderer API (v0.5.0)

> **Artwork delivery notice**: This document specifies the runtime loader, catalog, fallback, badge, and bubble interfaces. The seven coding tools remain first-class Bots; final shipped artwork is delivered as independent user-selectable LLM/model skins in a separate slice (`<App>.app/Contents/Resources/model-pets/<asset-id>/{pet.json,spritesheet.webp}`). Unit tests in `CatalogTests.swift` verify the loader and resolver contracts solely with temporary original geometric fixtures; do not treat fixture tests as verification of final shipped artwork.

## 1. Asset Discovery & Trust Boundaries

Production builds discover bundled assets **exclusively** from the signed/installed app bundle (never from repository checkout paths):

```text
OrcaPetStage.app/Contents/Resources/
├── model-pets/<asset-id>/           # Independent user-selectable model skins (0...N, dynamic)
│   ├── pet.json
│   └── spritesheet.webp
└── harness-pets/<integrationKey>/   # Optional legacy harness-keyed preinstalled packs (when present)
    ├── pet.json
    └── spritesheet.webp
```

### Independent Model Skins (`model-pets/<asset-id>/`)

- `<asset-id>` is **independent of `HarnessID.integrationKey`**, and the pack count is **not fixed** (`0`, `1`, or many — dynamically discovered at runtime, capped at `128` directory entries).
- Valid `<asset-id>` and `manifest.id` match `^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$` and cannot equal any reserved harness ID/alias (`claude`, `claude-code`, `codex`, `dsh`, `deepseek-harness`, `antigravity`, `cursor`, `gemini`, `gemini-cli`, `opencode`, `orca`, `external`), the onboarding guide ID (`stage-guide`), selector tokens (`__procedural__`, `auto`, `none`, `null`, `undefined`, `__none__`), or prefixes (`model:`, `preinstalled:`).
- **Any tool can select the same model skin**, stored stably as `selectionId = "model:<asset-id>"` inside `config.botPets[harness.rawValue]`.
- **No name inference, no identity replacement, no auto-registration**:
  - Model packs are **never** auto-bound to a tool or Orca bot by name, substring, or `metadata.harness`.
  - Selecting a model skin changes visual presentation only; `HarnessID`, `profile.id`, `profile.displayName`, and `SessionKey` remain pinned to the tool.
  - `BotRegistry` never scans `model-pets/` and never auto-registers tools or bots from discovered model packs.

### Legacy Harness-Keyed Preinstalled & User Directories

- `harness-pets/<integrationKey>/` remains supported for backward compatibility; absent directories return empty with zero errors.
- User directories (`config.petsDirs`, Orca custom sidekicks, shared stamps pets, `ORCA_PET_ASSETS_DIR`) are scanned **last** with `PetAssetSource.userDirectory`.
- **Anti-impersonation**: Trust order is `harness-pets/` > `model-pets/` > user directories. User packs cannot claim reserved harness IDs/aliases, use `model:` / `preinstalled:` prefixes, or shadow any loaded preinstalled harness or model pack identifier/asset-id.
- **Orca named bots**: Identifiers prefixed with `orca:` (e.g. `orca:helper-bot` or `orca:codex`) remain isolated from first-class harnesses and never share session identities.

The seven first-class tool harnesses and recognized aliases (`HarnessIdNormalizer`):

| `HarnessID` | `rawValue` | `integrationKey` | Recognized Aliases |
| --- | --- | --- | --- |
| `.claudeCode` | `claude-code` | `claude` | `claude`, `claude_code`, `claudecode` |
| `.codex` | `codex` | `codex` | `codex-cli`, `codex_cli` |
| `.deepseekHarness` | `deepseek-harness` | `dsh` | `dsh`, `deepseek_harness`, `deepseekharness` |
| `.antigravity` | `antigravity` | `antigravity` | `antigravity` |
| `.cursor` | `cursor` | `cursor` | `cursor-cli`, `cursor_cli` |
| `.geminiCLI` | `gemini-cli` | `gemini` | `gemini`, `gemini_cli`, `geminicli` |
| `.openCode` | `opencode` | `opencode` | `open-code`, `open_code` |

## 2. Skin Resolution Priority & Reversible Proxy Bots

For any first-class harness (`PetResolver.resolveHarness`), presentation resolves in strict order:

1. **Explicit user skin selection** (`config.selectedHarnessPet(for:)`, canonical `rawValue` first, then legacy aliases):
   - `"__procedural__"` forces this harness's own original procedural pixel companion.
   - `"model:<asset-id>"` resolves **strictly** inside `discovery.modelPacksByAssetId` (if removed/missing, records `fallbackReason = "selected_pack_unavailable"` and falls through safely—never falls back to a user pack impersonating that name, and never deletes the saved config choice).
   - `"preinstalled:<harness>"` resolves strictly to `discovery.preinstalledByHarness[harness]`.
   - Bare tokens check preinstalled harness pack, then preinstalled model pack (`asset-id` or `pack.id`), then user packs or validated local explicit path.
2. **Reversible proxy bot** (`proxyBotId ?? config.proxyBot(for:)`):
   - Visual presentation borrows from the selected Orca named bot (its explicit skin—including explicit `"model:<asset-id>"`—name-matched **user** pack, or proxy-styled procedural companion). Never name-matches model packs.
   - Identity and sessions remain pinned to `harness`. Harness IDs, aliases, and `stage-guide` are rejected as proxy targets.
   - Setting the proxy back to `nil` removes `StageConfig.unknownFields["proxyBots"][harness.rawValue]` cleanly.
3. **Optional preinstalled harness pack** from `harness-pets/<integrationKey>/` (never checks `model-pets/`).
4. **Original per-harness procedural pixel companion** (`ProceduralPetGenerator.generatePack(for:)`), guaranteeing seven pairwise-distinct abstract silhouettes derived from `StageContracts` defaults when no pack is installed or selected.

### Color Priority

1. Explicit user override (`config.selectedHarnessColor(for:)`)
2. Valid `#RRGGBB` / `RRGGBB` from pack `metadata.accentColor` (or `metadata.primaryColor`)
3. `HarnessID.defaultAccentColorHex` from `StageContracts.swift`

Malformed color strings are ignored safely. `metadata.outlineColor` is validated identically and falls back to `HarnessIdNormalizer.defaultOutlineHex(for:)`.

### Ephemeral Onboarding Guide Pet

`BotRegistry.onboardingGuideProfile(language:)` (`id = "stage-guide"`, `source = "guide"`) is strictly non-persistent (`isEphemeral == true`, `shouldPersist == false`, excluded from `registerRuntimeBot`, `allKnownProfiles`, and `orcaNamedBotProfiles`, always rendered procedurally).

## 3. Native 19-Row / 113-Frame Primary Contract & Stage v1.1 31-Row Action Spec

Both `model-pets/<asset-id>/` and `harness-pets/<integrationKey>/` strictly enforce `PetAssetLoader.native19RowLayout`:

- Logical frame: `64 × 70` px at `3×` integer scale -> physical frame `192 × 210` px
- Grid: `8 × 19` (`1536 × 3990` px total sheet)
- Format: static lossless RIFF/`VP8L` WebP (`signature 0x2F`, `version 0`), max file size `16 MiB`, max manifest `256 KiB`, pre-decode cap `<= 4096px` and `<= 32 MiB` RGBA
- `spritesheetPath` must equal `"spritesheet.webp"` verbatim
- Base rows `0...8` (`57` frames) + extended rows `9...18` (`56` frames) = **`113` frames**
- Legacy `loadPack(bundleURL:)` continues supporting custom/9-row PNG or WebP bundles with optional extended rows
- `PetAnimationName.runningRight` / `.runningLeft` (`isLocomotion == true`) never get overridden by static office extended rows (`coding`, `thinking`, `reading`, etc.); `running` (`isStaticOfficePose == true`, Row 7) stays separate from locomotion. Extended aliases fall back cleanly: `running_cmd -> running`, `question -> waiting`, `reply -> waving`, `collab -> handoff` (or `waving`).

### Stage v1.1 31-Row Dual-Sheet Extension (Optional)

- The primary sheet keeps rows `0...18`. A pack may add up to **12 optional extra rows** in a second sheet (`pet.json` animation entry with `spritesheetPath: "spritesheet_extra.webp"`), forming the full **31-row / 167-frame** action contract (the reference v0.6 pack uses 54 extra frames): `running_cmd`, `question`, `reply`, `collab`, `walking_right`, `walking_left`, `dozing`, `sleeping`, `transition_work_in`, `transition_work_out`, `transition_sleep_in`, `transition_wake_up`.
- Supported extended keys are enumerated in `PetAssetLoader.supportedExtendedAnimationKeys`. Rows are optional for custom packs: when a key or extra sheet is absent, `frames(for:preferredExtendedKey:)` and `durations(for:preferredExtendedKey:)` resolve through alias fallbacks (`running_cmd -> running`, `question -> waiting`, `reply -> waving`, `collab -> handoff`, then the base animation) without failing the pack.
- Extra sheets pass the same path safety checks as the primary sheet: pure single filename, no symlink, canonical containment inside the pack directory, size limits, and lossless WebP screening; invalid extra sheets are skipped with non-fatal diagnostics.
- `walking_right` / `walking_left` are the only extended rows allowed to override horizontal locomotion. All other static office rows stay isolated from Rows 1–2.

### Real Frame Durations

- Each `pet.json` animation may declare `frameDurationsMs` (one positive millisecond value per frame). `LoadedPetPack` maps them to seconds clamped to `0.02s...10.0s`; absent or non-positive values fall back to `1 / clamp(fps, 1...60)`.
- `StageStateMachine` drives each row from `LoadedPetPack.durationsByAnimation` / `extendedDurationsByAnimation` via `frameDurationsProvider` and `setExtendedFrameDurationsProvider`. One-shot transition rows sum their real frame durations (clamped `0.12s...3.0s`), and click hop/wave reactions derive their timing from the real `.jumping` / `.waving` frame sums (clamped `0.20s...2.0s`).
- `pet.json` `loop` flags control whether a row loops or clamps at its last frame (`shouldLoop(for:preferredExtendedKey:)`). `AnimationActivity` scales stationary frame durations through `frameDurationScale`, while actual locomotion keeps `1.0×` cadence.

## 4. Security Hardening

All discovery and file reads in `PetAssetLoader` enforce:

1. **Layer-by-layer symlink rejection**: Roots, subdirectories (including inside `model-pets/` and `spritesheetPath`), `pet.json`, and spritesheets open strictly via `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` and `openat(..., O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)`; symlinks found by `fstatat(..., AT_SYMLINK_NOFOLLOW)` are rejected and logged via redacted errors.
2. **Same-descriptor `fstat` verification**: `S_IFREG`, allowed owner UID (`[getuid(), 0]` for bundle resources; `[getuid()]` for user packs), `st_nlink == 1` (rejects hardlinks), `(st_mode & 0o022) == 0`, and `0 < st_size <= maxBytes`.
3. **TOCTOU-safe bounded decoding**: Bytes are read strictly from the validated FD (capped at `maxBytes + 1`) and decoded via `CGImageSourceCreateWithData`.
4. **WebP container screening**: Exact RIFF length match, `CGImageSourceGetCount == 1`, single `VP8L` chunk (`0x2F`, version `0`), rejecting `VP8 `, `ALPH`, `ANIM`, `ANMF`, `EXIF`, `XMP `, unknown chunks, and `VP8X` animation/EXIF/XMP flags (`0x0E`).
5. **Deduplication & conflict rejection**: Inode deduplication (`st_dev`, `st_ino`), deterministic sorted scan order, bounded `maxModelPackScanEntries = 128`, duplicate `asset-id` / `manifest.id` rejection, and cross-tier anti-impersonation.
6. **Sanitized outputs**: `LoadedPetPack.jsonSummary(sanitized: true)` includes `selectionId`, `isPreinstalledModel`, and `modelAssetId` while omitting `bundlePath`; errors redact home paths via `PathRedactor`.

## 5. Concurrent Session `×N` Badge & Bubble Basename Rules

- `SessionBadgeSpec` (`OrcaPetStageCore/BotCatalog.swift`): hidden (`nil`) for `count < 2`, `"×2"`...`"×99"`, capped `"×99+"`, `isAmber = (urgency == .asking)`.
- `ActivityBadgeRenderer.renderSessionCountBadge(...)` (`OrcaPetStage/ActivityBadgeRenderer.swift`): crisp 3×5 bitmap pixel pill with bounded cache.
- `BubbleTextSanitizer` (`OrcaPetStageCore/BotCatalog.swift`): strict basename filter rejecting `/`, `\`, `:`, leading `~`, `.`, `..`, control chars, and bidi overrides (max 64; bubble display max 24); `pickWinningBasename(from:)` selects highest urgency via `SessionAggregationPolicy.isHigherPriority`; `sanitizeDisplayText` strips control/bidi chars and redacts embedded home paths.

## 6. Cross-Slice Public API Reference (for Slices 09 / 11 / 12 / 13)

### Packaging Slice (12)
- Copy compliant independent model packs into:
  `OrcaPetStage.app/Contents/Resources/model-pets/<asset-id>/{pet.json,spritesheet.webp}`
- Requirements: `<asset-id>` matches `^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$` and is not a reserved harness ID/alias; non-symlink regular files (`0644` / dir `0755`, no group/world write bits, `st_nlink == 1`); `spritesheetPath == "spritesheet.webp"`; `192×210` frame / `1536×3990` sheet / 19 rows / 113 frames / single lossless `VP8L` WebP.

### State / Projection Slice (09)
- `HarnessIdNormalizer.normalize(_:) -> HarnessID?` / `normalizeOrExternal(_:) -> HarnessID`
- `SessionBadgeSpec.from(snapshot: HarnessSnapshot) -> SessionBadgeSpec?` / `from(snapshot: NamedBotSnapshot) -> SessionBadgeSpec?`
- `BubbleTextSanitizer.pickWinningBasename(from: [SessionSnapshot]) -> String?`
- `PetAnimationName.isLocomotion` / `isStaticOfficePose`

### Native Settings UI Slice (11)
- Pre-skinning tool cards (exact 7 tools / 8 first-class harnesses, never polluted by `model-pets/`): `botRegistry.sevenToolProfiles(config:packAccentColors:)` / `allHarnessProfiles(config:packAccentColors:)`
- Orca named bot proxy picker: `botRegistry.orcaNamedBotProfiles(config:)`
- Model skin list (0...N dynamic): `petResolver.availableModelSkinOptions()`
- Combined picker grid for any tool (optional harness preinstalled, then all model skins, then user packs): `petResolver.availableSkinOptions(for: harness)`
- Selection key to display/persist: `pack.selectionId` (`"model:<asset-id>"` for model skins) and `pack.manifest.displayName`
- Active resolution fields on `HarnessPetResolution`:
  - `assignedSelectionId`, `assignedPetPackId`, `assignedPetName`
  - `isPreinstalled`, `isPreinstalledModel`, `modelAssetId`, `isProcedural`
  - `proxyBotId`, `accentColorHex`, `outlineColorHex`, `fallbackReason`
- Config helpers on `StageConfig`:
  - `cfg.selectedHarnessPet(for: harness)` / `cfg.selectedHarnessModelAssetId(for: harness)`
  - `cfg.settingHarnessPet(for: harness, to: pack.selectionId)` (or `nil` for Auto / `PetResolver.proceduralPackToken` for Built-in Pixel)
  - `cfg.settingProxyBot(for: harness, to: orcaSlugOrNil)`
- Onboarding guide pet: `BotRegistry.onboardingGuideProfile(language:)` and `BotRegistry.onboardingGuideMessage(language:)` (never persisted).

### Integration / Wiring Slice (13)
- Startup asset discovery (scans `harness-pets/` if present, `model-pets/` dynamically, then user dirs):
  ```swift
  let discovery = PetAssetLoader.discoverForStage(config: cfg, bundle: .main)
  let petResolver = PetResolver(discovery: discovery)
  ```
- Direct bundle-only checks if needed: `PetAssetLoader.discoverModelPets(bundle: .main)` and `PetAssetLoader.discoverPreinstalled(bundle: .main)`.
- HTTP allowlist: `petResolver.discoveredPackIds` already includes both `pack.id.lowercased()` and `pack.selectionId.lowercased()` (`"model:<asset-id>"`).
- Rendering `×N` badge & sanitized `cwd_basename` on `PetWindowPair`:
  ```swift
  let countBadge = PetWindowPair.sessionBadgeForSnapshot(harnessSnapshot, darkMode: isDark)
  let safeBasename = PetWindowPair.bubbleBasenameForSnapshot(harnessSnapshot)
  let hop = pair.updateSprite(..., sessionCountBadgeImage: countBadge.image, sessionCountBadgeKey: countBadge.key)
  let plan = pair.planBubblePlacement(..., cwdBasename: safeBasename)
  pair.applyBubblePlacement(plan, bot: bot, language: cfg.language, isDark: isDark, cwdBasename: safeBasename)
  ```
- Note for `ConfigStore.swift` (outside this slice): `proxyBots` currently round-trips safely inside `StageConfig.unknownFields["proxyBots"]`.

## 7. GitHub Research & Reuse Decisions

Searched via `gh search` using generic terms prior to implementation:

- [`apple/swift-system`](https://github.com/apple/swift-system) (`Apache-2.0`) — Reviewed `O_NOFOLLOW` / POSIX file-descriptor semantics; **not added as a dependency** to keep zero external dependencies. Used Darwin `open` / `openat` / `fstat` / `fstatat` / `fdopendir` directly, consistent with `ConfigStore.swift`.
- [`webmproject/libwebp`](https://github.com/webmproject/libwebp) (`BSD-3-Clause`) — Used via local `cwebp` CLI strictly for temporary lossless WebP geometric test fixtures; production decoding uses macOS built-in `ImageIO` (`CGImageSourceCreateWithData`) with pure-Swift RIFF/`VP8L` chunk screening.
- [`VictDog/kujira-pet`](https://github.com/VictDog/kujira-pet) (`Other` license) — Surveyed for ecosystem context only; **not adopted**.
