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

echo "==> [1/5] Swift unit tests (OrcaPetStageCoreTests)"
(
  cd "${ROOT_DIR}/stage-app"
  swift test
)

echo "==> [2/5] Swift release build"
(
  cd "${ROOT_DIR}/stage-app"
  swift build -c release
)

echo "==> [3/5] Orca plugin manifest validation"
"${ORCA_BIN}" plugin validate "${ROOT_DIR}/plugin"

echo "==> [4/5] Orca plugin unit tests (worker + panel)"
"${ORCA_BIN}" plugin test "${ROOT_DIR}/plugin"

echo "==> [5/5] Orca plugin panel render check"
"${ORCA_BIN}" plugin check "${ROOT_DIR}/plugin"

if command -v tsc >/dev/null 2>&1; then
  echo "==> [Bonus] TypeScript type check"
  "${ORCA_BIN}" plugin types "${ROOT_DIR}/plugin" >/dev/null
  (
    cd "${ROOT_DIR}/plugin"
    tsc --noEmit
  )
fi

echo "✅ All offline checks passed."
