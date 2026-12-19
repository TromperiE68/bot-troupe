#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

ORCA_BIN="$(command -v orca || true)"
if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
  ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
fi
if [[ -z "${ORCA_BIN}" ]]; then
  echo "ERROR: 'orca' CLI not found in PATH or /Applications/Orca.app/Contents/Resources/bin/orca" >&2
  exit 1
fi

echo "==> [1/6] Swift unit tests (OrcaPetStageCoreTests)"
(
  cd "${ROOT_DIR}/stage-app"
  swift test
)

echo "==> [2/6] Swift release build"
(
  cd "${ROOT_DIR}/stage-app"
  swift build -c release
)

echo "==> [3/6] Orca plugin manifest validation"
"${ORCA_BIN}" plugin validate "${ROOT_DIR}/plugin"

echo "==> [4/6] Orca plugin unit tests (worker + panel)"
"${ORCA_BIN}" plugin test "${ROOT_DIR}/plugin"

echo "==> [5/6] Orca plugin panel render check"
"${ORCA_BIN}" plugin check "${ROOT_DIR}/plugin"

echo "==> [6/6] Multi-tool hook scripts & CLI tests"
python3 -m py_compile "${SCRIPT_DIR}/integrate-tools.py"
bash "${SCRIPT_DIR}/test-tools.sh"

if command -v shellcheck >/dev/null 2>&1; then
  echo "==> [Bonus] shellcheck"
  shellcheck "${SCRIPT_DIR}/check.sh" "${SCRIPT_DIR}/notify-stage.sh" "${SCRIPT_DIR}/smoke.sh" "${SCRIPT_DIR}/test-tools.sh"
fi

if command -v tsc >/dev/null 2>&1; then
  echo "==> [Bonus] TypeScript type check"
  "${ORCA_BIN}" plugin types "${ROOT_DIR}/plugin" >/dev/null
  (
    cd "${ROOT_DIR}/plugin"
    tsc --noEmit
  )
fi

echo "✅ All offline checks passed."
