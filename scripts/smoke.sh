#!/usr/bin/env bash
set -euo pipefail

# Strictly read-only smoke verification for AI Pet Stage (OrcaPetStage.app).
# - Works in standalone (zero-Orca) mode and with optional Orca bridge plugin.
# - Sends ONLY read-only GET /health and GET /state requests (zero writes/mutations).
# - Supports full isolated path/port/label/tool overrides with '//' & trailing-slash normalization.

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

DEFAULT_PORT="19882"
DEFAULT_PLIST_LABEL="com.local.orca-pet-stage"
PLUGIN_ID="local.orca-pet-stage"

HOME_NORM="$(normalize_path "${HOME:-}")"
INSTALL_ROOT="$(normalize_path "${ORCA_PET_STAGE_ROOT:-${HOME_NORM}/.local/share/orca-pet-stage}")"
STAGE_PORT="${ORCA_PET_STAGE_PORT:-${DEFAULT_PORT}}"
TOKEN_PATH="$(normalize_path "${ORCA_PET_STAGE_TOKEN_PATH:-${INSTALL_ROOT}/auth.token}")"
CONFIG_PATH="$(normalize_path "${ORCA_PET_STAGE_CONFIG_PATH:-${ORCA_PET_STAGE_CONFIG:-${HOME_NORM}/.config/orca-pet-stage/config.json}}")"
STATE_PATH="$(normalize_path "${ORCA_PET_STAGE_STATE_PATH:-${INSTALL_ROOT}/state.json}")"
BIN_DIR="$(normalize_path "${ORCA_PET_STAGE_BIN_DIR:-${INSTALL_ROOT}/bin}")"
APP_PATH="$(normalize_path "${ORCA_PET_STAGE_APP_PATH:-${INSTALL_ROOT}/OrcaPetStage.app}")"
PLIST_DIR="$(normalize_path "${ORCA_PET_STAGE_PLIST_DIR:-${HOME_NORM}/Library/LaunchAgents}")"
PLIST_LABEL="${ORCA_PET_STAGE_PLIST_LABEL:-${DEFAULT_PLIST_LABEL}}"
PLUGINS_LOCK="$(normalize_path "${ORCA_PET_STAGE_PLUGINS_LOCK:-${HOME_NORM}/Library/Application Support/orca/plugins/plugins.lock.json}")"

SKIP_ORCA="${ORCA_PET_STAGE_SKIP_ORCA:-0}"
SKIP_LAUNCHCTL="${ORCA_PET_STAGE_SKIP_LAUNCHCTL:-0}"
LAUNCHCTL_BIN="$(normalize_path "${ORCA_PET_STAGE_LAUNCHCTL_BIN:-}")"
ORCA_BIN_OVERRIDE="$(normalize_path "${ORCA_PET_STAGE_ORCA_BIN:-}")"
REQUIRE_SIGNATURE="${ORCA_PET_STAGE_REQUIRE_SIGNATURE:-0}"
REQUIRE_ORCA_PLUGIN="${ORCA_PET_STAGE_REQUIRE_ORCA_PLUGIN:-0}"
REQUIRE_V2_STATE="${ORCA_PET_STAGE_REQUIRE_V2_STATE:-0}"

MY_UID="$(id -u)"
ORCA_SKIPPED=0

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

if ! [[ "${STAGE_PORT}" =~ ^[0-9]+$ ]] || [[ "${STAGE_PORT}" -lt 1024 || "${STAGE_PORT}" -gt 65535 ]]; then
  fail "Invalid ORCA_PET_STAGE_PORT '${STAGE_PORT}' (expected 1024..65535)."
fi

check_safe_exec_file() {
  local file="$1"
  local label="$2"
  [[ ! -L "${file}" ]] || fail "${label} must not be a symlink: ${file}"
  [[ -f "${file}" ]] || fail "${label} missing or not a regular file: ${file}"
  [[ -x "${file}" ]] || fail "${label} is not executable: ${file}"
  local owner nlink mode
  owner="$(stat -f '%u' "${file}")"
  nlink="$(stat -f '%l' "${file}")"
  mode="$(stat -f '%Lp' "${file}")"
  [[ "${owner}" == "${MY_UID}" ]] || fail "${label} ownership mismatch (owner=${owner}, expected=${MY_UID}): ${file}"
  [[ "${nlink}" == "1" ]] || fail "${label} must not be hardlinked (${nlink} links): ${file}"
  if (( (8#${mode} & 022) != 0 )); then
    fail "${label} must not be group/world-writable (mode ${mode}): ${file}"
  fi
}

check_signature_summary() {
  local target="$1"
  local label="$2"
  local is_bundle="$3"
  if ! command -v codesign >/dev/null 2>&1; then
    echo "   ${label} signature: SKIPPED (codesign not found)"
    return 0
  fi
  local dv_out=""
  local dv_rc=0
  dv_out="$(codesign -dv --verbose=2 "${target}" 2>&1)" || dv_rc=$?
  if [[ "${dv_rc}" -ne 0 ]]; then
    if grep -qi "not signed at all" <<< "${dv_out}"; then
      if [[ "${REQUIRE_SIGNATURE}" == "1" ]]; then
        fail "${label} is unsigned and ORCA_PET_STAGE_REQUIRE_SIGNATURE=1: ${target}"
      fi
      echo "   ${label} signature: WARNING unsigned (${target})"
      return 0
    fi
    fail "${label} codesign inspection failed (rc=${dv_rc}): ${dv_out}"
  fi
  if [[ "${is_bundle}" == "1" ]]; then
    codesign --verify --deep --strict "${target}" >/dev/null 2>&1 || fail "${label} signature verification failed: ${target}"
  else
    codesign --verify --strict "${target}" >/dev/null 2>&1 || fail "${label} signature verification failed: ${target}"
  fi
  local summary
  summary="$(awk -F= '/^(Identifier|Signature|Authority|TeamIdentifier|CodeDirectory)=/ {print $0}' <<< "${dv_out}" | tr '\n' ' ' | sed 's/ *$//')"
  echo "   ${label} signature OK: ${summary:-verified}"
}

# ---------------------------------------------------------------------------
echo "==> [1/6] App bundle & stable helpers (${APP_PATH}, ${BIN_DIR})"
# ---------------------------------------------------------------------------
[[ ! -L "${APP_PATH}" ]] || fail "App bundle must not be a symlink: ${APP_PATH}"
[[ -d "${APP_PATH}" ]] || fail "App bundle not found at ${APP_PATH}"
[[ "${APP_PATH}" != *"orca/workspaces"* ]] || fail "App bundle must not reference worktree path: ${APP_PATH}"

APP_BIN="${APP_PATH}/Contents/MacOS/OrcaPetStage"
check_safe_exec_file "${APP_BIN}" "App executable"
check_signature_summary "${APP_PATH}" "App bundle" "1"

INFO_PLIST="${APP_PATH}/Contents/Info.plist"
if [[ -e "${INFO_PLIST}" || -L "${INFO_PLIST}" ]]; then
  [[ ! -L "${INFO_PLIST}" ]] || fail "Info.plist must not be a symlink: ${INFO_PLIST}"
  plutil -lint "${INFO_PLIST}" >/dev/null || fail "Invalid Info.plist: ${INFO_PLIST}"
  APP_VER="$(plutil -extract CFBundleShortVersionString raw -o - "${INFO_PLIST}" 2>/dev/null || echo "?")"
  APP_BID="$(plutil -extract CFBundleIdentifier raw -o - "${INFO_PLIST}" 2>/dev/null || echo "?")"
  APP_NAME="$(plutil -extract CFBundleDisplayName raw -o - "${INFO_PLIST}" 2>/dev/null || echo "?")"
  echo "   Info.plist OK: ${APP_NAME} (${APP_BID}) v${APP_VER}"
fi

[[ ! -L "${BIN_DIR}" ]] || fail "Stable BIN_DIR must not be a symlink: ${BIN_DIR}"
[[ -d "${BIN_DIR}" ]] || fail "Stable BIN_DIR not found: ${BIN_DIR}"
[[ "${BIN_DIR}" != *"orca/workspaces"* ]] || fail "Stable BIN_DIR must not reference worktree path: ${BIN_DIR}"

NOTIFY_PATH="${BIN_DIR}/notify-stage.sh"
HELPER_PATH="${BIN_DIR}/StageHelper"
check_safe_exec_file "${NOTIFY_PATH}" "notify-stage.sh"
check_safe_exec_file "${HELPER_PATH}" "StageHelper"
check_signature_summary "${HELPER_PATH}" "StageHelper" "0"

APP_SHA="$(shasum -a 256 "${APP_BIN}" | awk '{print $1}')"
NOTIFY_SHA="$(shasum -a 256 "${NOTIFY_PATH}" | awk '{print $1}')"
HELPER_SHA="$(shasum -a 256 "${HELPER_PATH}" | awk '{print $1}')"
echo "   SHA-256 OrcaPetStage=${APP_SHA:0:12}... notify-stage.sh=${NOTIFY_SHA:0:12}... StageHelper=${HELPER_SHA:0:12}..."

for opt_pair in "config:${CONFIG_PATH}" "state:${STATE_PATH}"; do
  opt_label="${opt_pair%%:*}"
  opt_path="${opt_pair#*:}"
  if [[ -L "${opt_path}" ]]; then
    fail "${opt_label} file must not be a symlink: ${opt_path}"
  elif [[ -e "${opt_path}" ]]; then
    [[ -f "${opt_path}" ]] || fail "${opt_label} path is not a regular file: ${opt_path}"
    opt_mode="$(stat -f '%Lp' "${opt_path}")"
    if (( (8#${opt_mode} & 022) != 0 )); then
      fail "${opt_label} file must not be group/world-writable (mode ${opt_mode}): ${opt_path}"
    fi
    python3 -c 'import json, sys; d = json.load(open(sys.argv[1], encoding="utf-8")); assert isinstance(d, dict)' "${opt_path}" \
      || fail "${opt_label} file is not valid JSON object: ${opt_path}"
    echo "   ${opt_label} file OK (mode ${opt_mode}, valid JSON object)"
  else
    echo "   ${opt_label} file: not present (defaults active)"
  fi
done

# ---------------------------------------------------------------------------
echo "==> [2/6] Auth token security (${TOKEN_PATH})"
# ---------------------------------------------------------------------------
[[ ! -L "${TOKEN_PATH}" ]] || fail "Auth token must not be a symlink: ${TOKEN_PATH}"
[[ -f "${TOKEN_PATH}" ]] || fail "Auth token file missing or not a regular file: ${TOKEN_PATH}"
TOKEN_OWNER="$(stat -f '%u' "${TOKEN_PATH}")"
TOKEN_NLINK="$(stat -f '%l' "${TOKEN_PATH}")"
TOKEN_MODE="$(stat -f '%Lp' "${TOKEN_PATH}")"
TOKEN_SIZE="$(stat -f '%z' "${TOKEN_PATH}")"
[[ "${TOKEN_OWNER}" == "${MY_UID}" ]] || fail "Auth token ownership mismatch (owner=${TOKEN_OWNER}, expected=${MY_UID}): ${TOKEN_PATH}"
[[ "${TOKEN_NLINK}" == "1" ]] || fail "Auth token must not be hardlinked (${TOKEN_NLINK} links): ${TOKEN_PATH}"
[[ "${TOKEN_MODE}" == "600" ]] || fail "Auth token permissions must be strictly 0600 (got ${TOKEN_MODE}): ${TOKEN_PATH}"
if [[ "${TOKEN_SIZE}" -le 0 || "${TOKEN_SIZE}" -gt 512 ]]; then
  fail "Auth token file size out of range (${TOKEN_SIZE} bytes): ${TOKEN_PATH}"
fi
AUTH_TOKEN="$(python3 - "${TOKEN_PATH}" <<'PY'
import re, sys
raw = open(sys.argv[1], "rb").read().decode("utf-8")
tok = raw.strip()
if "\n" in tok or "\r" in tok or not re.fullmatch(r"[0-9a-fA-F_-]{32,256}", tok):
    sys.exit(1)
print(tok, end="")
PY
)" || fail "Auth token format invalid (expected 32..256 chars of [0-9a-fA-F_-])."
echo "   Auth token OK (mode 0600, regular single-link file, length valid)."

# ---------------------------------------------------------------------------
echo "==> [3/6] Stage HTTP GET /health (127.0.0.1:${STAGE_PORT})"
# ---------------------------------------------------------------------------
HEALTH_OUT="$(curl -sS --noproxy '*' --connect-timeout 1 --max-time 3 --max-redirs 0 \
  -w '\n%{http_code}' "http://127.0.0.1:${STAGE_PORT}/health")" \
  || fail "GET /health request failed on 127.0.0.1:${STAGE_PORT}"
HEALTH_CODE="$(printf '%s\n' "${HEALTH_OUT}" | tail -n 1)"
HEALTH_JSON="$(printf '%s\n' "${HEALTH_OUT}" | sed '$d')"
[[ "${HEALTH_CODE}" == "200" ]] || fail "GET /health expected HTTP 200, got ${HEALTH_CODE}"

HEALTH_PARSED="$(python3 - "${HEALTH_JSON}" "${HOME_NORM}" "${AUTH_TOKEN}" <<'PY'
import json, os, sys

raw, home_norm, token = sys.argv[1:4]
d = json.loads(raw)
assert isinstance(d, dict), "GET /health must return a JSON object"
assert d.get("ok") is True and d.get("status") == "ok", f"GET /health bad status: {d.get('ok')}/{d.get('status')}"

forbidden = {
    "config", "token", "auth_token", "authToken", "authorization",
    "tts_cache", "ttsSpeakCommand", "tts_speak_command",
    "ttsStatusUrl", "tts_status_url", "ttsSpeakUrl", "tts_speak_url",
    "customHostApps", "custom_host_apps", "petsDirs", "pets_dirs",
    "prompt", "message", "transcript", "secret", "api_key", "password",
}
leaked = sorted(forbidden & set(d.keys()))
assert not leaked, f"GET /health exposed sensitive fields: {leaked}"
assert token not in raw, "GET /health leaked auth token"

home_checks = []
for h in (home_norm, os.path.realpath(home_norm) if home_norm else ""):
    if h and h != "/" and h not in home_checks:
        home_checks.append(h)
for h in home_checks:
    assert h not in raw, "GET /health leaked raw HOME path"

pid = d.get("pid")
if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
    pid = ""
ver = d.get("version", "?")
enabled = d.get("enabled", "?")
visible = d.get("visible", "?")
active = d.get("active_count", d.get("total_active_sessions", "?"))
sleeping = d.get("render_sleeping", "?")
summary = f"OK: v{ver} pid={pid or '?'} enabled={enabled} visible={visible} active={active} render_sleeping={sleeping}"
print(f"{pid}\t{summary}", end="")
PY
)" || fail "GET /health response validation failed."
HEALTH_PID="${HEALTH_PARSED%%$'\t'*}"
HEALTH_SUMMARY="${HEALTH_PARSED#*$'\t'}"
echo "   ${HEALTH_SUMMARY}"

if [[ -n "${HEALTH_PID}" ]]; then
  RSS_KB="$(ps -o rss= -p "${HEALTH_PID}" 2>/dev/null | tr -d ' ' || true)"
  if [[ "${RSS_KB}" =~ ^[0-9]+$ ]]; then
    RSS_MB="$(python3 -c "print(f'{int(${RSS_KB})/1024:.1f} MB')")"
    echo "   Memory RSS: ${RSS_MB}"
  fi
fi

# ---------------------------------------------------------------------------
echo "==> [4/6] Stage HTTP auth guard & read-only GET /state"
# ---------------------------------------------------------------------------
UNAUTH_CODE="$(curl -s --noproxy '*' --connect-timeout 1 --max-time 3 --max-redirs 0 \
  -o /dev/null -w '%{http_code}' "http://127.0.0.1:${STAGE_PORT}/state")" \
  || fail "Unauthenticated GET /state request failed on 127.0.0.1:${STAGE_PORT}"
[[ "${UNAUTH_CODE}" == "401" ]] \
  || fail "Unauthenticated GET /state expected HTTP 401, got ${UNAUTH_CODE}"

STATE_OUT="$(curl -sS --noproxy '*' --connect-timeout 1 --max-time 3 --max-redirs 0 \
  -w '\n%{http_code}' \
  -H @<(printf 'Authorization: Bearer %s\n' "${AUTH_TOKEN}") \
  "http://127.0.0.1:${STAGE_PORT}/state")" \
  || fail "Authenticated GET /state request failed on 127.0.0.1:${STAGE_PORT}"
STATE_CODE="$(printf '%s\n' "${STATE_OUT}" | tail -n 1)"
STATE_JSON="$(printf '%s\n' "${STATE_OUT}" | sed '$d')"
[[ "${STATE_CODE}" == "200" ]] || fail "Authenticated GET /state expected HTTP 200, got ${STATE_CODE}"

python3 - "${STATE_JSON}" "${HOME_NORM}" "${AUTH_TOKEN}" "${REQUIRE_V2_STATE}" <<'PY'
import json, os, sys

raw, home_norm, token, req_v2 = sys.argv[1:5]
d = json.loads(raw)
assert isinstance(d, dict), "GET /state must return a JSON object"

forbidden = {
    "tts_cache", "ttsSpeakCommand", "tts_speak_command",
    "api_key", "secret", "authorization", "token", "auth_token", "authToken", "password",
    "prompt", "message", "transcript", "raw_payload", "tool_input", "tool_output",
}
leaked = sorted(forbidden & set(d.keys()))
assert not leaked, f"GET /state exposed sensitive fields: {leaked}"
assert token not in raw, "GET /state leaked auth token"

home_checks = []
for h in (home_norm, os.path.realpath(home_norm) if home_norm else ""):
    if h and h != "/" and h not in home_checks:
        home_checks.append(h)
for h in home_checks:
    assert h not in raw, "GET /state leaked raw HOME path"

def is_nonneg_int(val):
    return isinstance(val, int) and not isinstance(val, bool) and val >= 0

if d.get("schema_version") == 2:
    if "ok" in d:
        assert d["ok"] is True, "GET /state v2 ok must be true when present"
    assert d.get("runtime_state") in ("running", "paused", "disabled"), f"Invalid runtime_state: {d.get('runtime_state')!r}"
    assert is_nonneg_int(d.get("connected_harness_count")), "Missing/invalid connected_harness_count"
    assert is_nonneg_int(d.get("total_active_sessions")), "Missing/invalid total_active_sessions"
    assert is_nonneg_int(d.get("total_badge_count")), "Missing/invalid total_badge_count"
    assert isinstance(d.get("has_any_asking"), bool), "Missing/invalid has_any_asking"
    assert isinstance(d.get("orca_split_named_bots"), bool), "Missing/invalid orca_split_named_bots"
    assert isinstance(d.get("harnesses"), list), "Missing/invalid harnesses list"
    orca_conn = d.get("orca_connection")
    assert isinstance(orca_conn, dict), "Missing/invalid orca_connection object"
    assert orca_conn.get("state") in ("not_connected", "pending_handshake", "connected", "error"), (
        f"Invalid orca_connection.state: {orca_conn.get('state')!r}"
    )
    assert isinstance(orca_conn.get("handshake_verified"), bool), "Missing/invalid orca_connection.handshake_verified"
    if "diagnostics" in d:
        assert isinstance(d["diagnostics"], dict), "Invalid diagnostics object"
    print(
        f"   Auth guard (HTTP 401) & /state v2 OK "
        f"(runtime_state={d['runtime_state']}, connected={d['connected_harness_count']}, "
        f"sessions={d['total_active_sessions']}, badge={d['total_badge_count']}, "
        f"asking={d['has_any_asking']}, orca_conn={orca_conn['state']})"
    )
elif req_v2 == "1":
    raise AssertionError("GET /state expected schema_version=2 (ORCA_PET_STAGE_REQUIRE_V2_STATE=1)")
else:
    assert d.get("ok") is True, "GET /state ok must be true"
    assert isinstance(d.get("version"), str) and d["version"], "Missing/invalid version"
    assert isinstance(d.get("visible"), bool), "Missing/invalid visible"
    assert is_nonneg_int(d.get("active_count")), "Missing/invalid active_count"
    assert isinstance(d.get("active_interactions"), list), "Missing/invalid active_interactions list"
    print(
        f"   Auth guard (HTTP 401) & /state legacy-v1 OK "
        f"(v{d['version']}, visible={d['visible']}, active_count={d['active_count']}, "
        f"interactions={len(d['active_interactions'])})"
    )
PY

# ---------------------------------------------------------------------------
echo "==> [5/6] LaunchAgents KeepAlive & path check (${PLIST_DIR})"
# ---------------------------------------------------------------------------
if [[ -L "${PLIST_DIR}" ]]; then
  fail "LaunchAgents directory must not be a symlink: ${PLIST_DIR}"
elif [[ -d "${PLIST_DIR}" ]]; then
  MATCHED_COUNT=0
  FOUND_LEGACY=""
  shopt -s nullglob
  for plist in "${PLIST_DIR}"/*.plist; do
    if [[ -L "${plist}" ]]; then
      base_p="$(basename "${plist}")"
      if [[ "${base_p}" == "${PLIST_LABEL}.plist" || "${base_p}" == com.local.orca-pet-stage*.plist ]]; then
        fail "LaunchAgent plist must not be a symlink: ${plist}"
      fi
      continue
    fi
    is_target=0
    base_p="$(basename "${plist}")"
    if [[ "${base_p}" == "${PLIST_LABEL}.plist" || "${base_p}" == com.local.orca-pet-stage*.plist ]]; then
      is_target=1
    elif python3 -c '
import plistlib, sys
try:
    with open(sys.argv[1], "rb") as fh:
        data = plistlib.load(fh)
except Exception:
    sys.exit(1)
label = str(data.get("Label", "")).lower()
prog = " ".join(str(x) for x in data.get("ProgramArguments", []))
if "orca-pet-stage" in label or "ai-pet-stage" in label or "OrcaPetStage" in prog:
    sys.exit(0)
sys.exit(1)
' "${plist}" 2>/dev/null; then
      is_target=1
    fi

    if [[ "${is_target}" -eq 1 ]]; then
      MATCHED_COUNT=$((MATCHED_COUNT + 1))
      plutil -lint "${plist}" >/dev/null || fail "Invalid LaunchAgent plist: ${plist}"
      if grep -q "orca/workspaces" "${plist}" 2>/dev/null; then
        fail "LaunchAgent plist must not reference worktree paths: ${plist}"
      fi
      if KA_XML="$(plutil -extract KeepAlive xml1 -o - "${plist}" 2>/dev/null)"; then
        if grep -q '<true/>' <<< "${KA_XML}"; then
          FOUND_LEGACY="${plist} (KeepAlive=true)"
          break
        elif grep -q '<dict>' <<< "${KA_XML}" && ! grep -q '<dict/>' <<< "${KA_XML}"; then
          FOUND_LEGACY="${plist} (KeepAlive dict)"
          break
        fi
      fi
    fi
  done
  shopt -u nullglob

  if [[ -n "${FOUND_LEGACY}" ]]; then
    fail "Legacy KeepAlive detected in ${FOUND_LEGACY}. Back up and re-run scripts/install.sh to migrate to KeepAlive=false so quitting never auto-restarts."
  fi
  if [[ "${MATCHED_COUNT}" -eq 0 ]]; then
    echo "   No matching LaunchAgent plist under ${PLIST_DIR} (standalone / SMAppService mode)."
  else
    echo "   LaunchAgent plist check OK (${MATCHED_COUNT} checked, KeepAlive disabled, no worktree refs)."
  fi

  PLIST_PATH="${PLIST_DIR}/${PLIST_LABEL}.plist"
  if [[ "${SKIP_LAUNCHCTL}" != "1" && -f "${PLIST_PATH}" ]]; then
    LCTL_BIN="${LAUNCHCTL_BIN}"
    if [[ -z "${LCTL_BIN}" && "${PLIST_DIR}" == "${HOME_NORM}/Library/LaunchAgents" ]]; then
      LCTL_BIN="/bin/launchctl"
    fi
    if [[ -n "${LCTL_BIN}" && -x "${LCTL_BIN}" ]]; then
      if "${LCTL_BIN}" print "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1; then
        echo "   launchctl status: loaded (gui/${MY_UID}/${PLIST_LABEL})"
      else
        echo "   launchctl status: not loaded (may be running via SMAppService or direct launch)"
      fi
    fi
  fi
else
  echo "   LaunchAgents dir not present (${PLIST_DIR}); no legacy KeepAlive plists."
fi

# ---------------------------------------------------------------------------
echo "==> [6/6] Optional Orca bridge plugin status (${PLUGIN_ID})"
# ---------------------------------------------------------------------------
if [[ "${SKIP_ORCA}" == "1" ]]; then
  ORCA_SKIPPED=1
  echo "   SKIPPED (ORCA_PET_STAGE_SKIP_ORCA=1)"
else
  ORCA_BIN=""
  if [[ -n "${ORCA_BIN_OVERRIDE}" ]]; then
    [[ -x "${ORCA_BIN_OVERRIDE}" ]] || fail "ORCA_PET_STAGE_ORCA_BIN is not executable: ${ORCA_BIN_OVERRIDE}"
    ORCA_BIN="${ORCA_BIN_OVERRIDE}"
  else
    ORCA_BIN="$(command -v orca || true)"
    if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
      ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
    fi
  fi

  if [[ -z "${ORCA_BIN}" ]]; then
    ORCA_SKIPPED=1
    echo "   SKIPPED (standalone mode; orca CLI not found)"
  else
    PLUGIN_LIST_OUT="$("${ORCA_BIN}" plugin list 2>&1)" \
      || fail "orca plugin list failed: ${PLUGIN_LIST_OUT}"
    PLUGIN_LINE="$(awk -v id="${PLUGIN_ID}" '$1 == id {print; found=1} END {exit !found}' <<< "${PLUGIN_LIST_OUT}" || true)"
    if [[ -n "${PLUGIN_LINE}" ]]; then
      echo "   ${PLUGIN_LINE}"
    elif [[ "${REQUIRE_ORCA_PLUGIN}" == "1" ]]; then
      fail "${PLUGIN_ID} not found in orca plugin list (ORCA_PET_STAGE_REQUIRE_ORCA_PLUGIN=1)."
    else
      echo "   OPTIONAL: ${PLUGIN_ID} not installed in Orca (bridge plugin is opt-in)."
    fi

    if [[ -L "${PLUGINS_LOCK}" ]]; then
      fail "Orca plugins lockfile must not be a symlink: ${PLUGINS_LOCK}"
    elif [[ -f "${PLUGINS_LOCK}" ]]; then
      python3 - "${PLUGINS_LOCK}" "${PLUGIN_ID}" <<'PY' \
        || fail "Orca plugin provenance check failed for ${PLUGINS_LOCK}."
import json, sys
lock = json.load(open(sys.argv[1], encoding="utf-8"))
entry = lock.get("plugins", {}).get(sys.argv[2], {})
if not entry:
    print("   Plugin lockfile OK (no entry for plugin).")
    sys.exit(0)
src = entry.get("source", {})
src_path = src.get("path", "") if isinstance(src, dict) else str(src)
if "orca/workspaces" in src_path:
    print(f"ERROR: Plugin source points to worktree: {src_path}", file=sys.stderr)
    sys.exit(1)
print(f"   Plugin source clean: {src_path or src}")
PY
    fi
  fi
fi

if [[ "${ORCA_SKIPPED}" -eq 1 ]]; then
  echo "✅ Read-only smoke check passed (Orca plugin checks SKIPPED)."
else
  echo "✅ Read-only smoke check passed."
fi
