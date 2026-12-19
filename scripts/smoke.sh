#!/usr/bin/env bash
set -euo pipefail

PLIST_LABEL="com.local.orca-pet-stage"
PLIST_PATH="${HOME}/Library/LaunchAgents/${PLIST_LABEL}.plist"
STAGE_PORT="${ORCA_PET_STAGE_PORT:-19882}"
TOKEN_PATH="${ORCA_PET_STAGE_TOKEN_PATH:-${HOME}/.local/share/orca-pet-stage/auth.token}"
PLUGIN_ID="local.orca-pet-stage"
PLUGINS_LOCK="${HOME}/Library/Application Support/orca/plugins/plugins.lock.json"
UID_NUM="$(id -u)"

ORCA_BIN="$(command -v orca || true)"
if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
  ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
fi
if [[ -z "${ORCA_BIN}" ]]; then
  echo "ERROR: 'orca' CLI not found." >&2
  exit 1
fi

echo "==> [1/5] LaunchAgent status (${PLIST_LABEL})"
launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null
if grep -q "orca/workspaces" "${PLIST_PATH}" 2>/dev/null; then
  echo "ERROR: LaunchAgent plist must not reference temporary worktree paths" >&2
  exit 1
fi
echo "   LaunchAgent loaded and path clean."

echo "==> [2/5] Stage HTTP health & sanitization (127.0.0.1:${STAGE_PORT})"
HEALTH_JSON="$(curl -fsS "http://127.0.0.1:${STAGE_PORT}/health")"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d.get("ok") is True and d.get("status") == "ok", d
assert "config" not in d, "GET /health must not echo plaintext config"
pid = d["pid"]
ver = d.get("version", "?")
bots = d.get("discovered_bots_count", 0)
pets = d.get("discovered_pets_count", 0)
fallback = d.get("using_procedural_fallback", False)
enabled = d["enabled"]
visible = d["visible"]
active = d["active_count"]
pet_wins = d.get("pet_window_count", 0)
dock = d.get("resolved_dock_mode", d.get("dock_edge", "?"))
tts_cfg = d.get("tts_configured", False)
tts_on = d.get("tts_online", False)
tts_speak = d.get("tts_speak_configured", False)
sleeping = d["render_sleeping"]
print(
    f"   OK: v{ver} pid={pid}, bots={bots}, pets={pets} (fallback={fallback}), "
    f"dock={dock}, enabled={enabled}, visible={visible}, active={active}, windows={pet_wins}, "
    f"tts={tts_on}/{tts_cfg}, click_tts={tts_speak}, render_sleeping={sleeping}"
)
' "${HEALTH_JSON}"

PID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("pid", ""))' "${HEALTH_JSON}")"
if [[ -n "${PID}" ]]; then
  RSS_KB="$(ps -o rss= -p "${PID}" 2>/dev/null | tr -d ' ' || true)"
  if [[ -n "${RSS_KB}" ]]; then
    RSS_MB="$(python3 -c "print(f'{int(${RSS_KB})/1024:.1f} MB')")"
    echo "   Memory RSS: ${RSS_MB}"
  fi
fi

echo "==> [3/5] Local HTTP auth & state sanitization"
UNAUTH_CODE="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" -d '{}' "http://127.0.0.1:${STAGE_PORT}/config")"
if [[ "${UNAUTH_CODE}" != "401" && "${UNAUTH_CODE}" != "403" ]]; then
  echo "ERROR: Unauthenticated POST /config expected 401/403, got ${UNAUTH_CODE}" >&2
  exit 1
fi
if [[ ! -f "${TOKEN_PATH}" ]]; then
  echo "ERROR: Auth token file missing at ${TOKEN_PATH}" >&2
  exit 1
fi
AUTH_TOKEN="$(tr -d '\r\n' < "${TOKEN_PATH}")"
STATE_JSON="$(curl -fsS -H @<(printf 'Authorization: Bearer %s\n' "${AUTH_TOKEN}") "http://127.0.0.1:${STAGE_PORT}/state")"
python3 -c '
import json, os, sys
raw = sys.argv[1]
home = os.path.expanduser("~")
d = json.loads(raw)
assert d.get("ok") is True, d
assert "tts_cache" not in d, "GET /state must not dump historical tts_cache"
assert "active_interactions" in d and isinstance(d["active_interactions"], list), (
    "GET /state must include active_interactions list"
)
assert home not in raw, f"GET /state leaked raw home path: {home}"
cache_cnt = d.get("tts_cache_count", 0)
inter_cnt = len(d["active_interactions"])
print(
    f"   Auth guard (HTTP {sys.argv[2]}) & /state redaction OK "
    f"(tts_cache_count={cache_cnt}, active_interactions={inter_cnt})"
)
' "${STATE_JSON}" "${UNAUTH_CODE}"

PRIV_OUT="$(curl -sS -w '\n%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  -H @<(printf 'Authorization: Bearer %s\n' "${AUTH_TOKEN}") \
  -d '{"crosspet_bridge_enabled": true}' \
  "http://127.0.0.1:${STAGE_PORT}/config")"
PRIV_CODE="$(printf '%s\n' "${PRIV_OUT}" | tail -n 1)"
PRIV_BODY="$(printf '%s\n' "${PRIV_OUT}" | sed '$d')"
if [[ "${PRIV_CODE}" != "403" ]]; then
  echo "ERROR: Privileged POST /config (crosspet_bridge_enabled) expected 403, got ${PRIV_CODE}: ${PRIV_BODY}" >&2
  exit 1
fi
if ! grep -q "forbidden_config_fields" <<< "${PRIV_BODY}"; then
  echo "ERROR: Privileged POST /config expected forbidden_config_fields in 403 body, got: ${PRIV_BODY}" >&2
  exit 1
fi
echo "   Privileged key guard (crosspet_bridge_enabled -> HTTP 403) OK."

echo "==> [4/5] Orca plugin status (${PLUGIN_ID})"
PLUGIN_LINE="$("${ORCA_BIN}" plugin list | awk -v id="${PLUGIN_ID}" '$1 == id {print; found=1} END {exit !found}' || true)"
if [[ -z "${PLUGIN_LINE}" ]]; then
  echo "ERROR: ${PLUGIN_ID} not found in orca plugin list" >&2
  exit 1
fi
echo "   ${PLUGIN_LINE}"

echo "==> [5/5] Live plugin provenance check"
if [[ -f "${PLUGINS_LOCK}" ]]; then
  python3 -c '
import json, sys
lock = json.load(open(sys.argv[1]))
entry = lock.get("plugins", {}).get(sys.argv[2], {})
src_path = entry.get("source", {}).get("path", "")
assert "orca/workspaces" not in src_path, f"Plugin source points to worktree: {src_path}"
src_label = src_path or entry.get("source")
print(f"   Plugin source clean: {src_label}")
' "${PLUGINS_LOCK}" "${PLUGIN_ID}"
fi

echo "✅ Read-only smoke check passed."
