#!/usr/bin/env bash
set -euo pipefail

# Offline verification gate for AI Pet Stage (orca-pet-stage).
# - Works cleanly with ZERO Orca CLI dependency (standalone open-source CI/dev).
# - When Orca CLI is installed (and not skipped), validates, tests, and checks
#   the optional bridge plugin on an isolated temporary copy (no .orca/ pollution).
# - When Paseo plugin tests or cross-language conformance suites exist (and node
#   is installed), runs them cleanly in isolated temporary HOME / TMPDIR.
# - Runs Swift tests, Release builds, shellcheck, all offline script suites,
#   optional test-docs.sh, gitleaks (--no-git), and path/privacy hygiene checks
#   inside isolated temporary HOME / TMPDIR / SwiftPM scratch & cache directories.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

normalize_path() {
  local p="$1"
  [[ -n "${p}" ]] || { printf ''; return 0; }
  while [[ "${p}" == *//* ]]; do
    p="${p//\/\///}"
  done
  while [[ "${p}" != "/" && "${p}" == */ ]]; do
    p="${p%/}"
  done
  printf '%s' "${p}"
}

# Capture host identity before overriding HOME for isolated checks.
REAL_HOME="$(normalize_path "${HOME:-}")"
REAL_USER="$(id -un)"

TMP_BASE="$(normalize_path "${TMPDIR:-/tmp}")"
[[ -n "${TMP_BASE}" ]] || TMP_BASE="/tmp"
WORK_DIR="$(mktemp -d "${TMP_BASE}/ai-pet-stage-check.XXXXXX")"
chmod 700 "${WORK_DIR}"

cleanup() {
  chmod -R u+rwX "${WORK_DIR}" >/dev/null 2>&1 || true
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

ISO_HOME="${WORK_DIR}/home"
ISO_TMP="${WORK_DIR}/tmp"
ISO_TMP_SLASH="${ISO_TMP}/"
SWIFT_SCRATCH="${WORK_DIR}/swift-scratch"
SWIFT_CACHE="${WORK_DIR}/swift-cache"
SWIFT_CONFIG="${WORK_DIR}/swift-config"
SWIFT_SECURITY="${WORK_DIR}/swift-security"
PYCACHE_DIR="${WORK_DIR}/pycache"
mkdir -p \
  "${ISO_HOME}" \
  "${ISO_TMP}" \
  "${SWIFT_SCRATCH}" \
  "${SWIFT_CACHE}" \
  "${SWIFT_CONFIG}" \
  "${SWIFT_SECURITY}" \
  "${PYCACHE_DIR}"
chmod 700 \
  "${ISO_HOME}" \
  "${ISO_TMP}" \
  "${SWIFT_SCRATCH}" \
  "${SWIFT_CACHE}" \
  "${SWIFT_CONFIG}" \
  "${SWIFT_SECURITY}" \
  "${PYCACHE_DIR}"

PASS_STEPS=()
SKIP_STEPS=()
FAIL_STEPS=()

record_pass() {
  PASS_STEPS+=("$1")
  echo "   PASS: $1"
}

record_skip() {
  SKIP_STEPS+=("$1")
  echo "   SKIPPED: $1"
}

record_fail() {
  FAIL_STEPS+=("$1")
  echo "   FAIL: $1" >&2
}

run_step() {
  local label="$1"
  shift
  local rc=0
  if "$@"; then
    record_pass "${label}"
  else
    rc=$?
    record_fail "${label} (exit ${rc})"
  fi
}

echo "==> AI Pet Stage offline check (isolated dir: $(basename "${WORK_DIR}"))"

# 1. Swift unit tests (default concurrency, isolated SwiftPM paths)
echo "==> [1/13] Swift unit tests (swift test)"
run_step "Swift unit tests" env \
  HOME="${ISO_HOME}" \
  TMPDIR="${ISO_TMP}" \
  swift test \
    --package-path "${ROOT_DIR}/stage-app" \
    --scratch-path "${SWIFT_SCRATCH}" \
    --cache-path "${SWIFT_CACHE}" \
    --config-path "${SWIFT_CONFIG}" \
    --security-path "${SWIFT_SECURITY}"

# 2. Swift Release builds (both OrcaPetStage and StageHelper)
echo "==> [2/13] Swift release builds (OrcaPetStage + StageHelper)"
build_release_products() {
  env HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" \
    swift build -c release \
      --package-path "${ROOT_DIR}/stage-app" \
      --scratch-path "${SWIFT_SCRATCH}" \
      --cache-path "${SWIFT_CACHE}" \
      --config-path "${SWIFT_CONFIG}" \
      --security-path "${SWIFT_SECURITY}" \
      --product OrcaPetStage && \
  env HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" \
    swift build -c release \
      --package-path "${ROOT_DIR}/stage-app" \
      --scratch-path "${SWIFT_SCRATCH}" \
      --cache-path "${SWIFT_CACHE}" \
      --config-path "${SWIFT_CONFIG}" \
      --security-path "${SWIFT_SECURITY}" \
      --product StageHelper
}
run_step "Swift release build (OrcaPetStage + StageHelper)" build_release_products

# 3. shellcheck across all scripts/*.sh
echo "==> [3/13] shellcheck (all scripts/*.sh)"
if command -v shellcheck >/dev/null 2>&1; then
  SH_FILES=()
  for f in "${SCRIPT_DIR}"/*.sh; do
    [[ -f "${f}" ]] && SH_FILES+=("${f}")
  done
  if [[ "${#SH_FILES[@]}" -eq 0 ]]; then
    record_fail "shellcheck (no .sh scripts found under ${SCRIPT_DIR})"
  else
    run_step "shellcheck (${#SH_FILES[@]} scripts)" shellcheck "${SH_FILES[@]}"
  fi
else
  record_skip "shellcheck (shellcheck not installed)"
fi

# 4. Python syntax compilation (isolated pycache prefix)
echo "==> [4/13] Python syntax check (integrate-tools.py)"
run_step "py_compile integrate-tools.py" env \
  PYTHONPYCACHEPREFIX="${PYCACHE_DIR}" \
  python3 -m py_compile "${SCRIPT_DIR}/integrate-tools.py"

# 5. Hook wrapper & adapter offline tests
echo "==> [5/13] Multi-tool hook & wrapper tests (test-tools.sh)"
run_step "scripts/test-tools.sh" env \
  HOME="${ISO_HOME}" \
  TMPDIR="${ISO_TMP}" \
  bash "${SCRIPT_DIR}/test-tools.sh"

# 6. Hook installer offline tests
echo "==> [6/13] Hook installer tests (test-install-tools.sh)"
run_step "scripts/test-install-tools.sh" env \
  HOME="${ISO_HOME}" \
  TMPDIR="${ISO_TMP}" \
  bash "${SCRIPT_DIR}/test-install-tools.sh"

# 7. Packaging / install / uninstall tests (explicit trailing-slash TMPDIR)
echo "==> [7/13] Packaging & install tests (test-package.sh, TMPDIR with trailing slash)"
run_step "scripts/test-package.sh (trailing-slash TMPDIR)" env \
  HOME="${ISO_HOME}" \
  TMPDIR="${ISO_TMP_SLASH}" \
  bash "${SCRIPT_DIR}/test-package.sh"

# 8. Read-only smoke check test suite (tests both no-slash and trailing-slash TMPDIR)
echo "==> [8/13] Read-only smoke check tests (test-smoke.sh)"
if [[ -f "${SCRIPT_DIR}/test-smoke.sh" ]]; then
  run_step "scripts/test-smoke.sh (trailing-slash TMPDIR)" env \
    HOME="${ISO_HOME}" \
    TMPDIR="${ISO_TMP_SLASH}" \
    bash "${SCRIPT_DIR}/test-smoke.sh"
else
  record_fail "scripts/test-smoke.sh (missing)"
fi

# 9. Optional docs verification suite
echo "==> [9/13] Docs verification (test-docs.sh)"
if [[ -f "${SCRIPT_DIR}/test-docs.sh" ]]; then
  if [[ -n "${ORCA_PET_STAGE_PRIVATE_TERMS_FILE:-}" && -z "${ORCA_PET_STAGE_FORBIDDEN_TERMS_FILE:-}" ]]; then
    echo "   Note: ORCA_PET_STAGE_PRIVATE_TERMS_FILE (supports re: rules) is not forwarded verbatim to literal-only test-docs.sh; step [13/13] enforces all rules. Set ORCA_PET_STAGE_FORBIDDEN_TERMS_FILE for literal-only screening inside test-docs.sh."
  fi
  run_step "scripts/test-docs.sh" env \
    HOME="${ISO_HOME}" \
    TMPDIR="${ISO_TMP}" \
    bash "${SCRIPT_DIR}/test-docs.sh"
else
  record_skip "scripts/test-docs.sh (not present)"
fi

# 10. Optional Orca bridge plugin checks (isolated copy, never pollutes plugin/)
echo "==> [10/13] Orca bridge plugin checks"
SKIP_ORCA="${ORCA_PET_STAGE_CHECK_SKIP_ORCA:-0}"
ORCA_BIN_OVERRIDE="${ORCA_PET_STAGE_ORCA_BIN:-}"
ORCA_BIN=""
ORCA_OVERRIDE_BAD=0

if [[ "${SKIP_ORCA}" == "1" ]]; then
  record_skip "Orca plugin checks (ORCA_PET_STAGE_CHECK_SKIP_ORCA=1)"
else
  if [[ -n "${ORCA_BIN_OVERRIDE}" ]]; then
    if [[ -x "${ORCA_BIN_OVERRIDE}" ]]; then
      ORCA_BIN="$(normalize_path "${ORCA_BIN_OVERRIDE}")"
    else
      record_fail "Orca plugin checks (ORCA_PET_STAGE_ORCA_BIN not executable: ${ORCA_BIN_OVERRIDE})"
      ORCA_OVERRIDE_BAD=1
    fi
  else
    ORCA_BIN="$(command -v orca || true)"
    if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
      ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
    fi
  fi

  if [[ "${ORCA_OVERRIDE_BAD}" -eq 1 ]]; then
    :
  elif [[ -z "${ORCA_BIN}" ]]; then
    record_skip "Orca plugin checks (orca CLI not found)"
  else
    PLUGIN_STAGE="${WORK_DIR}/plugin-check"
    cp -R "${ROOT_DIR}/plugin" "${PLUGIN_STAGE}"
    rm -rf "${PLUGIN_STAGE}/.orca" "${PLUGIN_STAGE}/node_modules"

    run_step "Orca plugin validate" env \
      HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" \
      "${ORCA_BIN}" plugin validate "${PLUGIN_STAGE}"

    run_step "Orca plugin test" env \
      HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" \
      "${ORCA_BIN}" plugin test "${PLUGIN_STAGE}"

    run_step "Orca plugin check (panel render)" env \
      HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" \
      "${ORCA_BIN}" plugin check "${PLUGIN_STAGE}"

    TSC_BIN="${ORCA_PET_STAGE_TSC_BIN:-}"
    if [[ -z "${TSC_BIN}" && -x "${ROOT_DIR}/plugin/node_modules/.bin/tsc" ]]; then
      TSC_BIN="${ROOT_DIR}/plugin/node_modules/.bin/tsc"
    elif [[ -z "${TSC_BIN}" ]]; then
      TSC_BIN="$(command -v tsc || true)"
    fi

    NODE_TYPES_SRC=""
    if [[ -d "${ROOT_DIR}/plugin/node_modules/@types/node" ]]; then
      NODE_TYPES_SRC="${ROOT_DIR}/plugin/node_modules"
    fi

    REQUIRE_TSC="${ORCA_PET_STAGE_CHECK_REQUIRE_TSC:-0}"
    if [[ -n "${TSC_BIN}" && -x "${TSC_BIN}" && -n "${NODE_TYPES_SRC}" ]] && command -v node >/dev/null 2>&1; then
      run_orca_tsc() {
        env HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" "${ORCA_BIN}" plugin types "${PLUGIN_STAGE}" >/dev/null && \
        ln -s "${NODE_TYPES_SRC}" "${PLUGIN_STAGE}/node_modules" && \
        env HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" "${TSC_BIN}" -p "${PLUGIN_STAGE}/tsconfig.json" --noEmit
      }
      run_step "Orca plugin TypeScript check (tsc --noEmit)" run_orca_tsc
    elif [[ "${REQUIRE_TSC}" == "1" ]]; then
      record_fail "Orca plugin TypeScript check (required, but tsc or plugin/node_modules/@types/node not found; see docs/orca.md)"
    elif [[ -z "${TSC_BIN}" ]]; then
      record_skip "Orca plugin TypeScript check (tsc not found; see docs/orca.md)"
    elif ! command -v node >/dev/null 2>&1; then
      record_skip "Orca plugin TypeScript check (node not found; see docs/orca.md)"
    else
      record_skip "Orca plugin TypeScript check (@types/node not found under plugin/node_modules; see docs/orca.md)"
    fi
  fi
fi

# 11. Optional Paseo plugin offline tests
echo "==> [11/13] Paseo plugin offline tests"
PASEO_PLUGIN_DIR="${ROOT_DIR}/paseo-plugin"
PASEO_PLUGIN_TEST="${PASEO_PLUGIN_DIR}/test/adapter.test.ts"
if [[ -f "${PASEO_PLUGIN_TEST}" ]]; then
  if ! command -v node >/dev/null 2>&1; then
    record_skip "Paseo plugin offline tests (node not found)"
  else
    run_paseo_plugin_tests() {
      if [[ -f "${PASEO_PLUGIN_DIR}/package.json" ]] && command -v npm >/dev/null 2>&1 && \
        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("scripts",{}).get("test") else 1)' "${PASEO_PLUGIN_DIR}/package.json"; then
        env HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" npm_config_cache="${WORK_DIR}/npm-cache" \
          npm --prefix "${PASEO_PLUGIN_DIR}" test
      else
        env HOME="${ISO_HOME}" TMPDIR="${ISO_TMP}" \
          node --experimental-strip-types --test "${PASEO_PLUGIN_TEST}"
      fi
    }
    run_step "Paseo plugin offline tests" run_paseo_plugin_tests
  fi
else
  record_skip "Paseo plugin offline tests (paseo-plugin/test/adapter.test.ts not present)"
fi

# 12. Optional Paseo cross-language conformance tests
echo "==> [12/13] Paseo cross-language conformance tests"
PASEO_CONFORMANCE_SCRIPT="${ROOT_DIR}/tests/paseo-conformance/run-conformance.mjs"
if [[ -f "${PASEO_CONFORMANCE_SCRIPT}" ]]; then
  if ! command -v node >/dev/null 2>&1; then
    record_skip "Paseo cross-language conformance tests (node not found)"
  else
    run_step "Paseo cross-language conformance tests" env \
      HOME="${ISO_HOME}" \
      TMPDIR="${ISO_TMP}" \
      node "${PASEO_CONFORMANCE_SCRIPT}"
  fi
else
  record_skip "Paseo cross-language conformance tests (tests/paseo-conformance/run-conformance.mjs not present)"
fi

# 13. Secret & privacy hygiene checks
echo "==> [13/13] Secret scan & privacy hygiene"
if command -v gitleaks >/dev/null 2>&1; then
  run_step "gitleaks secret scan (--no-git)" \
    gitleaks detect --no-git --source "${ROOT_DIR}" --redact --no-banner
else
  record_skip "gitleaks secret scan (gitleaks not installed)"
fi

run_privacy_hygiene() {
  python3 - "${ROOT_DIR}" "${REAL_HOME}" "${REAL_USER}" <<'PY'
import os
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1]).resolve()
real_home = sys.argv[2]
real_user = sys.argv[3]

SKIP_DIRS = {".git", ".build", ".swiftpm", ".orca", "node_modules", "dist", "__pycache__"}
SYNTHETIC_USERS = {
    "alice", "bob", "example", "exampleuser", "secret", "evil",
    "dev", "test", "user", "demo", "yourname", "placeholder",
}
USER_PATH_RE = re.compile(r"(?<![A-Za-z0-9_])/(Users|home)/([A-Za-z0-9][A-Za-z0-9._-]*)")
WT_TOKEN = "/orca" + "/workspaces/"
WORKTREE_PATH_RE = re.compile(rf"(?:~|/Users/[^/\s'\"]+|/home/[^/\s'\"]+)?{re.escape(WT_TOKEN)}")

home_checks = []
if real_home and real_home != "/" and not real_home.startswith(("/tmp", "/private/tmp", "/var/folders", "/private/var/folders")):
    home_checks.append(real_home)

real_user_re = None
if real_user and real_user.lower() not in SYNTHETIC_USERS:
    real_user_re = re.compile(rf"(?<![A-Za-z0-9_])/(?:Users|home)/{re.escape(real_user)}(?![A-Za-z0-9._-])", re.IGNORECASE)

findings = []

for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
    for fname in sorted(filenames):
        fpath = pathlib.Path(dirpath) / fname
        rel = fpath.relative_to(root).as_posix()
        if fname == ".DS_Store":
            findings.append(f"{rel}: stray .DS_Store file")
            continue
        if fpath.is_symlink():
            findings.append(f"{rel}: unexpected symlink inside repository")
            continue
        try:
            raw = fpath.read_bytes()
        except OSError as exc:
            findings.append(f"{rel}: unreadable ({exc.errno})")
            continue
        if b"\x00" in raw:
            continue
        text = raw.decode("utf-8", errors="ignore")
        for lineno, line in enumerate(text.splitlines(), 1):
            for hc in home_checks:
                if hc in line:
                    findings.append(f"{rel}:{lineno}: contains host HOME path")
                    break
            if real_user_re and real_user_re.search(line):
                findings.append(f"{rel}:{lineno}: contains host username path")
            for m in USER_PATH_RE.finditer(line):
                user_seg = m.group(2)
                if user_seg.lower() not in SYNTHETIC_USERS:
                    findings.append(f"{rel}:{lineno}: non-placeholder absolute /{m.group(1)}/ path")
            if WORKTREE_PATH_RE.search(line):
                findings.append(f"{rel}:{lineno}: contains absolute orca/workspaces/ path")

if findings:
    for item in findings:
        print(f"ERROR: {item}", file=sys.stderr)
    sys.exit(1)
print(f"   Privacy/path hygiene clean under {root.name}/ (no host paths, .DS_Store, symlinks, or worktree refs).")
PY
}
run_step "Personal path & repo hygiene scan" run_privacy_hygiene

PRIVATE_TERMS_FILE="${ORCA_PET_STAGE_PRIVATE_TERMS_FILE:-}"
if [[ -n "${PRIVATE_TERMS_FILE}" ]]; then
  run_private_terms_scan() {
    python3 - "${ROOT_DIR}" "${PRIVATE_TERMS_FILE}" <<'PY'
import os
import pathlib
import re
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
terms_path = pathlib.Path(sys.argv[2])

try:
    st = os.lstat(terms_path)
except OSError:
    print("ERROR: ORCA_PET_STAGE_PRIVATE_TERMS_FILE does not exist or is unreadable.", file=sys.stderr)
    sys.exit(1)
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    print("ERROR: ORCA_PET_STAGE_PRIVATE_TERMS_FILE must be a regular non-symlink file.", file=sys.stderr)
    sys.exit(1)

patterns = []
for idx, raw_line in enumerate(terms_path.read_text(encoding="utf-8").splitlines(), 1):
    line = raw_line.strip()
    if not line or line.startswith("#"):
        continue
    if line.startswith("re:"):
        patterns.append((idx, re.compile(line[3:], re.IGNORECASE)))
    else:
        patterns.append((idx, re.compile(re.escape(line), re.IGNORECASE)))

SKIP_DIRS = {".git", ".build", ".swiftpm", ".orca", "node_modules", "dist", "__pycache__"}
hits = []
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
    for dname in dirnames:
        rel_d = (pathlib.Path(dirpath) / dname).relative_to(root).as_posix()
        for rule_idx, pat in patterns:
            if pat.search(rel_d):
                hits.append(f"{rel_d}: directory name matched private-term rule #{rule_idx}")
    for fname in sorted(filenames):
        fpath = pathlib.Path(dirpath) / fname
        rel = fpath.relative_to(root).as_posix()
        for rule_idx, pat in patterns:
            if pat.search(fname):
                hits.append(f"{rel}: filename matched private-term rule #{rule_idx}")
        if fpath.is_symlink():
            continue
        raw = fpath.read_bytes()
        if b"\x00" in raw:
            continue
        text = raw.decode("utf-8", errors="ignore")
        for lineno, line in enumerate(text.splitlines(), 1):
            for rule_idx, pat in patterns:
                if pat.search(line):
                    hits.append(f"{rel}:{lineno}: matched private-term rule #{rule_idx}")

if hits:
    for item in hits:
        print(f"ERROR: {item}", file=sys.stderr)
    sys.exit(1)
print(f"   External private-terms blocklist clean ({len(patterns)} rule(s) checked).")
PY
  }
  run_step "External private-terms blocklist" run_private_terms_scan
else
  record_skip "Private-terms blocklist (ORCA_PET_STAGE_PRIVATE_TERMS_FILE not set)"
fi

echo ""
echo "==> Summary: ${#PASS_STEPS[@]} passed, ${#SKIP_STEPS[@]} skipped, ${#FAIL_STEPS[@]} failed"
if [[ "${#SKIP_STEPS[@]}" -gt 0 ]]; then
  echo "   Skipped (NOT verified):"
  for s in "${SKIP_STEPS[@]}"; do
    echo "     - ${s}"
  done
fi
if [[ "${#FAIL_STEPS[@]}" -gt 0 ]]; then
  echo "   Failed:" >&2
  for s in "${FAIL_STEPS[@]}"; do
    echo "     - ${s}" >&2
  done
  echo "❌ Offline checks failed." >&2
  exit 1
fi
if [[ "${#SKIP_STEPS[@]}" -gt 0 ]]; then
  echo "⚠️ Offline checks passed with ${#SKIP_STEPS[@]} skipped check(s)."
else
  echo "✅ All offline checks passed."
fi
