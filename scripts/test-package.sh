#!/usr/bin/env bash
set -euo pipefail

# Fully offline, strictly isolated tests for:
#   - scripts/install.sh (zero-Orca install, upgrade, KeepAlive backup, rollback,
#     symlink/hardlink/permission refusal, optional Orca plugin without auto-approve)
#   - scripts/uninstall.sh (managed-entry-first revocation, fail-safe retention, purge guards)
#   - scripts/package-release.sh (model-pets manifest validation, dev ad-hoc vs release fail-closed,
#     mocked inside-out Developer ID signing, hardened runtime, notarization, stapling, Gatekeeper)
#   - stage-app/Sources/OrcaPetStage/ResourceInstaller.swift (compiled & run directly in temp harness)
#
# Never touches real HOME, live port 19882, shared launchd, real GUI, real signing certs, or keys.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
INSTALL_SH="${SCRIPT_DIR}/install.sh"
UNINSTALL_SH="${SCRIPT_DIR}/uninstall.sh"
PACKAGE_SH="${SCRIPT_DIR}/package-release.sh"
INTEGRATE_PY="${SCRIPT_DIR}/integrate-tools.py"
RESOURCE_INSTALLER_SWIFT="${ROOT_DIR}/stage-app/Sources/OrcaPetStage/ResourceInstaller.swift"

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

TMP_BASE="$(normalize_path "${TMPDIR:-/tmp}")"
[[ -n "${TMP_BASE}" ]] || TMP_BASE="/tmp"
WORK_DIR="$(mktemp -d "${TMP_BASE}/ai-pet-stage-pkg-test.XXXXXX")"
chmod 700 "${WORK_DIR}"
cleanup() {
  # Restore permissions on any read-only permission-denied test fixtures before cleanup
  chmod -R u+rwX "${WORK_DIR}" >/dev/null 2>&1 || true
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

TEST_PORT="$(python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
port = s.getsockname()[1]
s.close()
assert port != 19882
print(port)
')"

FAKE_HOME="${WORK_DIR}/fake-home"
PREBUILT_V1="${WORK_DIR}/prebuilt-v1"
PREBUILT_V2="${WORK_DIR}/prebuilt-v2"
MOCK_BIN="${WORK_DIR}/mock-bin"
MOCK_LOG="${WORK_DIR}/mock.log"
mkdir -p "${FAKE_HOME}" "${PREBUILT_V1}" "${PREBUILT_V2}" "${MOCK_BIN}"
chmod 700 "${FAKE_HOME}" "${PREBUILT_V1}" "${PREBUILT_V2}" "${MOCK_BIN}"
: > "${MOCK_LOG}"

# Compile lightweight native Mach-O dummy binaries for realistic ad-hoc signing & Mach-O validation
TMP_SRC="${WORK_DIR}/dummy.swift"
cat > "${TMP_SRC}" <<'SWIFT'
import Foundation
print("dummy-v1")
SWIFT
swiftc "${TMP_SRC}" -o "${PREBUILT_V1}/OrcaPetStage"
swiftc "${TMP_SRC}" -o "${PREBUILT_V1}/StageHelper"

cat > "${TMP_SRC}" <<'SWIFT'
import Foundation
print("dummy-v2")
SWIFT
swiftc "${TMP_SRC}" -o "${PREBUILT_V2}/OrcaPetStage"
swiftc "${TMP_SRC}" -o "${PREBUILT_V2}/StageHelper"
chmod 755 "${PREBUILT_V1}/OrcaPetStage" "${PREBUILT_V1}/StageHelper" "${PREBUILT_V2}/OrcaPetStage" "${PREBUILT_V2}/StageHelper"

cat > "${PREBUILT_V1}/notify-stage.sh" <<'SH'
#!/usr/bin/env bash
echo "notify-v1"
SH
cat > "${PREBUILT_V2}/notify-stage.sh" <<'SH'
#!/usr/bin/env bash
echo "notify-v2"
SH
chmod 755 "${PREBUILT_V1}/notify-stage.sh" "${PREBUILT_V2}/notify-stage.sh"

# Mock launchctl
cat > "${MOCK_BIN}/launchctl" <<SH
#!/usr/bin/env bash
echo "launchctl \$*" >> "${MOCK_LOG}"
cmd="\${1:-}"
if [[ "\${MOCK_LCTL_FAIL:-0}" == "1" && "\${cmd}" == "bootstrap" ]]; then
  echo "mock bootstrap failure" >&2
  exit 1
fi
if [[ "\${MOCK_LCTL_LOADED:-0}" == "1" && "\${cmd}" == "print" ]]; then
  exit 0
fi
if [[ "\${cmd}" == "print" ]]; then
  exit 113
fi
exit 0
SH
chmod 755 "${MOCK_BIN}/launchctl"

# Mock orca CLI (supports approval-required rc=3 and uninstall failure simulation)
cat > "${MOCK_BIN}/orca" <<SH
#!/usr/bin/env bash
echo "orca \$*" >> "${MOCK_LOG}"
if [[ "\${1:-}" == "plugin" && "\${2:-}" == "validate" ]]; then
  exit 0
fi
if [[ "\${1:-}" == "plugin" && "\${2:-}" == "install" ]]; then
  if [[ "\${MOCK_ORCA_APPROVE_RC3:-0}" == "1" ]]; then
    echo '{"error":{"data":{"approvalFingerprint":"fp-mock-123"}}}'
    exit 3
  fi
  exit 0
fi
if [[ "\${1:-}" == "plugin" && "\${2:-}" == "list" ]]; then
  if [[ "\${MOCK_ORCA_LIST_HAS_PLUGIN:-0}" == "1" ]]; then
    echo "local.orca-pet-stage 0.5.0 enabled"
  fi
  exit 0
fi
if [[ "\${1:-}" == "plugin" && ( "\${2:-}" == "disable" || "\${2:-}" == "uninstall" ) ]]; then
  if [[ "\${MOCK_ORCA_UNINSTALL_FAIL:-0}" == "1" ]]; then
    echo "mock orca uninstall fail" >&2
    exit 1
  fi
  exit 0
fi
exit 0
SH
chmod 755 "${MOCK_BIN}/orca"

# Assert helper
assert_fail() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "ERROR: Expected failure for: ${label}" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
echo "==> [1/6] Testing install.sh isolation guards, zero-Orca install & layout"
# ---------------------------------------------------------------------------
ISO_ROOT="${WORK_DIR}/iso-1"
ISO_CFG="${ISO_ROOT}/config/config.json"
ISO_STATE="${ISO_ROOT}/state.json"
ISO_TOKEN="${ISO_ROOT}/auth.token"
ISO_PLIST_DIR="${ISO_ROOT}/LaunchAgents"
ISO_BIN="${ISO_ROOT}/bin"
ISO_LOG="${ISO_ROOT}/logs/stage.log"

# Must reject live port 19882, live label, and real /bin/launchctl in --isolated
assert_fail "reject live port 19882" bash "${INSTALL_SH}" --isolated \
  --install-dir "${ISO_ROOT}" --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" \
  --token-path "${ISO_TOKEN}" --plist-dir "${ISO_PLIST_DIR}" --port 19882 \
  --launchctl-bin "${MOCK_BIN}/launchctl" --prebuilt-dir "${PREBUILT_V1}"

assert_fail "reject live label" bash "${INSTALL_SH}" --isolated \
  --install-dir "${ISO_ROOT}" --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" \
  --token-path "${ISO_TOKEN}" --plist-dir "${ISO_PLIST_DIR}" --port "${TEST_PORT}" \
  --label "com.local.orca-pet-stage" --launchctl-bin "${MOCK_BIN}/launchctl" \
  --prebuilt-dir "${PREBUILT_V1}"

assert_fail "reject real /bin/launchctl" bash "${INSTALL_SH}" --isolated \
  --install-dir "${ISO_ROOT}" --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" \
  --token-path "${ISO_TOKEN}" --plist-dir "${ISO_PLIST_DIR}" --port "${TEST_PORT}" \
  --launchctl-bin "/bin/launchctl" --prebuilt-dir "${PREBUILT_V1}"

# Zero-Orca standalone install (empty PATH except system tools)
HOME="${FAKE_HOME}" PATH="/usr/bin:/bin:/usr/sbin:/sbin" bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" \
  --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" \
  --state-path "${ISO_STATE}" \
  --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" \
  --log-path "${ISO_LOG}" \
  --port "${TEST_PORT}" \
  --version "0.4.0" \
  --build-number "4" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --prebuilt-dir "${PREBUILT_V1}" >/dev/null

test -x "${ISO_ROOT}/OrcaPetStage.app/Contents/MacOS/OrcaPetStage"
test -x "${ISO_ROOT}/OrcaPetStage.app/Contents/Helpers/StageHelper"
test -x "${ISO_ROOT}/OrcaPetStage.app/Contents/Resources/bin/notify-stage.sh"
test -x "${ISO_BIN}/notify-stage.sh"
test -x "${ISO_BIN}/StageHelper"
test "$(plutil -extract CFBundleDisplayName raw "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "AI Pet Stage"
test "$(plutil -extract CFBundleName raw "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "AI Pet Stage"
test "$(plutil -extract LSMinimumSystemVersion raw "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "13.0"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLName' "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "com.local.orca-pet-stage.url"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "orcapet"
test "$(plutil -extract RunAtLoad raw "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "false"
test "$(plutil -extract KeepAlive raw "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "false"
test "$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD' "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "0"
grep -q '"smAppServiceHandoff": true' "${ISO_ROOT}/state/resource-deployment.json"
test "$(stat -f '%Lp' "${ISO_ROOT}/state/resource-deployment.json")" = "600"
# Assembled prebuilt/source app bundle must pass strict codesign verification without manual re-signing.
codesign --verify --strict "${ISO_ROOT}/OrcaPetStage.app/Contents/Helpers/StageHelper"
codesign --verify --deep --strict "${ISO_ROOT}/OrcaPetStage.app"
test "$(shasum -a 256 "${ISO_BIN}/StageHelper" | awk '{print $1}')" = "$(shasum -a 256 "${ISO_ROOT}/OrcaPetStage.app/Contents/Helpers/StageHelper" | awk '{print $1}')"
if grep -q "orca " "${MOCK_LOG}"; then
  echo "ERROR: Default standalone install must not invoke orca CLI" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
echo "==> [2/6] Testing install.sh KeepAlive backup, upgrade, rollback, symlinks, perms & optional Orca plugin"
# ---------------------------------------------------------------------------
# Inject legacy KeepAlive=true plist
cat > "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.orca-pet-stage.isolated</string>
  <key>ProgramArguments</key>
  <array><string>${ISO_ROOT}/OrcaPetStage.app/Contents/MacOS/OrcaPetStage</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
chmod 644 "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist"

# Upgrade failure on launchctl bootstrap must roll back app, helpers, AND legacy plist!
MOCK_LCTL_FAIL=1 assert_fail "upgrade rollback on bootstrap fail" bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" \
  --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" \
  --state-path "${ISO_STATE}" \
  --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" \
  --log-path "${ISO_LOG}" \
  --port "${TEST_PORT}" \
  --version "0.5.0" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --prebuilt-dir "${PREBUILT_V2}"

test "$("${ISO_BIN}/notify-stage.sh")" = "notify-v1"
test "$(plutil -extract CFBundleShortVersionString raw "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "0.4.0"
test "$(plutil -extract KeepAlive raw "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "true"

# Successful upgrade with optional Orca plugin requiring manual approval (rc=3)
: > "${MOCK_LOG}"
UP_OUT="$(MOCK_ORCA_APPROVE_RC3=1 HOME="${FAKE_HOME}" bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" \
  --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" \
  --state-path "${ISO_STATE}" \
  --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" \
  --log-path "${ISO_LOG}" \
  --port "${TEST_PORT}" \
  --version "0.5.0" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --orca-bin "${MOCK_BIN}/orca" \
  --with-orca-plugin \
  --smappservice-handoff \
  --prebuilt-dir "${PREBUILT_V2}")"

grep -q "PLUGIN_APPROVAL_REQUIRED" <<< "${UP_OUT}"
if grep -q -- "--approve" "${MOCK_LOG}"; then
  echo "ERROR: install.sh must never pass --approve to orca CLI" >&2
  exit 1
fi
test "$("${ISO_BIN}/notify-stage.sh")" = "notify-v2"
test "$(plutil -extract CFBundleShortVersionString raw "${ISO_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "0.5.0"
codesign --verify --deep --strict "${ISO_ROOT}/OrcaPetStage.app"
test "$(shasum -a 256 "${ISO_BIN}/StageHelper" | awk '{print $1}')" = "$(shasum -a 256 "${ISO_ROOT}/OrcaPetStage.app/Contents/Helpers/StageHelper" | awk '{print $1}')"
test "$(plutil -extract KeepAlive raw "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "false"
test "$(plutil -extract RunAtLoad raw "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "false"
grep -rq '"hadKeepAlive": true' "${ISO_ROOT}/backups"

# Fresh install failure rollback removes newly created files cleanly
FRESH_ROOT="${WORK_DIR}/iso-fresh-fail"
MOCK_LCTL_FAIL=1 assert_fail "fresh install rollback" bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${FRESH_ROOT}" \
  --config-path "${FRESH_ROOT}/config.json" \
  --state-path "${FRESH_ROOT}/state.json" \
  --token-path "${FRESH_ROOT}/auth.token" \
  --plist-dir "${FRESH_ROOT}/LaunchAgents" \
  --port "${TEST_PORT}" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --prebuilt-dir "${PREBUILT_V2}"
test ! -e "${FRESH_ROOT}/OrcaPetStage.app"
test ! -e "${FRESH_ROOT}/bin/notify-stage.sh"
test ! -e "${FRESH_ROOT}/bin/StageHelper"
test ! -e "${FRESH_ROOT}/LaunchAgents/com.local.orca-pet-stage.isolated.plist"

# Symlink, hardlink, writable dir, and permission-denied refusals
SYM_ROOT="${WORK_DIR}/iso-sym"
mkdir -p "${SYM_ROOT}/bin" "${SYM_ROOT}/LaunchAgents"
ln -s "${PREBUILT_V1}/notify-stage.sh" "${SYM_ROOT}/bin/notify-stage.sh"
assert_fail "reject symlink target notify-stage.sh" bash "${INSTALL_SH}" --isolated \
  --install-dir "${SYM_ROOT}" --config-path "${SYM_ROOT}/c.json" --state-path "${SYM_ROOT}/s.json" \
  --token-path "${SYM_ROOT}/t" --plist-dir "${SYM_ROOT}/LaunchAgents" --port "${TEST_PORT}" \
  --no-launch --prebuilt-dir "${PREBUILT_V2}"

rm -f "${SYM_ROOT}/bin/notify-stage.sh"
ln "${PREBUILT_V1}/StageHelper" "${SYM_ROOT}/bin/StageHelper"
assert_fail "reject hardlink target StageHelper" bash "${INSTALL_SH}" --isolated \
  --install-dir "${SYM_ROOT}" --config-path "${SYM_ROOT}/c.json" --state-path "${SYM_ROOT}/s.json" \
  --token-path "${SYM_ROOT}/t" --plist-dir "${SYM_ROOT}/LaunchAgents" --port "${TEST_PORT}" \
  --no-launch --prebuilt-dir "${PREBUILT_V2}"

rm -f "${SYM_ROOT}/bin/StageHelper"
chmod 775 "${SYM_ROOT}/bin"
assert_fail "reject group-writable bin dir" bash "${INSTALL_SH}" --isolated \
  --install-dir "${SYM_ROOT}" --config-path "${SYM_ROOT}/c.json" --state-path "${SYM_ROOT}/s.json" \
  --token-path "${SYM_ROOT}/t" --plist-dir "${SYM_ROOT}/LaunchAgents" --port "${TEST_PORT}" \
  --no-launch --prebuilt-dir "${PREBUILT_V2}"

if [[ "$(id -u)" -ne 0 ]]; then
  RO_ROOT="${WORK_DIR}/iso-ro"
  mkdir -p "${RO_ROOT}/LaunchAgents"
  chmod 500 "${RO_ROOT}"
  assert_fail "reject permission denied install dir" bash "${INSTALL_SH}" --isolated \
    --install-dir "${RO_ROOT}" --config-path "${RO_ROOT}/c.json" --state-path "${RO_ROOT}/s.json" \
    --token-path "${RO_ROOT}/t" --plist-dir "${RO_ROOT}/LaunchAgents" --port "${TEST_PORT}" \
    --no-launch --prebuilt-dir "${PREBUILT_V2}"
  chmod 700 "${RO_ROOT}"
fi

# ---------------------------------------------------------------------------
echo "==> [3/6] Testing uninstall.sh managed-entry-first revocation & fail-safe retention"
# ---------------------------------------------------------------------------
UN_HOME="${WORK_DIR}/un-home"
mkdir -p "${UN_HOME}/.claude"
chmod 700 "${UN_HOME}" "${UN_HOME}/.claude"
mkdir -p "$(dirname "${ISO_CFG}")"
printf '{"keep":true}\n' > "${ISO_CFG}"
printf '{"schemaVersion":2}\n' > "${ISO_STATE}"
printf 'deadbeef\n' > "${ISO_TOKEN}"
chmod 600 "${ISO_CFG}" "${ISO_STATE}" "${ISO_TOKEN}"

# Broken hook JSON -> uninstall MUST fail and retain helpers & app!
printf '{broken json\n' > "${UN_HOME}/.claude/settings.json"
chmod 600 "${UN_HOME}/.claude/settings.json"
assert_fail "uninstall retains helpers on hook error" bash "${UNINSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" --log-path "${ISO_LOG}" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --hooks-home "${UN_HOME}"

test -x "${ISO_BIN}/notify-stage.sh"
test -x "${ISO_BIN}/StageHelper"
test -d "${ISO_ROOT}/OrcaPetStage.app"
test -f "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist"

# Install valid hook, then fail Orca plugin uninstall -> helpers MUST still be retained!
printf '{}\n' > "${UN_HOME}/.claude/settings.json"
chmod 600 "${UN_HOME}/.claude/settings.json"
python3 "${INTEGRATE_PY}" install claude --home "${UN_HOME}" --notify-script "${ISO_BIN}/notify-stage.sh" >/dev/null
MOCK_ORCA_LIST_HAS_PLUGIN=1 MOCK_ORCA_UNINSTALL_FAIL=1 assert_fail "uninstall retains helpers on orca plugin error" bash "${UNINSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" --log-path "${ISO_LOG}" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --orca-bin "${MOCK_BIN}/orca" \
  --with-orca-plugin \
  --hooks-home "${UN_HOME}"
test -x "${ISO_BIN}/StageHelper"
test -d "${ISO_ROOT}/OrcaPetStage.app"

# Re-install valid hook, test missing integrate-tools.py guard (including trailing slash & //)
python3 "${INTEGRATE_PY}" install claude --home "${UN_HOME}" --notify-script "${ISO_BIN}/notify-stage.sh" >/dev/null
assert_fail "uninstall retains helpers when references remain without uninstaller" bash "${UNINSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}/" --bin-dir "${ISO_BIN}//" \
  --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}/" --log-path "${ISO_LOG}" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --integrate-script "${WORK_DIR}/missing-integrate.py" \
  --hooks-home "${UN_HOME}/"
test -x "${ISO_BIN}/StageHelper"

# Also verify trailing-slash TMPDIR & /tmp <-> /private/tmp alias matching + symlink trailing-slash guard
SLASH_TMP="${WORK_DIR}/slash-tmp/"
mkdir -p "${SLASH_TMP}"
SLASH_ROOT="${WORK_DIR}/slash-iso"
SLASH_BIN="${SLASH_ROOT}/bin"
SLASH_PLIST_DIR="${SLASH_ROOT}/LaunchAgents"
TMPDIR="${SLASH_TMP}" bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${SLASH_ROOT}/" --bin-dir "${SLASH_BIN}//" \
  --config-path "${SLASH_ROOT}/config.json" --state-path "${SLASH_ROOT}/state.json" \
  --token-path "${SLASH_ROOT}/auth.token" --plist-dir "${SLASH_PLIST_DIR}/" \
  --log-path "${SLASH_ROOT}/stage.log" --port "${TEST_PORT}" \
  --no-launch --prebuilt-dir "${PREBUILT_V2}" >/dev/null
test "$(plutil -extract EnvironmentVariables.ORCA_PET_STAGE_BIN_DIR raw "${SLASH_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "${SLASH_BIN}"
test "$(plutil -extract EnvironmentVariables.ORCA_PET_STAGE_ROOT raw "${SLASH_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "${SLASH_ROOT}"
test "$(plutil -extract RunAtLoad raw "${SLASH_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "false"
test "$(plutil -extract KeepAlive raw "${SLASH_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist")" = "false"
codesign --verify --deep --strict "${SLASH_ROOT}/OrcaPetStage.app"

# Explicit legacy --run-at-load flag must set RunAtLoad=true and env marker "1" while keeping KeepAlive=false.
RAL_ROOT="${WORK_DIR}/ral-iso"
bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${RAL_ROOT}" --bin-dir "${RAL_ROOT}/bin" \
  --config-path "${RAL_ROOT}/config.json" --state-path "${RAL_ROOT}/state.json" \
  --token-path "${RAL_ROOT}/auth.token" --plist-dir "${RAL_ROOT}/LaunchAgents" \
  --log-path "${RAL_ROOT}/stage.log" --port "${TEST_PORT}" \
  --bundle-id "com.example.custom-pet" \
  --run-at-load --no-launch --prebuilt-dir "${PREBUILT_V2}" >/dev/null
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLName' "${RAL_ROOT}/OrcaPetStage.app/Contents/Info.plist")" = "com.example.custom-pet.url"
test "$(plutil -extract RunAtLoad raw "${RAL_ROOT}/LaunchAgents/com.local.orca-pet-stage.isolated.plist")" = "true"
test "$(plutil -extract KeepAlive raw "${RAL_ROOT}/LaunchAgents/com.local.orca-pet-stage.isolated.plist")" = "false"
test "$(/usr/libexec/PlistBuddy -c 'Print :EnvironmentVariables:ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD' "${RAL_ROOT}/LaunchAgents/com.local.orca-pet-stage.isolated.plist")" = "1"
grep -q '"smAppServiceHandoff": false' "${RAL_ROOT}/state/resource-deployment.json"

# Installing via --app-bundle must preserve the existing signature verbatim without re-signing.
APP_BUNDLE_SRC="${SLASH_ROOT}/OrcaPetStage.app"
PRE_CDHASH="$(codesign -dvv "${APP_BUNDLE_SRC}" 2>&1 | awk -F= '/^CDHash=/{print $2}')"
AB_ROOT="${WORK_DIR}/ab-iso"
bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${AB_ROOT}" --bin-dir "${AB_ROOT}/bin" \
  --config-path "${AB_ROOT}/config.json" --state-path "${AB_ROOT}/state.json" \
  --token-path "${AB_ROOT}/auth.token" --plist-dir "${AB_ROOT}/LaunchAgents" \
  --log-path "${AB_ROOT}/stage.log" --port "${TEST_PORT}" \
  --no-launch --app-bundle "${APP_BUNDLE_SRC}" >/dev/null
POST_CDHASH="$(codesign -dvv "${AB_ROOT}/OrcaPetStage.app" 2>&1 | awk -F= '/^CDHash=/{print $2}')"
test -n "${PRE_CDHASH}" && test "${PRE_CDHASH}" = "${POST_CDHASH}"
codesign --verify --deep --strict "${AB_ROOT}/OrcaPetStage.app"

SYM_DIR_LINK="${WORK_DIR}/sym-dir-link"
ln -s "${SLASH_BIN}" "${SYM_DIR_LINK}"
assert_fail "reject trailing-slash symlinked bin dir" bash "${INSTALL_SH}" \
  --isolated \
  --install-dir "${WORK_DIR}/sym-dir-root" --bin-dir "${SYM_DIR_LINK}/" \
  --config-path "${WORK_DIR}/sym-dir-root/c.json" --state-path "${WORK_DIR}/sym-dir-root/s.json" \
  --token-path "${WORK_DIR}/sym-dir-root/t" --plist-dir "${WORK_DIR}/sym-dir-root/LaunchAgents" \
  --port "${TEST_PORT}" --no-launch --prebuilt-dir "${PREBUILT_V2}"

SLASH_HOOK_HOME="${WORK_DIR}/slash-hook-home"
mkdir -p "${SLASH_HOOK_HOME}/.claude"
REAL_SLASH_BIN="$(realpath "${SLASH_BIN}")"
printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"%s/notify-stage.sh --claude-hook"}]}]}}\n' "${REAL_SLASH_BIN}" > "${SLASH_HOOK_HOME}/.claude/settings.json"
chmod 600 "${SLASH_HOOK_HOME}/.claude/settings.json"
assert_fail "uninstall matches realpath alias with trailing-slash bin-dir" bash "${UNINSTALL_SH}" \
  --isolated \
  --install-dir "${SLASH_ROOT}/" --bin-dir "${SLASH_BIN}/" \
  --config-path "${SLASH_ROOT}/config.json" --state-path "${SLASH_ROOT}/state.json" \
  --token-path "${SLASH_ROOT}/auth.token" --plist-dir "${SLASH_PLIST_DIR}/" \
  --log-path "${SLASH_ROOT}/stage.log" --launchctl-bin "${MOCK_BIN}/launchctl" \
  --integrate-script "${WORK_DIR}/missing-integrate.py" --hooks-home "${SLASH_HOOK_HOME}/"
test -x "${SLASH_BIN}/StageHelper"

# Clean uninstall preserves config/state/backups and runs in exact order
: > "${MOCK_LOG}"
MOCK_ORCA_LIST_HAS_PLUGIN=1 MOCK_LCTL_LOADED=1 bash "${UNINSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" --log-path "${ISO_LOG}" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --orca-bin "${MOCK_BIN}/orca" \
  --with-orca-plugin \
  --hooks-home "${UN_HOME}" >/dev/null

test ! -e "${ISO_ROOT}/OrcaPetStage.app"
test ! -e "${ISO_BIN}/StageHelper"
test ! -e "${ISO_BIN}/notify-stage.sh"
test ! -e "${ISO_PLIST_DIR}/com.local.orca-pet-stage.isolated.plist"
test -f "${ISO_CFG}"
test -f "${ISO_STATE}"
test -d "${ISO_ROOT}/backups"
# Verify orca uninstall happened before launchctl bootout
python3 - "${MOCK_LOG}" <<'PY'
import sys
lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
un_idx = next(i for i, l in enumerate(lines) if "orca plugin uninstall" in l)
bo_idx = next(i for i, l in enumerate(lines) if "launchctl bootout" in l)
assert un_idx < bo_idx, f"Expected plugin uninstall before bootout, got: {lines}"
PY

# --purge removes isolated config/state/logs/backups cleanly
bash "${UNINSTALL_SH}" \
  --isolated \
  --install-dir "${ISO_ROOT}" --bin-dir "${ISO_BIN}" \
  --config-path "${ISO_CFG}" --state-path "${ISO_STATE}" --token-path "${ISO_TOKEN}" \
  --plist-dir "${ISO_PLIST_DIR}" --log-path "${ISO_LOG}" \
  --launchctl-bin "${MOCK_BIN}/launchctl" \
  --skip-hooks \
  --purge >/dev/null
test ! -e "${ISO_ROOT}"
test ! -e "${ISO_CFG}"
test ! -e "${ISO_STATE}"

# ---------------------------------------------------------------------------
echo "==> [4/6] Testing package-release.sh model-pets manifest validation"
# ---------------------------------------------------------------------------
MP_DIR="${WORK_DIR}/model-pets-good"
mkdir -p "${MP_DIR}/sample-geometric"
cat > "${MP_DIR}/sample-geometric/pet.json" <<'JSON'
{"id":"sample-geometric","displayName":"Sample Geometric","spritesheetPath":"spritesheet.webp"}
JSON
# Minimal 1x1 lossless VP8L WebP bytes (generic fixture, zero character art)
python3 - "${MP_DIR}/sample-geometric/spritesheet.webp" <<'PY'
import base64, pathlib, sys
webp = base64.b64decode("UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA=")
pathlib.Path(sys.argv[1]).write_bytes(webp)
PY
chmod 644 "${MP_DIR}/sample-geometric/pet.json" "${MP_DIR}/sample-geometric/spritesheet.webp"
python3 - "${MP_DIR}" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
asset = root / "sample-geometric"
hashes = {
    f.name: hashlib.sha256(f.read_bytes()).hexdigest()
    for f in sorted(asset.iterdir())
}
manifest = {
    "schemaVersion": 1,
    "assets": [{
        "id": "sample-geometric",
        "displayName": "Sample Geometric",
        "path": "sample-geometric",
        "reviewStatus": "approved",
        "distribution": "public",
        "retracted": False,
        "license": "MIT",
        "sha256": hashes,
    }],
}
(root / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY

# Reject unmanifested private asset, retracted, pending, bad license, bad sha256, symlink, .DS_Store
make_bad_mp() {
  local name="$1"
  local dst="${WORK_DIR}/mp-bad-${name}"
  cp -R "${MP_DIR}" "${dst}"
  echo "${dst}"
}

BAD_PRIV="$(make_bad_mp priv)"
mkdir -p "${BAD_PRIV}/private-leak"
printf '{}' > "${BAD_PRIV}/private-leak/pet.json"
assert_fail "reject unmanifested private asset" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad1" --model-pets-dir "${BAD_PRIV}"

BAD_RET="$(make_bad_mp retracted)"
python3 - "${BAD_RET}/manifest.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); d = json.loads(p.read_text()); d["assets"][0]["retracted"] = True; p.write_text(json.dumps(d))
PY
assert_fail "reject retracted asset" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad2" --model-pets-dir "${BAD_RET}"

BAD_REV="$(make_bad_mp pending)"
python3 - "${BAD_REV}/manifest.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); d = json.loads(p.read_text()); d["assets"][0]["reviewStatus"] = "pending"; p.write_text(json.dumps(d))
PY
assert_fail "reject pending review asset" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad3" --model-pets-dir "${BAD_REV}"

BAD_LIC="$(make_bad_mp lic)"
python3 - "${BAD_LIC}/manifest.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); d = json.loads(p.read_text()); d["assets"][0]["license"] = "CC BY-NC-SA 4.0"; p.write_text(json.dumps(d))
PY
assert_fail "reject NC license asset" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad4" --model-pets-dir "${BAD_LIC}"

BAD_SHA="$(make_bad_mp sha)"
printf 'tampered' >> "${BAD_SHA}/sample-geometric/pet.json"
assert_fail "reject sha256 mismatch" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad5" --model-pets-dir "${BAD_SHA}"

BAD_SYM="$(make_bad_mp sym)"
ln -s "${BAD_SYM}/manifest.json" "${BAD_SYM}/sample-geometric/extra.json"
assert_fail "reject symlink inside asset" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad6" --model-pets-dir "${BAD_SYM}"

BAD_DS="$(make_bad_mp ds)"
printf 'junk' > "${BAD_DS}/.DS_Store"
assert_fail "reject stray .DS_Store" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad7" --model-pets-dir "${BAD_DS}"

# Reject dot in asset ID, reserved tool/guide/sentinel IDs, .png spritesheet, and non-spritesheet.webp name
for bad_id in "bad.id" "codex" "claude" "dsh" "stage-guide" "__procedural__"; do
  BAD_ID_DIR="$(make_bad_mp "id-${bad_id}")"
  mv "${BAD_ID_DIR}/sample-geometric" "${BAD_ID_DIR}/${bad_id}"
  python3 - "${BAD_ID_DIR}" "${bad_id}" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1]); bid = sys.argv[2]
pj = root / bid / "pet.json"
p = json.loads(pj.read_text()); p["id"] = bid; pj.write_text(json.dumps(p))
import hashlib
hashes = {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in sorted((root / bid).iterdir())}
m = json.loads((root / "manifest.json").read_text())
m["assets"][0]["id"] = bid; m["assets"][0]["path"] = bid; m["assets"][0]["sha256"] = hashes
(root / "manifest.json").write_text(json.dumps(m))
PY
  assert_fail "reject invalid/reserved asset id ${bad_id}" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad-id-${bad_id}" --model-pets-dir "${BAD_ID_DIR}"
done

BAD_PNG="$(make_bad_mp png)"
mv "${BAD_PNG}/sample-geometric/spritesheet.webp" "${BAD_PNG}/sample-geometric/spritesheet.png"
python3 - "${BAD_PNG}" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1]); asset = root / "sample-geometric"
pj = asset / "pet.json"; p = json.loads(pj.read_text()); p["spritesheetPath"] = "spritesheet.png"; pj.write_text(json.dumps(p))
hashes = {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in sorted(asset.iterdir())}
m = json.loads((root / "manifest.json").read_text()); m["assets"][0]["sha256"] = hashes
(root / "manifest.json").write_text(json.dumps(m))
PY
assert_fail "reject spritesheet.png" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad-png" --model-pets-dir "${BAD_PNG}"

BAD_SHEET="$(make_bad_mp other-webp)"
mv "${BAD_SHEET}/sample-geometric/spritesheet.webp" "${BAD_SHEET}/sample-geometric/other.webp"
python3 - "${BAD_SHEET}" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1]); asset = root / "sample-geometric"
pj = asset / "pet.json"; p = json.loads(pj.read_text()); p["spritesheetPath"] = "other.webp"; pj.write_text(json.dumps(p))
hashes = {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in sorted(asset.iterdir())}
m = json.loads((root / "manifest.json").read_text()); m["assets"][0]["sha256"] = hashes
(root / "manifest.json").write_text(json.dumps(m))
PY
assert_fail "reject non-spritesheet.webp filename" bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${WORK_DIR}/out-bad-sheet" --model-pets-dir "${BAD_SHEET}"

# ---------------------------------------------------------------------------
echo "==> [5/6] Testing package-release.sh dev ad-hoc, release fail-closed & mocked inside-out pipeline"
# ---------------------------------------------------------------------------
# Dev ad-hoc packaging with REAL codesign - and valid approved model-pets (1 asset, not 7!)
OUT_DEV="${WORK_DIR}/out-dev"
bash "${PACKAGE_SH}" \
  --mode dev \
  --arch native \
  --output-dir "${OUT_DEV}" \
  --version "0.5.0" \
  --prebuilt-universal-dir "${PREBUILT_V2}" \
  --model-pets-dir "${MP_DIR}" >/dev/null

test -d "${OUT_DEV}/OrcaPetStage.app/Contents/Resources/model-pets/sample-geometric"
test -f "${OUT_DEV}/AI-Pet-Stage-0.5.0-macos-native-dev-adhoc.zip"
test -f "${OUT_DEV}/AI-Pet-Stage-0.5.0-macos-native-dev-adhoc.zip.sha256"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLName' "${OUT_DEV}/OrcaPetStage.app/Contents/Info.plist")" = "com.local.orca-pet-stage.url"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "${OUT_DEV}/OrcaPetStage.app/Contents/Info.plist")" = "orcapet"
codesign --verify --deep --strict "${OUT_DEV}/OrcaPetStage.app"
python3 - "${OUT_DEV}/release-report.json" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).read())
assert r["releaseReady"] is False
assert r["distributionClass"] == "dev-adhoc-not-for-distribution"
assert r["signing"]["mode"] == "adhoc"
assert r["preinstalledModelPets"]["count"] == 1
assert r["preinstalledModelPets"]["ids"] == ["sample-geometric"]
assert r["preinstalledModelPets"]["gap"] == "none"
assert "adhoc_signing_not_for_distribution" in r["gaps"]
PY

# Missing model-pets: dev succeeds with gap; release --require-model-pets fails; release without creds fails
OUT_NO_MP="${WORK_DIR}/out-no-mp"
bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --output-dir "${OUT_NO_MP}" --model-pets-dir "${WORK_DIR}/nonexistent-mp" >/dev/null
python3 - "${OUT_NO_MP}/release-report.json" <<'PY'
import json, sys
r = json.loads(open(sys.argv[1]).read())
assert r["preinstalledModelPets"]["count"] == 0 and r["preinstalledModelPets"]["gap"] == "missing_model_pets"
PY

assert_fail "release rejects missing creds (no ad-hoc fallback)" env -u DEVELOPER_ID_APPLICATION -u NOTARYTOOL_KEYCHAIN_PROFILE -u ASC_KEY_PATH -u APPLE_ID \
  bash "${PACKAGE_SH}" --mode release --arch universal --output-dir "${WORK_DIR}/out-rel-fail" --model-pets-dir "${WORK_DIR}/nonexistent-mp"

assert_fail "release rejects single arch" bash "${PACKAGE_SH}" --mode release --arch native --output-dir "${WORK_DIR}/out-rel-arch"

assert_fail "release --require-model-pets fails when empty" env -u DEVELOPER_ID_APPLICATION \
  bash "${PACKAGE_SH}" --mode dev --arch native --check-gaps-only --require-model-pets --output-dir "${WORK_DIR}/out-req-mp" --model-pets-dir "${WORK_DIR}/nonexistent-mp"

assert_fail "--tools-dir rejected outside --isolated" bash "${PACKAGE_SH}" --mode dev --tools-dir "${MOCK_BIN}" --output-dir "${WORK_DIR}/out-no-iso"

# Mocked release pipeline verifying exact inside-out signing order, runtime flags, notarytool, stapler, spctl
PKG_MOCK_TOOLS="${WORK_DIR}/pkg-mock-tools"
PKG_TRACE="${WORK_DIR}/pkg-trace.log"
mkdir -p "${PKG_MOCK_TOOLS}"
: > "${PKG_TRACE}"

cat > "${PKG_MOCK_TOOLS}/lipo" <<SH
#!/usr/bin/env bash
echo "lipo \$*" >> "${PKG_TRACE}"
if [[ "\${1:-}" == "-info" ]]; then
  echo "Architectures in the fat file: \${2} are: x86_64 arm64"
  exit 0
fi
if [[ "\${1:-}" == "-create" ]]; then
  # Copy first input to -output
  out=""
  prev=""
  for a in "\$@"; do
    [[ "\${prev}" == "-output" ]] && out="\${a}"
    prev="\${a}"
  done
  cp "\${2}" "\${out}"
  exit 0
fi
exit 0
SH

cat > "${PKG_MOCK_TOOLS}/codesign" <<SH
#!/usr/bin/env bash
echo "codesign \$*" >> "${PKG_TRACE}"
exit 0
SH

cat > "${PKG_MOCK_TOOLS}/notarytool" <<SH
#!/usr/bin/env bash
echo "notarytool submit" >> "${PKG_TRACE}"
if [[ "\${MOCK_NOTARY_STATUS:-Accepted}" != "Accepted" ]]; then
  echo '{"status":"Invalid","id":"mock-sub-1"}'
  exit 0
fi
echo '{"status":"Accepted","id":"mock-sub-1"}'
exit 0
SH

cat > "${PKG_MOCK_TOOLS}/stapler" <<SH
#!/usr/bin/env bash
echo "stapler \$*" >> "${PKG_TRACE}"
exit 0
SH

cat > "${PKG_MOCK_TOOLS}/spctl" <<SH
#!/usr/bin/env bash
echo "spctl \$*" >> "${PKG_TRACE}"
exit "\${MOCK_SPCTL_RC:-0}"
SH
chmod 755 "${PKG_MOCK_TOOLS}/"*

OUT_REL_MOCK="${WORK_DIR}/out-rel-mock"
bash "${PACKAGE_SH}" \
  --isolated \
  --tools-dir "${PKG_MOCK_TOOLS}" \
  --mode release \
  --arch universal \
  --bundle-id "com.example.ai-pet-stage" \
  --sign-identity "Developer ID Application: Mock Cert (TEAMID1234)" \
  --notary-profile "mock-profile" \
  --prebuilt-arm64-dir "${PREBUILT_V2}" \
  --prebuilt-x86_64-dir "${PREBUILT_V2}" \
  --model-pets-dir "${WORK_DIR}/nonexistent-mp" \
  --output-dir "${OUT_REL_MOCK}" >/dev/null

python3 - "${PKG_TRACE}" "${OUT_REL_MOCK}/release-report.json" <<'PY'
import json, sys
lines = [l.strip() for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
sign_lines = [l for l in lines if l.startswith("codesign --force")]
assert len(sign_lines) == 3, sign_lines
assert "Contents/Helpers/StageHelper" in sign_lines[0], sign_lines
assert "Contents/MacOS/OrcaPetStage" in sign_lines[1], sign_lines
assert sign_lines[2].endswith("OrcaPetStage.app"), sign_lines
for sl in sign_lines:
    assert "--options runtime" in sl and "--timestamp" in sl and "--deep" not in sl, sl
n_idx = next(i for i, l in enumerate(lines) if l.startswith("notarytool submit"))
st_idx = next(i for i, l in enumerate(lines) if l.startswith("stapler staple"))
sv_idx = next(i for i, l in enumerate(lines) if l.startswith("stapler validate"))
sp_idx = next(i for i, l in enumerate(lines) if l.startswith("spctl --assess"))
assert n_idx < st_idx < sv_idx < sp_idx, lines

r = json.loads(open(sys.argv[2], encoding="utf-8").read())
assert r["mockedTools"] is True
assert r["releaseReady"] is False
assert r["distributionClass"] == "mocked-test-only"
assert r["preinstalledModelPets"]["gap"] == "missing_model_pets"
assert "missing_model_pets" in r["gaps"]
assert "mocked_signing_tools" in r["gaps"]
PY

MOCK_NOTARY_STATUS=Invalid assert_fail "release fails on Invalid notary status" bash "${PACKAGE_SH}" \
  --isolated --tools-dir "${PKG_MOCK_TOOLS}" --mode release --arch universal \
  --sign-identity "Developer ID Application: Mock Cert (TEAMID1234)" \
  --notary-profile "mock-profile" \
  --prebuilt-arm64-dir "${PREBUILT_V2}" --prebuilt-x86_64-dir "${PREBUILT_V2}" \
  --output-dir "${WORK_DIR}/out-rel-bad-notary"

MOCK_SPCTL_RC=3 assert_fail "release fails on Gatekeeper failure" bash "${PACKAGE_SH}" \
  --isolated --tools-dir "${PKG_MOCK_TOOLS}" --mode release --arch universal \
  --sign-identity "Developer ID Application: Mock Cert (TEAMID1234)" \
  --notary-profile "mock-profile" \
  --prebuilt-arm64-dir "${PREBUILT_V2}" --prebuilt-x86_64-dir "${PREBUILT_V2}" \
  --output-dir "${WORK_DIR}/out-rel-bad-spctl"

# ---------------------------------------------------------------------------
echo "==> [6/6] Compiling and running ResourceInstaller.swift behavioral tests in temp harness"
# ---------------------------------------------------------------------------
SWIFT_SCRATCH="${WORK_DIR}/swift-scratch"
SWIFT_HARNESS="${WORK_DIR}/ri-harness"
mkdir -p "${SWIFT_HARNESS}/Sources/Harness"
cp "${RESOURCE_INSTALLER_SWIFT}" "${SWIFT_HARNESS}/Sources/Harness/ResourceInstaller.swift"

cat > "${SWIFT_HARNESS}/Package.swift" <<SWIFT_PKG
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ResourceInstallerHarness",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "${ROOT_DIR}/stage-app")
    ],
    targets: [
        .executableTarget(
            name: "Harness",
            dependencies: [
                .product(name: "OrcaPetStageCore", package: "stage-app")
            ],
            path: "Sources/Harness"
        )
    ]
)
SWIFT_PKG

cat > "${SWIFT_HARNESS}/Sources/Harness/main.swift" <<'SWIFT'
import Darwin
import Foundation
import OrcaPetStageCore

final class MockLaunchAgent: LaunchAgentManaging, @unchecked Sendable {
    var loaded = false
    var bootoutCalls = 0
    func isLoaded(label: String) -> Bool { loaded }
    func bootout(label: String, plistURL: URL) throws {
        bootoutCalls += 1
        loaded = false
    }
}

final class MockLoginItem: LoginItemManaging, @unchecked Sendable {
    var currentStatus: LegacyMigrationLoginStatus = .notRegistered
    var nextStatusAfterRegister: LegacyMigrationLoginStatus = .enabled
    var failRegister = false
    var registerCalls = 0
    var status: LegacyMigrationLoginStatus { currentStatus }
    func register() throws {
        registerCalls += 1
        if failRegister {
            throw ResourceInstallerError.loginItemError(detail: "mock denied")
        }
        currentStatus = nextStatusAfterRegister
    }
    func unregister() throws {
        currentStatus = .notRegistered
    }
}

func check(_ cond: @autoclosure () throws -> Bool, _ msg: String) {
    do {
        if try !cond() {
            fputs("FAIL: \(msg)\n", stderr)
            exit(1)
        }
    } catch {
        fputs("FAIL: \(msg) (threw: \(error))\n", stderr)
        exit(1)
    }
}

func writeFile(_ url: URL, data: Data, mode: mode_t = 0o755) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    chmod(url.path, mode)
}

func makeBundle(root: URL, version: String, notifyData: Data, helperData: Data, includeModelPets: Bool = false) throws -> URL {
    let app = root.appendingPathComponent("OrcaPetStage.app", isDirectory: true)
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources/bin"), withIntermediateDirectories: true)
    let plist: [String: Any] = [
        "CFBundleDisplayName": "AI Pet Stage",
        "CFBundleName": "AI Pet Stage",
        "CFBundleIdentifier": "com.example.ai-pet-stage",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "5",
        "CFBundleExecutable": "OrcaPetStage",
        "LSMinimumSystemVersion": "13.0"
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try writeFile(app.appendingPathComponent("Contents/Info.plist"), data: plistData, mode: 0o644)
    try writeFile(app.appendingPathComponent("Contents/Resources/bin/notify-stage.sh"), data: notifyData, mode: 0o755)
    try writeFile(app.appendingPathComponent("Contents/Helpers/StageHelper"), data: helperData, mode: 0o755)
    if includeModelPets {
        let mp = app.appendingPathComponent("Contents/Resources/model-pets", isDirectory: true)
        let geo = mp.appendingPathComponent("geo-one", isDirectory: true)
        let badSheet = mp.appendingPathComponent("bad-sheet", isDirectory: true)
        try FileManager.default.createDirectory(at: geo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: badSheet, withIntermediateDirectories: true)
        try writeFile(geo.appendingPathComponent("pet.json"), data: Data("{\"id\":\"geo-one\",\"spritesheetPath\":\"spritesheet.webp\"}".utf8), mode: 0o644)
        let tinyWebP = Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA=")!
        try writeFile(geo.appendingPathComponent("spritesheet.webp"), data: tinyWebP, mode: 0o644)
        try writeFile(badSheet.appendingPathComponent("pet.json"), data: Data("{\"id\":\"bad-sheet\",\"spritesheetPath\":\"spritesheet.png\"}".utf8), mode: 0o644)
        let manifest = """
        {"schemaVersion":1,"assets":[{"id":"geo-one","reviewStatus":"approved","distribution":"public","retracted":false},{"id":"bad.id","reviewStatus":"approved","distribution":"public","retracted":false},{"id":"codex","reviewStatus":"approved","distribution":"public","retracted":false},{"id":"stage-guide","reviewStatus":"approved","distribution":"public","retracted":false},{"id":"__procedural__","reviewStatus":"approved","distribution":"public","retracted":false},{"id":"bad-sheet","reviewStatus":"approved","distribution":"public","retracted":false},{"id":"priv-two","reviewStatus":"pending","distribution":"private","retracted":false}]}
        """
        try writeFile(mp.appendingPathComponent("manifest.json"), data: Data(manifest.utf8), mode: 0o644)
    }
    return app
}

let args = CommandLine.arguments
let work = URL(fileURLWithPath: args[1], isDirectory: true)
let helperV1 = try Data(contentsOf: URL(fileURLWithPath: args[2]))
let helperV2 = try Data(contentsOf: URL(fileURLWithPath: args[3]))
let testPort = UInt16(args[4])!

let fm = FileManager.default

// 1) Isolation env checks
do {
    _ = try ResourceInstallerConfig.fromEnvironment(["ORCA_PET_STAGE_ISOLATED": "1", "ORCA_PET_STAGE_PORT": "19882"])
    check(false, "Expected isolation violation for port 19882")
} catch ResourceInstallerError.isolationViolation { }

let root = work.appendingPathComponent("ri-root", isDirectory: true)
let binDir = root.appendingPathComponent("bin", isDirectory: true)
let plistDir = root.appendingPathComponent("LaunchAgents", isDirectory: true)
try fm.createDirectory(at: plistDir, withIntermediateDirectories: true)
chmod(plistDir.path, 0o700)

let bundleV1 = try makeBundle(root: work.appendingPathComponent("src-v1"), version: "0.4.0", notifyData: Data("#!/bin/sh\necho v1\n".utf8), helperData: helperV1)
let bundleV2 = try makeBundle(root: work.appendingPathComponent("src-v2"), version: "0.5.0", notifyData: Data("#!/bin/sh\necho v2\n".utf8), helperData: helperV2, includeModelPets: true)

func makeConfig(bundle: URL, customBin: URL? = nil, label: String = "com.local.orca-pet-stage.test") -> ResourceInstallerConfig {
    ResourceInstallerConfig(
        sourceAppBundleURL: bundle,
        installRootURL: root,
        binDirectoryURL: customBin ?? binDir,
        configFileURL: root.appendingPathComponent("config.json"),
        stateFileURL: root.appendingPathComponent("state.json"),
        tokenFileURL: root.appendingPathComponent("auth.token"),
        launchAgentsDirectoryURL: plistDir,
        legacyPlistLabel: label,
        port: testPort,
        isolatedMode: true,
        requireMachOHelper: true
    )
}

// 2) First launch install + idempotent up_to_date + health check
let ri1 = ResourceInstaller(config: makeConfig(bundle: bundleV1))
let r1 = try ri1.ensureResourcesAndReport()
check(r1.outcome == .installed, "Expected installed, got \(r1.outcome)")
check(r1.modelPets.count == 0 && r1.modelPets.hasGap, "Expected 0 model-pets gap")
check(ri1.verifyCoLocatedHelperHealth().ok, "Expected healthy co-located helpers")

let r1Again = try ri1.ensureResourcesAndReport()
check(r1Again.outcome == .upToDate, "Expected upToDate, got \(r1Again.outcome)")

// 3) Cross-volume rejection leaves v1 intact
let crossRI = ResourceInstaller(
    config: makeConfig(bundle: bundleV2),
    volumeIDProvider: { _ in
        struct Counter { static var n: Int32 = 1 }
        Counter.n += 1
        return dev_t(Counter.n)
    }
)
do {
    _ = try crossRI.ensureResourcesAndReport()
    check(false, "Expected crossVolumeUnsupported")
} catch ResourceInstallerError.crossVolumeUnsupported { }
check(try Data(contentsOf: binDir.appendingPathComponent("notify-stage.sh")) == Data("#!/bin/sh\necho v1\n".utf8), "v1 must survive cross-volume error")

// 4) Mid-upgrade failure rolls back notify-stage.sh cleanly
let failRI = ResourceInstaller(
    config: makeConfig(bundle: bundleV2),
    postStageHook: { name in
        if name == "notify-stage.sh" {
            throw ResourceInstallerError.ioFailure(operation: "injected", errnoCode: EIO)
        }
    }
)
do {
    _ = try failRI.ensureResourcesAndReport()
    check(false, "Expected injected upgrade error")
} catch ResourceInstallerError.ioFailure { }
check(try Data(contentsOf: binDir.appendingPathComponent("notify-stage.sh")) == Data("#!/bin/sh\necho v1\n".utf8), "v1 notify-stage.sh must be rolled back")
check(try Data(contentsOf: binDir.appendingPathComponent("StageHelper")) == helperV1, "v1 StageHelper must stay intact")

// 5) Successful upgrade + model-pets inspection (excludes unapproved/private entries)
let ri2 = ResourceInstaller(config: makeConfig(bundle: bundleV2))
let r2 = try ri2.ensureResourcesAndReport()
check(r2.outcome == .upgraded, "Expected upgraded, got \(r2.outcome)")
check(r2.backupDisplayPath != nil, "Expected backup created on upgrade")
check(r2.modelPets.approvedAssetIds == ["geo-one"], "Unexpected model-pets ids: \(r2.modelPets.approvedAssetIds)")
check(try Data(contentsOf: binDir.appendingPathComponent("notify-stage.sh")) == Data("#!/bin/sh\necho v2\n".utf8), "v2 notify-stage.sh expected")

// 6) Legacy KeepAlive plist backup, SMAppService handoff, requiresApproval, failure & rollback
let legacyPlistURL = plistDir.appendingPathComponent("com.local.orca-pet-stage.test.plist")
let legacyDict: [String: Any] = [
    "Label": "com.local.orca-pet-stage.test",
    "ProgramArguments": ["/Applications/OrcaPetStage.app/Contents/MacOS/OrcaPetStage"],
    "RunAtLoad": true,
    "KeepAlive": true
]
let legacyRaw = try PropertyListSerialization.data(fromPropertyList: legacyDict, format: .xml, options: 0)
try writeFile(legacyPlistURL, data: legacyRaw, mode: 0o600)

// register() failure preserves original plist untouched
let mockLA = MockLaunchAgent()
let mockLI = MockLoginItem()
mockLI.failRegister = true
let riFailLI = ResourceInstaller(config: makeConfig(bundle: bundleV2), launchAgentManager: mockLA, loginItemManager: mockLI)
let mFail = try riFailLI.migrateLegacyKeepAliveAgent(enableLoginItem: true)
check(mFail.outcome == .failedPreservedOriginal, "Expected failedPreservedOriginal")
check(try Data(contentsOf: legacyPlistURL) == legacyRaw, "Original plist must be untouched on register failure")

// requiresApproval disables KeepAlive & RunAtLoad and keeps backup
mockLI.failRegister = false
mockLI.nextStatusAfterRegister = .requiresApproval
let mPending = try riFailLI.migrateLegacyKeepAliveAgent(enableLoginItem: true)
check(mPending.outcome == .pendingSMAppServiceApproval, "Expected pendingSMAppServiceApproval")
let pendingParsed = try PropertyListSerialization.propertyList(from: Data(contentsOf: legacyPlistURL), format: nil) as! [String: Any]
check((pendingParsed["KeepAlive"] as? Bool) == false, "KeepAlive must be false")
check((pendingParsed["RunAtLoad"] as? Bool) == false, "RunAtLoad must be false")

// Restore exact raw backup
try riFailLI.restoreLegacyAgentBackup(from: mPending.backupURL!)
check(try Data(contentsOf: legacyPlistURL) == legacyRaw, "Backup restore must match raw original bytes")

// Enabled SMAppService migration boots out loaded agent cleanly (when not self-managed)
mockLI.nextStatusAfterRegister = .enabled
mockLA.loaded = true
let mOK = try riFailLI.migrateLegacyKeepAliveAgent(enableLoginItem: true)
check(mOK.outcome == .migratedToSMAppService, "Expected migratedToSMAppService")
check(mockLA.bootoutCalls == 1 || mOK.pendingBootoutOnExit, "Expected bootout or deferred flag")

// Unowned plist refused untouched
let unownedDict: [String: Any] = [
    "Label": "com.local.orca-pet-stage.test",
    "ProgramArguments": ["/usr/bin/true"],
    "KeepAlive": true
]
let unownedRaw = try PropertyListSerialization.data(fromPropertyList: unownedDict, format: .xml, options: 0)
try writeFile(legacyPlistURL, data: unownedRaw, mode: 0o600)
let mSkip = try riFailLI.migrateLegacyKeepAliveAgent(enableLoginItem: true)
check(mSkip.outcome == .skippedUnowned, "Expected skippedUnowned")
check(try Data(contentsOf: legacyPlistURL) == unownedRaw, "Unowned plist must be untouched")

// 7) Missing bundled helper (dev swift run) skips cleanly
let emptyBundle = work.appendingPathComponent("empty-bundle", isDirectory: true)
try fm.createDirectory(at: emptyBundle, withIntermediateDirectories: true)
let devRI = ResourceInstaller(config: makeConfig(bundle: emptyBundle))
let rDev = try devRI.ensureResourcesAndReport(migrateLegacyAgent: false)
check(rDev.outcome == .skippedNoBundledHelper, "Expected skippedNoBundledHelper")

// 8) Symlink destination rejected
let symBin = work.appendingPathComponent("sym-bin", isDirectory: true)
try fm.createDirectory(at: symBin, withIntermediateDirectories: true)
chmod(symBin.path, 0o700)
try fm.createSymbolicLink(at: symBin.appendingPathComponent("notify-stage.sh"), withDestinationURL: bundleV2.appendingPathComponent("Contents/Resources/bin/notify-stage.sh"))
let symRI = ResourceInstaller(config: makeConfig(bundle: bundleV2, customBin: symBin))
do {
    _ = try symRI.ensureResourcesAndReport(migrateLegacyAgent: false)
    check(false, "Expected symlinkRejected")
} catch ResourceInstallerError.symlinkRejected { }

print("   ResourceInstaller.swift harness passed all assertions.")
SWIFT

HOME="${FAKE_HOME}" swift build --package-path "${SWIFT_HARNESS}" --scratch-path "${SWIFT_SCRATCH}" --product Harness >/dev/null
HARNESS_BIN="$(HOME="${FAKE_HOME}" swift build --package-path "${SWIFT_HARNESS}" --scratch-path "${SWIFT_SCRATCH}" --show-bin-path)/Harness"
"${HARNESS_BIN}" "${WORK_DIR}" "${PREBUILT_V1}/StageHelper" "${PREBUILT_V2}/StageHelper" "${TEST_PORT}"

echo "✅ All isolated packaging, install, uninstall, and ResourceInstaller tests passed."
