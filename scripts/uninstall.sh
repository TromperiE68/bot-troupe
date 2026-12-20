#!/usr/bin/env bash
set -euo pipefail

# Safe uninstaller for AI Pet Stage (OrcaPetStage.app).
# Order of operations:
#   1. Revoke managed external entries FIRST (tool hooks, optional Orca plugin).
#      If ANY revocation fails (or references remain without an uninstaller), abort immediately
#      and retain StageHelper, notify-stage.sh, OrcaPetStage.app, backups, and recovery instructions.
#   2. Stop and remove managed LaunchAgent plist (mocked in --isolated mode).
#   3. Remove app bundle, staged plugin, and stable helpers (preserving user config/state/backups
#      unless --purge is passed explicitly).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEFAULT_LIVE_LABEL="com.local.orca-pet-stage"
PLUGIN_ID="local.orca-pet-stage"

ISOLATED="${ORCA_PET_STAGE_ISOLATED:-0}"
APP_INSTALL_DIR="${ORCA_PET_STAGE_ROOT:-}"
BIN_DIR="${ORCA_PET_STAGE_BIN_DIR:-}"
CONFIG_PATH="${ORCA_PET_STAGE_CONFIG_PATH:-${ORCA_PET_STAGE_CONFIG:-}}"
STATE_PATH="${ORCA_PET_STAGE_STATE_PATH:-}"
TOKEN_PATH="${ORCA_PET_STAGE_TOKEN_PATH:-}"
PLIST_DIR="${ORCA_PET_STAGE_PLIST_DIR:-}"
PLIST_LABEL="${ORCA_PET_STAGE_PLIST_LABEL:-}"
LOG_PATH="${ORCA_PET_STAGE_LOG_PATH:-}"
LAUNCHCTL_BIN="${ORCA_PET_STAGE_LAUNCHCTL_BIN:-}"
ORCA_BIN_OVERRIDE="${ORCA_PET_STAGE_ORCA_BIN:-}"
INTEGRATE_SCRIPT="${SCRIPT_DIR}/integrate-tools.py"
HOOKS_HOME=""
SKIP_HOOKS=0
WITH_ORCA_PLUGIN=0
PURGE=0

usage() {
  cat <<'EOF'
Usage: uninstall.sh [options]

Revokes managed hooks and optional Orca plugin entries BEFORE removing helpers or the app.
If revocation fails, helpers and recovery instructions are retained.

Options:
  --isolated                 Enable strict test isolation (requires explicit paths, distinct label,
                             and mock launchctl; never touches real HOME hooks or shared launchd).
  --install-dir <dir>        App install root (default: ~/.local/share/orca-pet-stage)
  --bin-dir <dir>            Stable helper bin dir (default: <install-dir>/bin)
  --config-path <file>       Config JSON path (default: ~/.config/orca-pet-stage/config.json)
  --state-path <file>        State JSON path (default: <install-dir>/state.json)
  --token-path <file>        Auth token path (default: <install-dir>/auth.token)
  --plist-dir <dir>          LaunchAgents dir (default: ~/Library/LaunchAgents)
  --label <label>            LaunchAgent label (default: com.local.orca-pet-stage)
  --log-path <file>          Log file path (default: ~/Library/Logs/orca-pet-stage.log)
  --launchctl-bin <path>     Override launchctl executable (required in --isolated)
  --orca-bin <path>          Override orca CLI executable (used if present or in --isolated)
  --integrate-script <path>  Override integrate-tools.py path
  --hooks-home <dir>         Home directory for tool hook cleanup (required in --isolated unless --skip-hooks)
  --skip-hooks               Skip managed hook revocation explicitly
  --with-orca-plugin         Require Orca plugin revocation check (also auto-checked when --orca-bin found)
  --purge                    Also delete config, state, token, logs, and backups
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --isolated) ISOLATED=1; shift ;;
    --install-dir) APP_INSTALL_DIR="$2"; shift 2 ;;
    --bin-dir) BIN_DIR="$2"; shift 2 ;;
    --config-path) CONFIG_PATH="$2"; shift 2 ;;
    --state-path) STATE_PATH="$2"; shift 2 ;;
    --token-path) TOKEN_PATH="$2"; shift 2 ;;
    --plist-dir) PLIST_DIR="$2"; shift 2 ;;
    --label) PLIST_LABEL="$2"; shift 2 ;;
    --log-path) LOG_PATH="$2"; shift 2 ;;
    --launchctl-bin) LAUNCHCTL_BIN="$2"; shift 2 ;;
    --orca-bin) ORCA_BIN_OVERRIDE="$2"; shift 2 ;;
    --integrate-script) INTEGRATE_SCRIPT="$2"; shift 2 ;;
    --hooks-home) HOOKS_HOME="$2"; shift 2 ;;
    --skip-hooks) SKIP_HOOKS=1; shift ;;
    --with-orca-plugin) WITH_ORCA_PLUGIN=1; shift ;;
    --purge) PURGE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

fail_retain() {
  echo "ERROR: $*" >&2
  echo "Retained StageHelper, notify-stage.sh, OrcaPetStage.app, and backups for safe recovery." >&2
  if [[ -n "${BIN_DIR}" ]]; then
    echo "Recovery: resolve the error above, then re-run uninstall.sh (or restore backups from ${APP_INSTALL_DIR}/backups)." >&2
  fi
  exit 1
}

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

HOME_NORM="$(normalize_path "${HOME}")"
APP_INSTALL_DIR="$(normalize_path "${APP_INSTALL_DIR}")"
BIN_DIR="$(normalize_path "${BIN_DIR}")"
CONFIG_PATH="$(normalize_path "${CONFIG_PATH}")"
STATE_PATH="$(normalize_path "${STATE_PATH}")"
TOKEN_PATH="$(normalize_path "${TOKEN_PATH}")"
PLIST_DIR="$(normalize_path "${PLIST_DIR}")"
LOG_PATH="$(normalize_path "${LOG_PATH}")"
LAUNCHCTL_BIN="$(normalize_path "${LAUNCHCTL_BIN}")"
ORCA_BIN_OVERRIDE="$(normalize_path "${ORCA_BIN_OVERRIDE}")"
INTEGRATE_SCRIPT="$(normalize_path "${INTEGRATE_SCRIPT}")"
HOOKS_HOME="$(normalize_path "${HOOKS_HOME}")"

MY_UID="$(id -u)"

if [[ "${ISOLATED}" == "1" ]]; then
  [[ -n "${APP_INSTALL_DIR}" ]] || fail_retain "--isolated requires --install-dir."
  [[ -n "${CONFIG_PATH}" ]] || fail_retain "--isolated requires --config-path."
  [[ -n "${STATE_PATH}" ]] || fail_retain "--isolated requires --state-path."
  [[ -n "${TOKEN_PATH}" ]] || fail_retain "--isolated requires --token-path."
  [[ -n "${PLIST_DIR}" ]] || fail_retain "--isolated requires --plist-dir."
  [[ -n "${LAUNCHCTL_BIN}" ]] || fail_retain "--isolated requires --launchctl-bin <mock>."
  REAL_LCTL="$(realpath "${LAUNCHCTL_BIN}" 2>/dev/null || echo "${LAUNCHCTL_BIN}")"
  if [[ "${REAL_LCTL}" == "/bin/launchctl" || "${REAL_LCTL}" == "/usr/bin/launchctl" ]]; then
    fail_retain "--isolated must never invoke system launchctl (${REAL_LCTL})."
  fi
  if [[ -z "${PLIST_LABEL}" ]]; then
    PLIST_LABEL="com.local.orca-pet-stage.isolated"
  fi
  [[ "${PLIST_LABEL}" != "${DEFAULT_LIVE_LABEL}" ]] || fail_retain "--isolated must not use live LaunchAgent label ${DEFAULT_LIVE_LABEL}."
  LIVE_LAUNCH_AGENTS="$(normalize_path "${HOME_NORM}/Library/LaunchAgents")"
  PLIST_DIR_REAL="$(normalize_path "$(realpath "${PLIST_DIR}" 2>/dev/null || printf '%s' "${PLIST_DIR}")")"
  LIVE_LA_REAL="$(normalize_path "$(realpath "${LIVE_LAUNCH_AGENTS}" 2>/dev/null || printf '%s' "${LIVE_LAUNCH_AGENTS}")")"
  if [[ "${PLIST_DIR}" == "${LIVE_LAUNCH_AGENTS}" || "${PLIST_DIR_REAL}" == "${LIVE_LA_REAL}" ]]; then
    fail_retain "--isolated must not target ~/Library/LaunchAgents."
  fi
  [[ -n "${BIN_DIR}" ]] || BIN_DIR="${APP_INSTALL_DIR}/bin"
  [[ -n "${LOG_PATH}" ]] || LOG_PATH="${APP_INSTALL_DIR}/logs/orca-pet-stage.log"
  if [[ "${SKIP_HOOKS}" -eq 0 && -z "${HOOKS_HOME}" ]]; then
    fail_retain "--isolated requires --hooks-home <dir> (or --skip-hooks)."
  fi
else
  [[ -n "${APP_INSTALL_DIR}" ]] || APP_INSTALL_DIR="${HOME_NORM}/.local/share/orca-pet-stage"
  [[ -n "${BIN_DIR}" ]] || BIN_DIR="${APP_INSTALL_DIR}/bin"
  [[ -n "${CONFIG_PATH}" ]] || CONFIG_PATH="${HOME_NORM}/.config/orca-pet-stage/config.json"
  [[ -n "${STATE_PATH}" ]] || STATE_PATH="${APP_INSTALL_DIR}/state.json"
  [[ -n "${TOKEN_PATH}" ]] || TOKEN_PATH="${APP_INSTALL_DIR}/auth.token"
  [[ -n "${PLIST_DIR}" ]] || PLIST_DIR="${HOME_NORM}/Library/LaunchAgents"
  [[ -n "${PLIST_LABEL}" ]] || PLIST_LABEL="${DEFAULT_LIVE_LABEL}"
  [[ -n "${LOG_PATH}" ]] || LOG_PATH="${HOME_NORM}/Library/Logs/orca-pet-stage.log"
  [[ -n "${LAUNCHCTL_BIN}" ]] || LAUNCHCTL_BIN="/bin/launchctl"
  [[ -n "${HOOKS_HOME}" ]] || HOOKS_HOME="${HOME_NORM}"
fi

APP_INSTALL_DIR="$(normalize_path "${APP_INSTALL_DIR}")"
BIN_DIR="$(normalize_path "${BIN_DIR}")"
CONFIG_PATH="$(normalize_path "${CONFIG_PATH}")"
STATE_PATH="$(normalize_path "${STATE_PATH}")"
TOKEN_PATH="$(normalize_path "${TOKEN_PATH}")"
PLIST_DIR="$(normalize_path "${PLIST_DIR}")"
LOG_PATH="$(normalize_path "${LOG_PATH}")"
HOOKS_HOME="$(normalize_path "${HOOKS_HOME}")"

# Safety guards on destructive paths
assert_safe_purge_path() {
  local p
  p="$(normalize_path "$1")"
  if [[ -z "${p}" || "${p}" == "/" || "${p}" == "${HOME_NORM}" || "${p}" == "/tmp" || "${p}" == "/private/tmp" || "${p}" == "/var" || "${p}" == "/private/var" ]]; then
    fail_retain "Refusing unsafe path for removal: '${p}'"
  fi
  if [[ -L "${p}" ]]; then
    fail_retain "Refusing to remove symlink: ${p}"
  fi
}

PLIST_PATH="${PLIST_DIR}/${PLIST_LABEL}.plist"
APP_BUNDLE="${APP_INSTALL_DIR}/OrcaPetStage.app"
APP_BIN="${APP_BUNDLE}/Contents/MacOS/OrcaPetStage"
META_PATH="${APP_INSTALL_DIR}/state/resource-deployment.json"

assert_safe_purge_path "${APP_INSTALL_DIR}"
assert_safe_purge_path "${BIN_DIR}"
assert_safe_purge_path "${PLIST_PATH}"

if [[ -L "${PLIST_PATH}" ]]; then
  fail_retain "LaunchAgent plist is a symlink: ${PLIST_PATH}"
fi
if [[ -e "${PLIST_PATH}" ]]; then
  PLIST_OWNER="$(stat -f '%u' "${PLIST_PATH}")"
  [[ "${PLIST_OWNER}" == "${MY_UID}" ]] || fail_retain "LaunchAgent plist ownership mismatch: ${PLIST_PATH}"
fi

# Step 1: Revoke managed external entries FIRST before removing helpers/app.
echo "==> [1/3] Revoking managed external entries"

if [[ "${SKIP_HOOKS}" -eq 0 ]]; then
  if [[ -f "${INTEGRATE_SCRIPT}" && ! -L "${INTEGRATE_SCRIPT}" ]]; then
    command -v python3 >/dev/null 2>&1 || fail_retain "python3 is required to revoke managed tool hooks via ${INTEGRATE_SCRIPT}."
    echo "   Removing managed tool hooks via ${INTEGRATE_SCRIPT} (home=${HOOKS_HOME})"
    set +e
    HOOK_OUT="$(python3 "${INTEGRATE_SCRIPT}" uninstall all --home "${HOOKS_HOME}" --notify-script "${BIN_DIR}/notify-stage.sh" 2>&1)"
    HOOK_RC=$?
    set -e
    if [[ "${HOOK_RC}" -ne 0 ]]; then
      echo "${HOOK_OUT}" >&2
      fail_retain "Failed to revoke managed tool hooks (rc=${HOOK_RC}). Fix hook config conflicts/permissions before removing helpers."
    fi
  else
    # Without integrate-tools.py, refuse to remove helpers if known hook configs still reference them.
    BIN_DIR_NORM="$(normalize_path "${BIN_DIR}")"
    BIN_DIR_REAL="$(normalize_path "$(realpath "${BIN_DIR_NORM}" 2>/dev/null || printf '%s' "${BIN_DIR_NORM}")")"
    BIN_CANDIDATES=("${BIN_DIR_NORM}")
    if [[ "${BIN_DIR_REAL}" != "${BIN_DIR_NORM}" ]]; then
      BIN_CANDIDATES+=("${BIN_DIR_REAL}")
    fi
    if [[ "${BIN_DIR_NORM}" == /private/tmp/* || "${BIN_DIR_NORM}" == /private/var/* ]]; then
      BIN_CANDIDATES+=("${BIN_DIR_NORM#/private}")
    elif [[ "${BIN_DIR_REAL}" == /private/tmp/* || "${BIN_DIR_REAL}" == /private/var/* ]]; then
      ALT_BIN="${BIN_DIR_REAL#/private}"
      if [[ "${ALT_BIN}" != "${BIN_DIR_NORM}" ]]; then
        BIN_CANDIDATES+=("${ALT_BIN}")
      fi
    fi

    FOUND_REFS=""
    for rel in \
      ".claude/settings.json" \
      ".codex/hooks.json" \
      ".dsh/hooks.json" \
      ".gemini/config/hooks.json" \
      ".cursor/hooks.json" \
      ".gemini/settings.json" \
      ".config/opencode/plugins/orca-pet-stage.js"; do
      cand="${HOOKS_HOME}/${rel}"
      if [[ -f "${cand}" && ! -L "${cand}" ]]; then
        for bdir in "${BIN_CANDIDATES[@]}"; do
          if grep -Fq "${bdir}/notify-stage.sh" "${cand}" 2>/dev/null || grep -Fq "${bdir}/StageHelper" "${cand}" 2>/dev/null; then
            FOUND_REFS="${FOUND_REFS} ${cand}"
            break
          fi
        done
      fi
    done
    if [[ -n "${FOUND_REFS}" ]]; then
      fail_retain "Managed hook references remain (${FOUND_REFS}) and integrate-tools.py was not found at ${INTEGRATE_SCRIPT}. Pass --integrate-script <path> or remove entries manually first."
    fi
    echo "   No integrate-tools.py present and no managed hook references detected under ${HOOKS_HOME}."
  fi
else
  echo "   Skipped hook revocation (--skip-hooks)."
fi

ORCA_BIN="${ORCA_BIN_OVERRIDE}"
if [[ -z "${ORCA_BIN}" && "${ISOLATED}" != "1" ]]; then
  ORCA_BIN="$(command -v orca || true)"
  if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
    ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
  fi
fi

if [[ "${WITH_ORCA_PLUGIN}" -eq 1 && -z "${ORCA_BIN}" ]]; then
  fail_retain "--with-orca-plugin requested, but Orca CLI was not found to verify/revoke plugin ${PLUGIN_ID}."
fi

if [[ -n "${ORCA_BIN}" && -x "${ORCA_BIN}" ]]; then
  set +e
  PLUGIN_LIST_OUT="$("${ORCA_BIN}" plugin list 2>&1)"
  LIST_RC=$?
  set -e
  if [[ "${LIST_RC}" -ne 0 ]]; then
    fail_retain "Failed to query Orca plugins via ${ORCA_BIN} (rc=${LIST_RC}): ${PLUGIN_LIST_OUT}"
  fi
  if awk -v id="${PLUGIN_ID}" '$1 == id { found=1 } END { exit !found }' <<< "${PLUGIN_LIST_OUT}"; then
    echo "   Disabling and uninstalling Orca plugin ${PLUGIN_ID}"
    set +e
    "${ORCA_BIN}" plugin disable "${PLUGIN_ID}" >/dev/null 2>&1
    DIS_RC=$?
    "${ORCA_BIN}" plugin uninstall "${PLUGIN_ID}" >/dev/null 2>&1
    UN_RC=$?
    set -e
    if [[ "${DIS_RC}" -ne 0 || "${UN_RC}" -ne 0 ]]; then
      fail_retain "Failed to disable/uninstall Orca plugin ${PLUGIN_ID} (disable=${DIS_RC}, uninstall=${UN_RC})."
    fi
  fi
fi

# Step 2: Stop and remove managed LaunchAgent plist.
echo "==> [2/3] Stopping and removing LaunchAgent ${PLIST_LABEL}"
if [[ -x "${LAUNCHCTL_BIN}" ]]; then
  if "${LAUNCHCTL_BIN}" print "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1; then
    set +e
    "${LAUNCHCTL_BIN}" bootout "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1
    BOOTOUT_RC=$?
    set -e
    if [[ "${BOOTOUT_RC}" -ne 0 ]] && "${LAUNCHCTL_BIN}" print "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1; then
      fail_retain "Failed to bootout LaunchAgent ${PLIST_LABEL} (rc=${BOOTOUT_RC})."
    fi
  fi
fi

if [[ -f "${PLIST_PATH}" ]]; then
  rm -f "${PLIST_PATH}"
fi

# Only check/signal running process matching exact APP_BIN in non-isolated live mode.
if [[ "${ISOLATED}" != "1" ]]; then
  for _ in $(seq 1 20); do
    if ! pgrep -f "${APP_BIN}" >/dev/null 2>&1; then
      break
    fi
    sleep 0.15
  done
  if pgrep -f "${APP_BIN}" >/dev/null 2>&1; then
    pkill -TERM -f "${APP_BIN}" >/dev/null 2>&1 || true
    sleep 0.3
  fi
fi

if [[ -f "${META_PATH}" ]] && grep -q '"smAppServiceHandoff"[[:space:]]*:[[:space:]]*true' "${META_PATH}" 2>/dev/null; then
  echo "   Note: If Login Item was enabled via SMAppService, remove 'AI Pet Stage' under System Settings -> General -> Login Items."
fi

# Step 3: Remove app bundle, staged plugin, and helpers.
echo "==> [3/3] Removing installed files"
if [[ "${PURGE}" -eq 1 ]]; then
  assert_safe_purge_path "${CONFIG_PATH}"
  assert_safe_purge_path "${STATE_PATH}"
  assert_safe_purge_path "${TOKEN_PATH}"
  assert_safe_purge_path "${LOG_PATH}"
  echo "   Purging app, helpers, config, state, token, logs, and backups"
  rm -rf "${APP_INSTALL_DIR}" "${BIN_DIR}" "${CONFIG_PATH}" "${STATE_PATH}" "${TOKEN_PATH}" "${LOG_PATH}"
else
  echo "   Removing OrcaPetStage.app, staged plugin, auth.token, and helpers (preserving config, state, and backups)"
  [[ ! -L "${APP_BUNDLE}" ]] || fail_retain "Refusing to remove symlink: ${APP_BUNDLE}"
  [[ ! -L "${BIN_DIR}/notify-stage.sh" ]] || fail_retain "Refusing to remove symlink: ${BIN_DIR}/notify-stage.sh"
  [[ ! -L "${BIN_DIR}/StageHelper" ]] || fail_retain "Refusing to remove symlink: ${BIN_DIR}/StageHelper"
  rm -rf "${APP_BUNDLE}" "${APP_INSTALL_DIR}/plugin" "${TOKEN_PATH}" "${BIN_DIR}/notify-stage.sh" "${BIN_DIR}/StageHelper"
  rmdir "${BIN_DIR}" 2>/dev/null || true
fi

echo "Uninstall complete."
