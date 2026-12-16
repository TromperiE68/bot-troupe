#!/usr/bin/env bash
set -euo pipefail

PLIST_LABEL="com.local.orca-pet-stage"
STAGE_PORT="${ORCA_PET_STAGE_PORT:-19882}"
PLUGIN_ID="local.orca-pet-stage"
UID_NUM="$(id -u)"

echo "==> [1/3] LaunchAgent status (${PLIST_LABEL})"
launchctl print "gui/${UID_NUM}/${PLIST_LABEL}" >/dev/null
echo "   LaunchAgent loaded."

echo "==> [2/3] Stage HTTP health (127.0.0.1:${STAGE_PORT})"
HEALTH_JSON="$(curl -fsS "http://127.0.0.1:${STAGE_PORT}/health")"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d.get("ok") is True and d.get("status") == "ok", d
pid = d["pid"]
bots = d.get("discovered_bots_count", 0)
pets = d.get("discovered_pets_count", 0)
fallback = d.get("using_procedural_fallback", False)
enabled = d["enabled"]
visible = d["visible"]
active = d["active_count"]
tts_cfg = d.get("tts_configured", False)
tts_on = d.get("tts_online", False)
sleeping = d["render_sleeping"]
print(
    f"   OK: pid={pid}, bots={bots}, pets={pets} (fallback={fallback}), "
    f"enabled={enabled}, visible={visible}, active={active}, "
    f"tts={tts_on}/{tts_cfg}, render_sleeping={sleeping}"
)
' "${HEALTH_JSON}"

PID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pid"])' "${HEALTH_JSON}")"
RSS_KB="$(ps -o rss= -p "${PID}" | tr -d ' ')"
RSS_MB="$(python3 -c "print(f'{int(${RSS_KB})/1024:.1f} MB')")"
echo "   Memory RSS: ${RSS_MB}"

echo "==> [3/3] Orca plugin status (${PLUGIN_ID})"
PLUGIN_LINE="$(orca plugin list | grep "${PLUGIN_ID}" || true)"
if [[ -z "${PLUGIN_LINE}" ]]; then
  echo "ERROR: ${PLUGIN_ID} not found in orca plugin list" >&2
  exit 1
fi
echo "   ${PLUGIN_LINE}"

echo "✅ Read-only smoke check passed."
