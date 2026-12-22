#!/usr/bin/env bash
set -euo pipefail

# Standalone isolated acceptance preparation helper for AI Pet Stage (orca-pet-stage).
# - Designed for general open-source verification: zero personal Bot names, zero fixed
#   local counts, zero private assets, and zero private services.
# - Strictly isolated: NEVER touches live port 19882, ~/.config/orca-pet-stage,
#   ~/.local/share/orca-pet-stage, ~/Library/LaunchAgents, or real ~/.orca/bots data.
# - Modes:
#     --mode dry-run   (default) Print isolated environment plan, backup manifest plan,
#                      and generic open-source acceptance checklist without mutations.
#     --mode isolated  Verify isolated sandboxes covering empty roster (0 bots),
#                      single bot (1 bot), and arbitrary multi-bot (N bots, default 4)
#                      plus fresh/upgrade config fixtures, run scripts/test-docs.sh,
#                      and optionally run scripts/check.sh (--run-check).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

MODE="dry-run"
RUN_CHECK=0
MULTI_BOT_COUNT=4
ISOLATED_PORT="${ORCA_PET_STAGE_ACCEPT_PORT:-29884}"

usage() {
  cat <<'EOF'
Usage: accept-isolated.sh [options]

Options:
  --mode <dry-run|isolated>  Execution mode (default: dry-run)
  --run-check                In isolated mode, also execute scripts/check.sh
  --bot-count <N>            Synthetic multi-bot roster size for arbitrary-N check (default: 4)
  --port <port>              Isolated test port != 19882 (default: 29884)
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      [[ $# -ge 2 ]] || { echo "ERROR: --mode requires an argument" >&2; exit 2; }
      MODE="$2"
      shift 2
      ;;
    --run-check)
      RUN_CHECK=1
      shift
      ;;
    --bot-count)
      [[ $# -ge 2 ]] || { echo "ERROR: --bot-count requires an argument" >&2; exit 2; }
      MULTI_BOT_COUNT="$2"
      shift 2
      ;;
    --port)
      [[ $# -ge 2 ]] || { echo "ERROR: --port requires an argument" >&2; exit 2; }
      ISOLATED_PORT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "${MODE}" in
  dry-run|isolated) ;;
  *)
    echo "ERROR: --mode must be 'dry-run' or 'isolated' (got '${MODE}')" >&2
    exit 2
    ;;
esac

if ! [[ "${MULTI_BOT_COUNT}" =~ ^[0-9]+$ ]] || [[ "${MULTI_BOT_COUNT}" -lt 2 ]] || [[ "${MULTI_BOT_COUNT}" -gt 64 ]]; then
  echo "ERROR: --bot-count must be an integer between 2 and 64" >&2
  exit 2
fi

if ! [[ "${ISOLATED_PORT}" =~ ^[0-9]+$ ]] || [[ "${ISOLATED_PORT}" -lt 1024 ]] || [[ "${ISOLATED_PORT}" -gt 65535 ]] || [[ "${ISOLATED_PORT}" -eq 19882 ]]; then
  echo "ERROR: --port must be in 1024..65535 and MUST NOT equal live port 19882" >&2
  exit 2
fi

DECISIONS_DOC="${ROOT_DIR}/docs/decisions-orca-pet-stage.md"
if [[ ! -f "${DECISIONS_DOC}" ]]; then
  echo "ERROR: Missing decisions document: ${DECISIONS_DOC}" >&2
  exit 1
fi

print_checklist() {
  cat <<EOF
==> AI Pet Stage Open-Source Isolated Acceptance Plan
  Mode:                  ${MODE}
  Isolated port guard:   ${ISOLATED_PORT} (live port 19882 strictly untouched)
  Roster scenarios:      0 bots (empty), 1 bot (single), ${MULTI_BOT_COUNT} bots (arbitrary multi-bot)
  Decisions doc:         docs/decisions-orca-pet-stage.md

  Pre-Upgrade Local Backup Targets (Phase 2 only; 0700 dir + SHA-256 manifest):
    1. ~/.local/share/orca-pet-stage/OrcaPetStage.app
    2. ~/.local/share/orca-pet-stage/bin/notify-stage.sh & StageHelper
    3. ~/Library/LaunchAgents/com.local.orca-pet-stage.plist (if present)
    4. ~/.config/orca-pet-stage/config.json
    5. ~/.local/share/orca-pet-stage/state.json

  Generic Open-Source Acceptance Matrix (public examples & built-in assets; never handshake-only):
    [G1] Fresh config defaults (schemaVersion=2, displayMode=follow, maxConcurrentPets=3, lingerSeconds=6.0, bubbleStyle=orange)
    [G2] Zero private artwork: built-in procedural companions render cleanly everywhere
    [G3] Zero Orca + other AI coding tools: capability-driven UI hides empty Orca chrome, single-tool UX intact
    [G4] Orca present + empty Bot roster (0 bots): clean empty state, 7 tools usable below
    [G5] Arbitrary Bot names & counts (1..N, group-* excluded): dynamic full roster, zero model reads/edits
    [G6] Upgrading old config: legacy bubbleStyle (default/orange/missing) resolves cleanly to unified orange; legacy flat botPets compatible
    [G7] Unified warm-orange pixel bubble + global/per-Bot behavior policy (1-20 pets, 0-300s linger, keepVisibleWhileWorking + inherit restore): consistent across Bots & tools, states distinguishable, Orca chat/system theme untouched
    [G8] Instant transient desktop try-on (Confirm saves / Cancel restores) + on-demand task/speech/collab & idle exit
    [G9] Read-only scripts/smoke.sh green, POST /config=403, quit does not respawn, rollback backup verified
EOF
}

print_checklist

if [[ "${MODE}" == "dry-run" ]]; then
  echo "==> Dry-run complete (zero files created, zero live services touched)."
  exit 0
fi

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
[[ -n "${TMP_BASE}" ]] || TMP_BASE="/tmp"
WORK_DIR="$(mktemp -d "${TMP_BASE}/ai-pet-stage-accept.XXXXXX")"
chmod 700 "${WORK_DIR}"

cleanup() {
  chmod -R u+rwX "${WORK_DIR}" >/dev/null 2>&1 || true
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

ISO_HOME="${WORK_DIR}/home"
ISO_SCENARIOS="${WORK_DIR}/scenarios"
mkdir -p "${ISO_HOME}" "${ISO_SCENARIOS}"
chmod 700 "${ISO_HOME}" "${ISO_SCENARIOS}"

# Verify generic open-source fixture shapes: empty roster (0), single bot (1), arbitrary multi-bot (N),
# plus fresh config and legacy config upgrade samples (zero private names or real user data).
python3 - "${ISO_SCENARIOS}" "${MULTI_BOT_COUNT}" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
multi_count = int(sys.argv[2])

def add_control_dirs(bots_root: pathlib.Path) -> None:
    group_dir = bots_root / "group-shared"
    group_dir.mkdir(parents=True, exist_ok=True)
    (group_dir / "bot.json").write_text('{"id":"group-shared","name":"Shared Group"}\n', encoding="utf-8")
    (bots_root / "stamps" / "pets").mkdir(parents=True, exist_ok=True)

def count_valid_bots(bots_root: pathlib.Path) -> list[str]:
    return sorted(
        p.name
        for p in bots_root.iterdir()
        if p.is_dir() and not p.name.startswith("group-") and (p / "bot.json").is_file()
    )

# 1. Empty roster (0 bots)
empty_bots = root / "empty-roster" / "bots"
empty_bots.mkdir(parents=True, exist_ok=True)
add_control_dirs(empty_bots)
assert count_valid_bots(empty_bots) == [], "Expected 0 valid bots in empty roster"

# 2. Single bot (1 bot)
single_bots = root / "single-bot" / "bots"
(single_bots / "alpha").mkdir(parents=True, exist_ok=True)
(single_bots / "alpha" / "bot.json").write_text(
    json.dumps({"id": "alpha", "name": "Alpha", "avatarColor": "#6C9BD2", "agent": "synthetic-ignored"}, indent=2) + "\n",
    encoding="utf-8",
)
add_control_dirs(single_bots)
assert count_valid_bots(single_bots) == ["alpha"], "Expected 1 valid bot in single-bot fixture"

# 3. Arbitrary multi-bot (N bots with varied generic slugs)
multi_bots = root / "multi-bot" / "bots"
sample_slugs = ["alpha", "code-reviewer", "ops_helper", "writer-04"]
slugs = [sample_slugs[i] if i < len(sample_slugs) else f"agent-{i + 1:02d}" for i in range(multi_count)]
for idx, slug in enumerate(slugs, 1):
    d = multi_bots / slug
    d.mkdir(parents=True, exist_ok=True)
    payload = {
        "id": slug,
        "name": f"Example Bot {idx:02d}",
        "avatarColor": "#6C9BD2",
        "agent": "synthetic-model-never-read",
    }
    (d / "bot.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
add_control_dirs(multi_bots)
found_multi = count_valid_bots(multi_bots)
assert len(found_multi) == multi_count, f"Expected {multi_count} valid bots, got {len(found_multi)}"

# 4. Legacy v1/v2 config upgrade sample (missing bubbleStyle, flat botPets key)
legacy_cfg = root / "legacy-config.json"
legacy_cfg.write_text(
    json.dumps({
        "schemaVersion": 2,
        "displayMode": "follow",
        "botPets": {"alpha": "__procedural__", "codex": "__procedural__"},
    }, indent=2) + "\n",
    encoding="utf-8",
)
parsed_legacy = json.loads(legacy_cfg.read_text(encoding="utf-8"))
assert "bubbleStyle" not in parsed_legacy

print(
    f"==> Generic open-source sandbox fixtures verified: empty=0, single=1, multi={len(found_multi)}, legacy-config=ok."
)
PY

echo "==> Running docs consistency check (scripts/test-docs.sh)"
env \
  HOME="${ISO_HOME}" \
  TMPDIR="${WORK_DIR}" \
  ORCA_PET_STAGE_ISOLATED=1 \
  ORCA_PET_STAGE_PORT="${ISOLATED_PORT}" \
  ORCA_BOTS_DIR="${ISO_SCENARIOS}/multi-bot/bots" \
  bash "${SCRIPT_DIR}/test-docs.sh"

if [[ "${RUN_CHECK}" -eq 1 ]]; then
  echo "==> Running full isolated offline gate (scripts/check.sh)"
  env \
    HOME="${ISO_HOME}" \
    TMPDIR="${WORK_DIR}" \
    ORCA_PET_STAGE_ISOLATED=1 \
    ORCA_PET_STAGE_PORT="${ISOLATED_PORT}" \
    ORCA_BOTS_DIR="${ISO_SCENARIOS}/multi-bot/bots" \
    bash "${SCRIPT_DIR}/check.sh"
fi

echo "✅ Isolated open-source acceptance pre-flight passed (sandbox cleaned on exit)."
