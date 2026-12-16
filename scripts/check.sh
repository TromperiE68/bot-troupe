#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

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
orca plugin validate "${ROOT_DIR}/plugin"

echo "==> [4/5] Orca plugin unit tests (worker + panel)"
orca plugin test "${ROOT_DIR}/plugin"

echo "==> [5/5] Orca plugin panel render check"
orca plugin check "${ROOT_DIR}/plugin"

if command -v tsc >/dev/null 2>&1; then
  echo "==> [Bonus] TypeScript type check"
  orca plugin types "${ROOT_DIR}/plugin" >/dev/null
  (
    cd "${ROOT_DIR}/plugin"
    tsc --noEmit
  )
fi

echo "✅ All offline checks passed."
