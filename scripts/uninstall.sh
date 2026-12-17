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

echo "==> Stopping LaunchAgent ${PLIST_LABEL}"
if launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1; then
  launchctl bootout "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null 2>&1 || true
fi
rm -f "${PLIST_PATH}"

echo "==> Removing installed app & staged plugin (${APP_INSTALL_DIR})"
rm -rf "${APP_INSTALL_DIR}"

if command -v orca >/dev/null 2>&1 && orca plugin list 2>/dev/null | grep -q "${PLUGIN_ID}"; then
  echo "==> Disabling and uninstalling Orca plugin ${PLUGIN_ID}"
  orca plugin disable "${PLUGIN_ID}" >/dev/null 2>&1 || true
  orca plugin uninstall "${PLUGIN_ID}" >/dev/null 2>&1 || true
fi

if [[ ${PURGE} -eq 1 ]]; then
  echo "==> Purging config and logs"
  rm -rf "${CONFIG_DIR}"
  rm -f "${LOG_PATH}"
fi

echo "✅ Uninstall complete."
