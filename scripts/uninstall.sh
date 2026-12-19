#!/usr/bin/env bash
set -euo pipefail

PLIST_LABEL="com.local.orca-pet-stage"
PLIST_PATH="${HOME}/Library/LaunchAgents/${PLIST_LABEL}.plist"
APP_INSTALL_DIR="${HOME}/.local/share/orca-pet-stage"
CONFIG_DIR="${HOME}/.config/orca-pet-stage"
LOG_PATH="${HOME}/Library/Logs/orca-pet-stage.log"
PLUGIN_ID="local.orca-pet-stage"
UID_NUM="$(id -u)"
PURGE=0

if [[ "${1:-}" == "--purge" ]]; then
  PURGE=1
fi

ORCA_BIN="$(command -v orca || true)"
if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
  ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
fi

echo "==> Stopping LaunchAgent ${PLIST_LABEL}"
if launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1 || true
fi
rm -f "${PLIST_PATH}"

# Wait briefly and verify OrcaPetStage process exited
for _ in $(seq 1 20); do
  if ! pgrep -f "${APP_INSTALL_DIR}/OrcaPetStage.app/Contents/MacOS/OrcaPetStage" >/dev/null 2>&1; then
    break
  fi
  sleep 0.15
done
if pgrep -f "${APP_INSTALL_DIR}/OrcaPetStage.app/Contents/MacOS/OrcaPetStage" >/dev/null 2>&1; then
  pkill -TERM -f "${APP_INSTALL_DIR}/OrcaPetStage.app/Contents/MacOS/OrcaPetStage" >/dev/null 2>&1 || true
  sleep 0.3
fi

if [[ ${PURGE} -eq 1 ]]; then
  echo "==> Purging app, state, config, and logs"
  rm -rf "${APP_INSTALL_DIR}"
  rm -rf "${CONFIG_DIR}"
  rm -f "${LOG_PATH}"
else
  echo "==> Removing installed app & staged plugin (preserving state.json)"
  rm -rf "${APP_INSTALL_DIR}/OrcaPetStage.app" "${APP_INSTALL_DIR}/plugin" "${APP_INSTALL_DIR}/auth.token"
fi

if [[ -n "${ORCA_BIN}" ]]; then
  INSTALLED_PLUGINS="$("${ORCA_BIN}" plugin list 2>/dev/null | awk '{print $1}' || true)"
  if grep -qx "${PLUGIN_ID}" <<< "${INSTALLED_PLUGINS}"; then
    echo "==> Disabling and uninstalling Orca plugin ${PLUGIN_ID}"
    "${ORCA_BIN}" plugin disable "${PLUGIN_ID}" >/dev/null 2>&1 || true
    "${ORCA_BIN}" plugin uninstall "${PLUGIN_ID}" >/dev/null 2>&1 || true
  fi
fi

echo "✅ Uninstall complete."
