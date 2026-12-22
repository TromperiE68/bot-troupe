# Isolated Black-Box UX Regression Harness (`orca-pet-stage`)

Runs a built `OrcaPetStage` executable inside a temporary `.app` bundle under a fully isolated sandbox:

- Temporary `HOME`, `ORCA_PET_STAGE_ROOT`, `ORCA_PET_STAGE_CONFIG_PATH`, `ORCA_PET_STAGE_LOCK_PATH`, `ORCA_PET_STAGE_TOKEN_PATH`, `ORCA_BOTS_DIR`, and `ORCA_PET_ASSETS_DIR`
- Non-default loopback HTTP port (refuses live port `19882`) and dedicated mock loopback TTS server
- Generic synthetic 9-bot roster and four distinct solid-color pixel-art packs (`alpha`=red square, `beta`=explicitly bound `generic-beta-skin` blue diamond, `gamma`=green cross, extra `generic-yellow-orb`)
- Verifies real onscreen floating windows via CoreGraphics (`CGWindowListCopyWindowInfo`), `screencapture -l <windowID>`, pixel RGB classification, and `orca computer` Accessibility snapshots

## Usage

```bash
python3 orca-pet-stage/tests/ux/repro_ux.py \
  --binary /path/to/built/OrcaPetStage \
  --port 29888 \
  --tts-port 29889 \
  --out-dir /tmp/pet-ux-run
```

Add `--real-pointer` only when you explicitly want to send live `CGEvent` mouse clicks (moves cursor). Never touches `~/.config/orca-pet-stage`, `~/.local/share/orca-pet-stage`, `~/.orca/bots`, live port `19882`, or real Orca chats.

## Stage v0.6 Settings fixture harness

`settings_fixture_harness.swift` compiles against `OrcaPetStageCore` + the Settings sources and runs under a temporary `HOME`/`TMPDIR` with injected synthetic packs/bots, a fake Trash, and redacted offscreen screenshots (`evidence-stage060/`). It exercises cancel/confirm deletion, exact binding cleanup, callback wiring, collapse persistence across refresh, and renders Orca/Advanced/onboarding/read-only/ambiguous states. Example:

```bash
swiftc -O -parse-as-library -I /tmp/stage-build -L /tmp/stage-build -lOrcaPetStageCore \
  stage-app/Sources/OrcaPetStage/{SettingsModel,SettingsWindow,HarnessBrandIcons}.swift \
  tests/ux/settings_fixture_harness.swift -o /tmp/stage-settings-harness
HOME=/tmp/stage-home TMPDIR=/tmp/stage-tmp EVIDENCE_DIR=tests/ux/evidence-stage060 \
  /tmp/stage-settings-harness
```

The harness refuses non-temporary `HOME`/`TMPDIR` and always passes an explicit temp managed root + fake Trash; it never touches `~/.config/orca-pet-stage`, `~/.orca/bots`, or the real Trash.
