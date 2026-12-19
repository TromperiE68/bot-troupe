#!/usr/bin/env bash
set -euo pipefail

# Lightweight notification helper for Orca Pet Stage.
# Sends working / waiting / done / failed / idle / bubble events to the local
# loopback daemon (127.0.0.1:19882) using the local auth.token.
#
# Usage:
#   notify-stage.sh --bot codex --state working [--source codex] [--message "Running tests"]
#   notify-stage.sh --bot claude-code --bubble "Ready for review" [--duration 6]
#   notify-stage.sh codex done "Build finished"
#   notify-stage.sh --codex-notify '<json-from-codex>'
#   echo '<json-from-claude>' | notify-stage.sh --claude-hook [state]

PORT="${ORCA_PET_STAGE_PORT:-19882}"
BASE_URL="http://127.0.0.1:${PORT}"
TOKEN_PATH="${ORCA_PET_STAGE_TOKEN_PATH:-${HOME}/.local/share/orca-pet-stage/auth.token}"

BOT=""
DISPLAY_NAME=""
SOURCE=""
STATE=""
MESSAGE=""
BUBBLE=""
DURATION=""
OUTCOME=""
CODEX_NOTIFY=0
CODEX_JSON=""
CLAUDE_HOOK=0
BEST_EFFORT=0

usage() {
  cat <<'EOF'
Usage:
  notify-stage.sh --bot <id> --state <working|waiting|blocked|done|failed|idle> [options]
  notify-stage.sh --bot <id> --bubble <text> [--duration <sec>] [--source <name>]
  notify-stage.sh <bot> <working|waiting|done|failed|idle|bubble> [message]
  notify-stage.sh --codex-notify '<codex-json-arg>'
  notify-stage.sh --claude-hook [working|waiting|done|failed]   (reads JSON from stdin)

Options:
  --bot <id>             Target pet/bot slug (e.g. codex, claude-code, my-agent)
  --display-name <name>  Optional display label for the pet
  --source <name>        Event source tag (default: bot id or external)
  --state <state>        working | waiting | blocked | done | failed | idle
  --outcome <outcome>    Optional outcome (e.g. success, failure)
  --message <text>       Optional status/bubble message
  --bubble <text>        Send a standalone bubble via POST /bubble
  --duration <sec>       Bubble duration in seconds (3-15)
  --quiet                Exit 0 if stage daemon is offline or token is missing
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bot)
      BOT="${2:-}"
      shift 2
      ;;
    --display-name)
      DISPLAY_NAME="${2:-}"
      shift 2
      ;;
    --source)
      SOURCE="${2:-}"
      shift 2
      ;;
    --state)
      STATE="${2:-}"
      shift 2
      ;;
    --outcome)
      OUTCOME="${2:-}"
      shift 2
      ;;
    --message)
      MESSAGE="${2:-}"
      shift 2
      ;;
    --bubble)
      BUBBLE="${2:-}"
      shift 2
      ;;
    --duration)
      DURATION="${2:-}"
      shift 2
      ;;
    --codex-notify)
      CODEX_NOTIFY=1
      BEST_EFFORT=1
      if [[ $# -ge 2 ]]; then
        CODEX_JSON="$2"
        shift 2
      else
        shift 1
      fi
      ;;
    --claude-hook)
      CLAUDE_HOOK=1
      BEST_EFFORT=1
      if [[ $# -ge 2 && "${2:-}" != --* ]]; then
        STATE="$2"
        shift 2
      else
        shift 1
      fi
      ;;
    --quiet|--best-effort)
      BEST_EFFORT=1
      shift 1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift 1
      break
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -z "${BOT}" ]]; then
        BOT="$1"
      elif [[ -z "${STATE}" && -z "${BUBBLE}" ]]; then
        if [[ "$1" == "bubble" ]]; then
          BUBBLE="${2:-}"
          shift 1 || true
        else
          STATE="$1"
        fi
      elif [[ -z "${MESSAGE}" && -z "${BUBBLE}" ]]; then
        MESSAGE="$1"
      fi
      shift 1
      ;;
  esac
done

if [[ ! -f "${TOKEN_PATH}" ]]; then
  if [[ "${BEST_EFFORT}" -eq 1 ]]; then
    exit 0
  fi
  echo "ERROR: auth token not found at ${TOKEN_PATH}" >&2
  exit 1
fi

TOKEN="$(tr -d '\r\n' < "${TOKEN_PATH}")"
if [[ -z "${TOKEN}" ]]; then
  if [[ "${BEST_EFFORT}" -eq 1 ]]; then
    exit 0
  fi
  echo "ERROR: auth token is empty at ${TOKEN_PATH}" >&2
  exit 1
fi

if [[ "${CODEX_NOTIFY}" -eq 1 ]]; then
  BOT="${BOT:-codex}"
  DISPLAY_NAME="${DISPLAY_NAME:-Codex}"
  SOURCE="${SOURCE:-codex}"
  PARSED="$(python3 -c '
import json, sys
raw = sys.argv[1] if len(sys.argv) > 1 else ""
state, msg = "done", ""
try:
    obj = json.loads(raw) if raw.strip() else {}
except Exception:
    obj = {}
ev = str(obj.get("type", "")).lower()
if ev in ("agent-turn-complete", "turn-complete", "done", ""):
    state = "done"
elif "fail" in ev or "error" in ev:
    state = "failed"
else:
    state = "working"
raw_msg = obj.get("last-assistant-message") or obj.get("last_assistant_message") or obj.get("message") or ""
if isinstance(raw_msg, str):
    clean = " ".join(raw_msg.strip().split())
    msg = (clean[:80] + "...") if len(clean) > 83 else clean
print(state)
print(msg)
' "${CODEX_JSON}")"
  STATE="$(printf '%s\n' "${PARSED}" | sed -n '1p')"
  MESSAGE="$(printf '%s\n' "${PARSED}" | sed -n '2p')"
  if [[ -z "${MESSAGE}" ]]; then
    MESSAGE="Turn complete"
  fi
elif [[ "${CLAUDE_HOOK}" -eq 1 ]]; then
  BOT="${BOT:-claude-code}"
  DISPLAY_NAME="${DISPLAY_NAME:-Claude Code}"
  SOURCE="${SOURCE:-claude-code}"
  STDIN_JSON=""
  if [[ ! -t 0 ]]; then
    STDIN_JSON="$(cat || true)"
  fi
  PARSED="$(python3 -c '
import json, sys
raw = sys.argv[1] if len(sys.argv) > 1 else ""
override_state = sys.argv[2] if len(sys.argv) > 2 else ""
try:
    obj = json.loads(raw) if raw.strip() else {}
except Exception:
    obj = {}
ev = str(obj.get("hook_event_name", "")).lower()
state = override_state.strip().lower()
if not state:
    if ev in ("pretooluse", "posttooluse", "userpromptsubmit"):
        state = "working"
    elif ev in ("notification", "permissionrequest"):
        state = "waiting"
    elif ev in ("stop", "subagentstop", "sessionend"):
        state = "done"
    else:
        state = "done"
raw_msg = obj.get("message") or obj.get("title") or ""
msg = ""
if isinstance(raw_msg, str):
    clean = " ".join(raw_msg.strip().split())
    msg = (clean[:80] + "...") if len(clean) > 83 else clean
print(state)
print(msg)
' "${STDIN_JSON}" "${STATE}")"
  STATE="$(printf '%s\n' "${PARSED}" | sed -n '1p')"
  if [[ -z "${MESSAGE}" ]]; then
    MESSAGE="$(printf '%s\n' "${PARSED}" | sed -n '2p')"
  fi
fi

if [[ -z "${BOT}" ]]; then
  echo "ERROR: --bot is required" >&2
  usage >&2
  exit 2
fi

SOURCE="${SOURCE:-${BOT}}"
ENDPOINT="/event"
PAYLOAD=""

if [[ -n "${BUBBLE}" ]]; then
  ENDPOINT="/bubble"
  PAYLOAD="$(python3 -c '
import json, sys
bot, display_name, source, text, duration = sys.argv[1:6]
obj = {"bot": bot, "source": source, "text": text, "summon": True}
if display_name:
    obj["displayName"] = display_name
if duration:
    try:
        obj["durationSec"] = float(duration)
    except ValueError:
        pass
print(json.dumps(obj, ensure_ascii=False))
' "${BOT}" "${DISPLAY_NAME}" "${SOURCE}" "${BUBBLE}" "${DURATION}")"
else
  if [[ -z "${STATE}" ]]; then
    echo "ERROR: --state or --bubble is required" >&2
    usage >&2
    exit 2
  fi
  PAYLOAD="$(python3 -c '
import json, sys
bot, display_name, source, state, outcome, message = sys.argv[1:7]
obj = {"type": "agent.status", "bot": bot, "source": source, "state": state}
if display_name:
    obj["displayName"] = display_name
if outcome:
    obj["outcome"] = outcome
if message:
    obj["message"] = message
print(json.dumps(obj, ensure_ascii=False))
' "${BOT}" "${DISPLAY_NAME}" "${SOURCE}" "${STATE}" "${OUTCOME}" "${MESSAGE}")"
fi

CURL_ARGS=(
  -sS
  --connect-timeout 1
  --max-time 2
  -X POST
  -H "Content-Type: application/json"
  -H "Authorization: Bearer ${TOKEN}"
  --data "${PAYLOAD}"
  "${BASE_URL}${ENDPOINT}"
)

if [[ "${BEST_EFFORT}" -eq 1 ]]; then
  curl "${CURL_ARGS[@]}" >/dev/null 2>&1 || true
  exit 0
fi

curl "${CURL_ARGS[@]}"
echo ""
