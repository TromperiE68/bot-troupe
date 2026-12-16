#!/usr/bin/env bash
set -euo pipefail

PURGE=0
if [[ "${1:-}" == "--purge" ]]; then
  PURGE=1
fi

APP_INSTALL_DIR="${HOME}/.local/share/orca-pet-stage"
PLIST_LABEL="com.local.orca-pet-stage"
PLIST_PATH="${HOME}/Library/LaunchAgents/${PLIST_LABEL}.plist"
CONFIG_DIR="${HOME}/.config/orca-pet-stage"
LOG_PATH="${HOME}/Library/Logs/orca-pet-stage.log"
PLUGIN_ID="local.orca-pet-stage"
UID_NUM="$(id -u)"

echo "==> [1/3] Stopping and removing LaunchAgent ${PLIST_LABEL}"
if launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1 || true
fi
rm -f "${PLIST_PATH}"

echo "==> [2/3] Removing application bundle ${APP_INSTALL_DIR}"
rm -rf "${APP_INSTALL_DIR}"

echo "==> [3/3] Removing Orca plugin ${PLUGIN_ID}"
if command -v orca >/dev/null 2>&1 && orca plugin list 2>/dev/null | grep -q "${PLUGIN_ID}"; then
  orca plugin disable "${PLUGIN_ID}" >/dev/null 2>&1 || true
  orca plugin uninstall "${PLUGIN_ID}" >/dev/null 2>&1 || true
fi

if [[ "${PURGE}" -eq 1 ]]; then
  echo "==> Purging config (${CONFIG_DIR}) and log (${LOG_PATH})"
  rm -rf "${CONFIG_DIR}" "${LOG_PATH}"
else
  echo "   Kept user config at ${CONFIG_DIR} (pass --purge to remove it)."
fi

echo "✅ Uninstall complete."
