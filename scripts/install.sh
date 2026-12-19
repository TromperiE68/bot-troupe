#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_INSTALL_DIR="${HOME}/.local/share/orca-pet-stage"
APP_BUNDLE="${APP_INSTALL_DIR}/OrcaPetStage.app"
APP_MACOS_DIR="${APP_BUNDLE}/Contents/MacOS"
APP_BIN="${APP_MACOS_DIR}/OrcaPetStage"
STAGED_PLUGIN_DIR="${APP_INSTALL_DIR}/plugin"
PLIST_LABEL="com.local.orca-pet-stage"
PLIST_PATH="${HOME}/Library/LaunchAgents/${PLIST_LABEL}.plist"
LOG_PATH="${HOME}/Library/Logs/orca-pet-stage.log"
STAGE_PORT="${ORCA_PET_STAGE_PORT:-19882}"
PLUGIN_ID="local.orca-pet-stage"
PLUGINS_LOCK="${HOME}/Library/Application Support/orca/plugins/plugins.lock.json"
UID_NUM="$(id -u)"

# Preflight environment checks
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: OrcaPetStage requires macOS 13 or newer." >&2
  exit 1
fi

MACOS_MAJOR="$(sw_vers -productVersion | awk -F. '{print $1}')"
if [[ -z "${MACOS_MAJOR}" || "${MACOS_MAJOR}" -lt 13 ]]; then
  echo "ERROR: macOS 13+ is required (detected $(sw_vers -productVersion))." >&2
  exit 1
fi

for cmd in swift python3 curl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: Missing required tool '${cmd}'. Please install Xcode Command Line Tools (xcode-select --install)." >&2
    exit 1
  fi
done

ORCA_BIN="$(command -v orca || true)"
if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
  ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
fi
if [[ -z "${ORCA_BIN}" ]]; then
  echo "ERROR: Orca CLI not found. Install Orca.app or add /Applications/Orca.app/Contents/Resources/bin to PATH." >&2
  exit 1
fi

echo "==> [1/5] Building OrcaPetStage (release)"
(
  cd "${ROOT_DIR}/stage-app"
  swift build -c release
)

RELEASE_BIN="$(cd "${ROOT_DIR}/stage-app" && swift build -c release --show-bin-path)/OrcaPetStage"
if [[ ! -x "${RELEASE_BIN}" ]]; then
  echo "ERROR: Release binary not found at ${RELEASE_BIN}" >&2
  exit 1
fi

echo "==> [2/5] Packaging ${APP_BUNDLE}"
mkdir -p "${APP_INSTALL_DIR}" "${APP_MACOS_DIR}" "$(dirname "${PLIST_PATH}")" "$(dirname "${LOG_PATH}")"
chmod 700 "${APP_INSTALL_DIR}"
touch "${LOG_PATH}"
chmod 600 "${LOG_PATH}"
cp -f "${RELEASE_BIN}" "${APP_BIN}"
chmod 755 "${APP_BIN}"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>OrcaPetStage</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.orca-pet-stage</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>OrcaPetStage</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.4.0</string>
    <key>CFBundleVersion</key>
    <string>4</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> [3/5] Installing and starting LaunchAgent ${PLIST_LABEL}"
cat > "${PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_BIN}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>ORCA_PET_STAGE_PORT</key>
        <string>${STAGE_PORT}</string>
    </dict>
</dict>
</plist>
EOF
chmod 644 "${PLIST_PATH}"

if launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    if ! launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1; then
      break
    fi
    sleep 0.15
  done
fi
launchctl bootstrap "gui/${UID_NUM}" "${PLIST_PATH}"
launchctl kickstart -k "gui/${UID_NUM}/${PLIST_LABEL}"

echo "==> Waiting for http://127.0.0.1:${STAGE_PORT}/health ..."
HEALTH_JSON=""
for _ in $(seq 1 25); do
  if HEALTH_JSON="$(curl -fsS "http://127.0.0.1:${STAGE_PORT}/health" 2>/dev/null)"; then
    break
  fi
  sleep 0.25
done

if [[ -z "${HEALTH_JSON}" ]]; then
  echo "ERROR: OrcaPetStage did not respond on http://127.0.0.1:${STAGE_PORT}/health" >&2
  tail -n 30 "${LOG_PATH}" 2>/dev/null || true
  exit 1
fi

python3 -c '
import json, sys
data = json.loads(sys.argv[1])
assert data.get("ok") is True and data.get("status") == "ok", f"bad health: {data}"
pid = data.get("pid")
ver = data.get("version", "?")
pets = data.get("discovered_pets_count", 0)
bots = data.get("discovered_bots_count", 0)
fallback = data.get("using_procedural_fallback", False)
mode = "built-in pixel fallback" if fallback else f"{pets} .codex-pet pack(s)"
print(f"   Health OK: v{ver}, pid={pid}, bots={bots}, pets={mode}")
' "${HEALTH_JSON}"

echo "==> [4/5] Staging plugin to ${STAGED_PLUGIN_DIR} (zero worktree references)"
rm -rf "${STAGED_PLUGIN_DIR}"
mkdir -p "${STAGED_PLUGIN_DIR}"
cp -f "${ROOT_DIR}/plugin/orca-plugin.json" "${STAGED_PLUGIN_DIR}/orca-plugin.json"
cp -f "${ROOT_DIR}/plugin/tsconfig.json" "${STAGED_PLUGIN_DIR}/tsconfig.json"
cp -R "${ROOT_DIR}/plugin/src" "${STAGED_PLUGIN_DIR}/src"

echo "==> [5/5] Validating, installing, and enabling Orca plugin ${PLUGIN_ID}"
"${ORCA_BIN}" plugin validate "${STAGED_PLUGIN_DIR}"

install_or_approve() {
  local action="$1"
  shift
  local out rc
  set +e
  out="$("${ORCA_BIN}" plugin "${action}" "$@" --json 2>&1)"
  rc=$?
  set -e
  if [[ ${rc} -eq 0 ]]; then
    return 0
  fi
  if [[ ${rc} -eq 3 ]]; then
    local fp
    fp="$(python3 -c '
import json, re, sys
raw = sys.argv[1]
try:
    j = json.loads(raw)
    fp = (
        j.get("error", {}).get("data", {}).get("approvalFingerprint")
        or j.get("approval", {}).get("fingerprint")
        or j.get("fingerprint")
        or ""
    )
    if not fp:
        m = re.search(r"--approve\s+([A-Za-z0-9_-]+)", json.dumps(j))
        fp = m.group(1) if m else ""
    print(fp)
except Exception:
    m = re.search(r"--approve\s+([A-Za-z0-9_-]+)", raw)
    print(m.group(1) if m else "")
' "${out}")"
    if [[ -n "${fp}" ]]; then
      if grep -q '"hooks"' <<< "${out}"; then
        echo "   Approving ${action} for ${PLUGIN_ID} (includes contributes.hooks)"
      else
        echo "   Approving ${action} for ${PLUGIN_ID}"
      fi
      "${ORCA_BIN}" plugin "${action}" "$@" --approve "${fp}" --json >/dev/null
      return 0
    fi
  fi
  echo "ERROR: orca plugin ${action} failed (rc=${rc}): ${out}" >&2
  return "${rc}"
}

# Detect duplicate plugin IDs targeting orca-pet-stage
DUP_PLUGINS="$("${ORCA_BIN}" plugin list 2>/dev/null | awk '{print $1}' | grep -E 'orca-pet-stage' | grep -vx "${PLUGIN_ID}" || true)"
if [[ -n "${DUP_PLUGINS}" ]]; then
  echo "WARNING: Detected another orca-pet-stage plugin ID installed: ${DUP_PLUGINS}. Consider uninstalling duplicates to avoid double events." >&2
fi

CURRENT_SRC=""
if [[ -f "${PLUGINS_LOCK}" ]]; then
  CURRENT_SRC="$(python3 -c '
import json, sys
try:
    lock = json.load(open(sys.argv[1]))
    print(lock.get("plugins", {}).get(sys.argv[2], {}).get("source", {}).get("path", ""))
except Exception:
    print("")
' "${PLUGINS_LOCK}" "${PLUGIN_ID}")"
fi

INSTALLED_PLUGINS="$("${ORCA_BIN}" plugin list 2>/dev/null | awk '{print $1}' || true)"
if grep -qx "${PLUGIN_ID}" <<< "${INSTALLED_PLUGINS}"; then
  if [[ "${CURRENT_SRC}" == "${STAGED_PLUGIN_DIR}" ]]; then
    install_or_approve update "${PLUGIN_ID}" || {
      "${ORCA_BIN}" plugin uninstall "${PLUGIN_ID}" >/dev/null 2>&1 || true
      install_or_approve install "${STAGED_PLUGIN_DIR}"
    }
  else
    "${ORCA_BIN}" plugin disable "${PLUGIN_ID}" >/dev/null 2>&1 || true
    "${ORCA_BIN}" plugin uninstall "${PLUGIN_ID}" >/dev/null 2>&1 || true
    install_or_approve install "${STAGED_PLUGIN_DIR}"
  fi
else
  install_or_approve install "${STAGED_PLUGIN_DIR}"
fi

install_or_approve enable "${PLUGIN_ID}"
"${ORCA_BIN}" plugin restart "${PLUGIN_ID}" >/dev/null 2>&1 || true

cat <<'GUIDE'

✅ Installation complete!

Quick 3-step verification:
  1. Open Orca -> click "Pet Stage" in the right sidebar -> verify status shows "Running / 运行中".
  2. Click "Demo / 演示" to summon 3 pixel pets in the safe edge tray (zero composer overlap).
  3. Click a pet to interact, drag it to pin anywhere (Esc cancels), or right-click / Ctrl+Click for the menu.
GUIDE
