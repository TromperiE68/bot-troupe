## Summary

<!-- Briefly describe what this PR changes and why. -->

## Scope

- [ ] `stage-app/` (macOS Swift stage & core logic)
- [ ] `plugin/` (Orca v2 bridge plugin)
- [ ] `scripts/` (install / smoke / check scripts)
- [ ] Docs / `.github/` (README, templates, workflows)

## Verification

- [ ] `cd stage-app && swift test` passes
- [ ] `cd stage-app && swift build -c release` passes
- [ ] `./scripts/check.sh` passes locally (including `orca plugin validate/test/check` when `orca` CLI is available)
- [ ] Confirmed no hardcoded personal paths, bot names, secrets, or local assets are introduced
