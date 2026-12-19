#!/usr/bin/env bash
set -euo pipefail

# Lightweight notification helper for Orca Pet Stage.
# Sends lifecycle events, activities, bubbles, and cross-bot interactions to
# the local loopback daemon (127.0.0.1:19882) using Bearer auth.token.
#
# Usage:
#   notify-stage.sh --bot codex --state working [--activity coding] [--tool edit_file]
#   notify-stage.sh --bot claude-code --bubble "Ready for review" [--duration 6]
#   notify-stage.sh --handoff agent-a agent-b [kind] [summary]
#   notify-stage.sh codex done "Build finished"
#   notify-stage.sh --codex-notify ['<json-from-codex>']
#   echo '<json-from-claude>' | notify-stage.sh --claude-hook [state]
#   echo '<json>' | notify-stage.sh --antigravity-hook <PreInvocation|PostToolUse|Stop>
#   echo '<json>' | notify-stage.sh --cursor-hook [event]
#   echo '<json>' | notify-stage.sh --gemini-hook [event]
#   echo '<json>' | notify-stage.sh --dsh-hook [event]
#   echo '<json>' | notify-stage.sh --opencode-hook [event]

PORT="${ORCA_PET_STAGE_PORT:-19882}"
BASE_URL="http://127.0.0.1:${PORT}"
TOKEN_PATH="${ORCA_PET_STAGE_TOKEN_PATH:-${HOME}/.local/share/orca-pet-stage/auth.token}"

BOT=""
DISPLAY_NAME=""
SOURCE=""
STATE=""
ACTIVITY=""
TOOL_NAME=""
TOOL_COUNT=""
BIG_TASK=0
HOST_APP=""
SESSION_ID=""
TURN_ID=""
ASYNC_ASK_TS=""
MESSAGE=""
BUBBLE=""
DURATION=""
OUTCOME=""
HANDOFF_MODE=0
HANDOFF_FROM=""
HANDOFF_TO=""
HANDOFF_KIND="handoff"
HANDOFF_SUMMARY=""
HOOK_MODE=""
HOOK_EVENT=""
CODEX_JSON=""
BEST_EFFORT=0
STDOUT_JSON=""

usage() {
  cat <<'EOF'
Usage:
  notify-stage.sh --bot <id> --state <working|waiting|blocked|asking|done|failed|idle> [options]
  notify-stage.sh --bot <id> --bubble <text> [--duration <sec>] [--source <name>]
  notify-stage.sh --handoff <fromBot> <toBot> [kind] [summary]
  notify-stage.sh <bot> <working|waiting|asking|done|failed|idle|bubble> [message]
  notify-stage.sh --codex-notify ['<codex-json-arg>' | <state>]
  notify-stage.sh --claude-hook [working|waiting|asking|done|failed]
  notify-stage.sh --antigravity-hook <PreInvocation|PostToolUse|Stop>
  notify-stage.sh --cursor-hook [event]
  notify-stage.sh --gemini-hook [event]
  notify-stage.sh --dsh-hook [event]
  notify-stage.sh --opencode-hook [event]

Options:
  --bot <id>               Target pet/bot slug (e.g. codex, claude-code, my-agent)
  --display-name <name>    Optional display label for the pet
  --source <name>          Event source tag (default: bot id or hook host)
  --state <state>          working | waiting | blocked | asking | done | failed | idle
  --activity <kind>        thinking | reading | coding | running_cmd | searching | compacting | asking | proud
  --tool <name>            Optional tool name reported for the active step
  --tool-count <n>         Optional cumulative tool count in current turn
  --big-task               Mark completed task as a big task (activity=proud)
  --host-app <id>          Optional host app identifier (e.g. orca, cursor, codex)
  --session-id <id>        Optional session identifier
  --turn-id <id>           Optional turn identifier
  --async-ask-ts <epoch>   Optional Unix timestamp when waiting/asking began
  --outcome <outcome>      Optional outcome (e.g. success, failure)
  --message <text>         Optional status/bubble message
  --bubble <text>          Send a standalone bubble via POST /bubble
  --duration <sec>         Bubble or interaction duration in seconds
  --handoff <from> <to> [kind] [summary]
                           Send a cross-bot interaction via POST /interaction
  --quiet                  Exit 0 if stage daemon is offline or token is missing
  -h, --help               Show this help
EOF
}

emit_stdout_json_and_exit() {
  if [[ -n "${STDOUT_JSON}" ]]; then
    printf '%s\n' "${STDOUT_JSON}"
  fi
  exit 0
}

is_known_state() {
  case "$1" in
    working|waiting|blocked|asking|done|failed|idle)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

if [[ ! "${PORT}" =~ ^[0-9]+$ ]] || [[ "${PORT}" -lt 1 ]] || [[ "${PORT}" -gt 65535 ]]; then
  echo "ERROR: Invalid ORCA_PET_STAGE_PORT: ${PORT}" >&2
  exit 2
fi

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
    --activity)
      ACTIVITY="${2:-}"
      shift 2
      ;;
    --tool)
      TOOL_NAME="${2:-}"
      shift 2
      ;;
    --tool-count)
      TOOL_COUNT="${2:-}"
      shift 2
      ;;
    --big-task)
      BIG_TASK=1
      shift 1
      ;;
    --host-app)
      HOST_APP="${2:-}"
      shift 2
      ;;
    --session-id)
      SESSION_ID="${2:-}"
      shift 2
      ;;
    --turn-id)
      TURN_ID="${2:-}"
      shift 2
      ;;
    --async-ask-ts)
      ASYNC_ASK_TS="${2:-}"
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
    --handoff)
      if [[ $# -lt 3 ]]; then
        echo "ERROR: --handoff requires <fromBot> <toBot> [kind] [summary]" >&2
        exit 2
      fi
      HANDOFF_MODE=1
      HANDOFF_FROM="${2:-}"
      HANDOFF_TO="${3:-}"
      shift 3
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HANDOFF_KIND="${1}"
        shift 1
      fi
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HANDOFF_SUMMARY="${1}"
        shift 1
      fi
      ;;
    --codex-notify)
      HOOK_MODE="codex"
      BEST_EFFORT=1
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        if is_known_state "${1}"; then
          STATE="${1}"
        else
          CODEX_JSON="${1}"
        fi
        shift 1
      fi
      ;;
    --claude-hook)
      HOOK_MODE="claude"
      BEST_EFFORT=1
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        STATE="${1}"
        shift 1
      fi
      ;;
    --antigravity-hook)
      HOOK_MODE="antigravity"
      BEST_EFFORT=1
      STDOUT_JSON="{}"
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HOOK_EVENT="${1}"
        shift 1
      fi
      ;;
    --cursor-hook)
      HOOK_MODE="cursor"
      BEST_EFFORT=1
      STDOUT_JSON="{}"
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HOOK_EVENT="${1}"
        shift 1
      fi
      ;;
    --gemini-hook)
      HOOK_MODE="gemini"
      BEST_EFFORT=1
      STDOUT_JSON="{}"
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HOOK_EVENT="${1}"
        shift 1
      fi
      ;;
    --dsh-hook)
      HOOK_MODE="dsh"
      BEST_EFFORT=1
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HOOK_EVENT="${1}"
        shift 1
      fi
      ;;
    --opencode-hook)
      HOOK_MODE="opencode"
      BEST_EFFORT=1
      shift 1
      if [[ $# -ge 1 && "${1}" != --* ]]; then
        HOOK_EVENT="${1}"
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

# Pre-compute Cursor stdout JSON for beforeSubmitPrompt before early exits.
if [[ "${HOOK_MODE}" == "cursor" && "${HOOK_EVENT}" == "beforeSubmitPrompt" ]]; then
  STDOUT_JSON='{"continue": true}'
fi

# Always fail-open with valid host stdout JSON when token is missing or empty.
if [[ ! -f "${TOKEN_PATH}" ]]; then
  if [[ "${BEST_EFFORT}" -eq 1 ]]; then
    emit_stdout_json_and_exit
  fi
  echo "ERROR: auth token not found at ${TOKEN_PATH}" >&2
  exit 1
fi

TOKEN="$(tr -d '\r\n' < "${TOKEN_PATH}" 2>/dev/null || true)"
if [[ -z "${TOKEN}" ]]; then
  if [[ "${BEST_EFFORT}" -eq 1 ]]; then
    emit_stdout_json_and_exit
  fi
  echo "ERROR: auth token is empty at ${TOKEN_PATH}" >&2
  exit 1
fi

ENDPOINT="/event"
PAYLOAD=""

if [[ "${HANDOFF_MODE}" -eq 1 ]]; then
  ENDPOINT="/interaction"
  PAYLOAD="$(python3 - "${HANDOFF_FROM}" "${HANDOFF_TO}" "${HANDOFF_KIND}" "${HANDOFF_SUMMARY}" "${SOURCE}" "${DURATION}" <<'PY'
import json, re, sys

from_bot, to_bot, kind, summary, source, duration = sys.argv[1:7]
from_bot = from_bot.strip()
to_bot = to_bot.strip()
if not from_bot or not to_bot or from_bot == to_bot:
    print("ERROR: --handoff requires two distinct non-empty bot IDs", file=sys.stderr)
    sys.exit(2)

kind_map = {
    "handover": "handoff",
    "ask": "question",
    "answer": "reply",
    "delegate": "dispatch",
    "done": "worker_done",
}
norm_kind = (kind or "handoff").strip().lower().replace("-", "_")
norm_kind = kind_map.get(norm_kind, norm_kind)
if norm_kind not in ("handoff", "question", "reply", "dispatch", "worker_done", "collab"):
    norm_kind = "handoff"

clean_summary = re.sub(r"[\x00-\x1f\x7f]+", " ", summary)
clean_summary = " ".join(clean_summary.split())
if len(clean_summary) > 80:
    clean_summary = clean_summary[:77] + "..."

obj = {
    "fromBot": from_bot,
    "toBot": to_bot,
    "kind": norm_kind,
    "source": source.strip() or from_bot,
    "summon": True,
}
if clean_summary:
    obj["summary"] = clean_summary
if duration:
    try:
        obj["durationSec"] = float(duration)
    except ValueError:
        pass
print(json.dumps(obj, ensure_ascii=False))
PY
)"
elif [[ -n "${HOOK_MODE}" ]]; then
  HOOK_PY=""
  IFS= read -r -d '' HOOK_PY <<'PY' || true
import contextlib, fcntl, hashlib, json, os, re, select, stat, sys, tempfile, time

(
    mode,
    hook_event,
    arg_json,
    bot,
    display_name,
    source,
    override_state,
    override_activity,
    override_tool,
    override_tool_count,
    override_big_task,
    override_host_app,
    override_session_id,
    override_turn_id,
    override_async_ask_ts,
    override_outcome,
    override_message,
) = sys.argv[1:18]

BIG_TASK_THRESHOLD = 8
MAX_STDIN_BYTES = 262144
MAX_TURN_AGE_SEC = 21600
MAX_SEEN_IDS = 64
LOCK_TIMEOUT_SEC = 0.15
IGNORED_TOOLS = {"update_steps", "task_boundary", "notify_user", "manage_task"}

DEFAULTS = {
    "claude": ("claude-code", "Claude Code", "claude-code", "claude-code"),
    "codex": ("codex", "Codex", "codex", "codex"),
    "antigravity": ("antigravity", "Antigravity", "antigravity", "antigravity"),
    "cursor": ("cursor", "Cursor", "cursor", "cursor"),
    "gemini": ("gemini-cli", "Gemini CLI", "gemini-cli", "gemini-cli"),
    "dsh": ("deepseek-harness", "DeepSeek Harness", "deepseek-harness", "deepseek-harness"),
    "opencode": ("opencode", "OpenCode", "opencode", "opencode"),
}

def_bot, def_name, def_source, def_host = DEFAULTS.get(mode, (mode, mode, mode, mode))
bot = bot.strip() or def_bot
display_name = display_name.strip() or def_name
source = source.strip() or def_source
host_app = override_host_app.strip() or def_host

def read_stdin_bounded():
    try:
        fd = sys.stdin.fileno()
    except Exception:
        return ""
    if os.isatty(fd):
        return ""
    chunks = []
    total = 0
    deadline = time.monotonic() + 0.55
    while total < MAX_STDIN_BYTES:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        wait = min(remaining, 0.12 if chunks else 0.35)
        try:
            ready, _, _ = select.select([fd], [], [], wait)
        except Exception:
            break
        if not ready:
            break
        try:
            data = os.read(fd, min(16384, MAX_STDIN_BYTES - total))
        except Exception:
            break
        if not data:
            break
        chunks.append(data)
        total += len(data)
    return b"".join(chunks).decode("utf-8", errors="replace")

def sanitize_text(val, limit=80):
    if not isinstance(val, str):
        return ""
    clean = re.sub(r"[\x00-\x1f\x7f]+", " ", val)
    clean = " ".join(clean.split())
    if len(clean) > limit:
        return clean[: limit - 3] + "..."
    return clean

def pick_first_str(obj, keys):
    for k in keys:
        v = obj.get(k)
        if isinstance(v, str) and v.strip():
            return v.strip()
    return ""

def map_tool_activity(tool):
    if not tool:
        return "thinking"
    t = tool.strip().lower()
    norm = re.sub(r"[\s\-:.\/]+", "_", t)
    tokens = [tok for tok in norm.split("_") if tok]
    token_set = set(tokens)

    # Asking / interactive approval tools take highest priority.
    if (
        "askuserquestion" in norm
        or "ask_question" in norm
        or "ask_user" in norm
        or "request_user_input" in norm
        or "elicitation" in norm
        or "permission" in norm
        or "approval" in norm
        or "confirm_action" in norm
    ):
        return "asking"

    # Compaction.
    if "compact" in norm or "compress" in norm:
        return "compacting"

    # Web search / browsing (keep distinct from local grep/glob/code search).
    if (
        "web_search" in norm
        or "websearch" in norm
        or "search_web" in norm
        or "web_fetch" in norm
        or "webfetch" in norm
        or "read_url" in norm
        or "open_url" in norm
        or "browser" in norm
        or "browse" in norm
        or norm in ("fetch", "curl", "http_get", "http_request")
        or ("web" in token_set and ("search" in token_set or "fetch" in token_set))
    ):
        return "searching"

    # Code / file modification.
    if (
        "apply_patch" in norm
        or "str_replace" in norm
        or "multiedit" in norm
        or "multi_edit" in norm
        or "notebookedit" in norm
        or "notebook_edit" in norm
        or "write_file" in norm
        or "write_to_file" in norm
        or "edit_file" in norm
        or "replace_file" in norm
        or "multi_replace" in norm
        or "create_file" in norm
        or "delete_file" in norm
        or "remove_file" in norm
        or token_set & {"edit", "write", "writing", "patch", "replace", "draw", "drawing", "insert"}
    ):
        return "coding"

    # Shell / command execution.
    if (
        "run_command" in norm
        or "run_shell" in norm
        or "send_command_input" in norm
        or "command_status" in norm
        or token_set & {"bash", "shell", "exec", "command", "terminal", "powershell", "zsh", "sh", "script"}
    ):
        return "running_cmd"

    # Local reading / code search.
    if (
        "read_file" in norm
        or "view_file" in norm
        or "list_dir" in norm
        or "find_by_name" in norm
        or "grep_search" in norm
        or "search_files" in norm
        or "file_search" in norm
        or "code_search" in norm
        or token_set & {"read", "reading", "view", "grep", "ripgrep", "glob", "find", "ls", "list", "inspect", "cat", "head", "tail", "diff", "outline", "stat"}
    ):
        return "reading"

    # Delegation / planning / reasoning.
    if token_set & {"task", "agent", "subagent", "delegate", "plan", "think", "thinking", "reason", "reasoning", "todo", "todowrite"}:
        return "thinking"

    return "thinking"

def get_turns_dir():
    env_dir = os.environ.get("ORCA_PET_STAGE_TURNS_DIR", "").strip()
    if env_dir:
        base = env_dir
    else:
        tmpdir = os.environ.get("TMPDIR", "").strip().rstrip("/")
        if tmpdir:
            base = os.path.join(tmpdir, f"orca-pet-stage-turns-{os.getuid()}")
        else:
            base = os.path.join(os.path.expanduser("~"), ".local", "share", "orca-pet-stage", "turns")
    try:
        if os.path.islink(base):
            return None
        os.makedirs(base, mode=0o700, exist_ok=True)
        st = os.lstat(base)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
            return None
        os.chmod(base, 0o700)
        # Opportunistically prune expired turn & lock files.
        cutoff = time.time() - MAX_TURN_AGE_SEC
        try:
            for name in os.listdir(base):
                fp = os.path.join(base, name)
                try:
                    fst = os.lstat(fp)
                    if stat.S_ISREG(fst.st_mode) and fst.st_uid == os.getuid() and fst.st_mtime < cutoff:
                        os.unlink(fp)
                except OSError:
                    pass
        except OSError:
            pass
        return base
    except Exception:
        return None

@contextlib.contextmanager
def turn_file_lock(path):
    if not path:
        yield False
        return
    lock_path = path + ".lock"
    fd = None
    locked = False
    try:
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
        deadline = time.monotonic() + LOCK_TIMEOUT_SEC
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = True
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.01)
    except Exception:
        pass
    try:
        yield locked
    finally:
        if fd is not None:
            if locked:
                try:
                    fcntl.flock(fd, fcntl.LOCK_UN)
                except Exception:
                    pass
            try:
                os.close(fd)
            except Exception:
                pass

def turn_file_path(turns_dir, host_key, sess_key):
    digest = hashlib.sha256(f"{host_key}\0{sess_key}".encode("utf-8", errors="replace")).hexdigest()[:32]
    return os.path.join(turns_dir, f"{digest}.json")

def load_turn_state(path):
    if not path:
        return {"count": 0, "seen_ids": [], "turn_id": "", "updated_at": 0.0}
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 4096 or st.st_uid != os.getuid():
            return {"count": 0, "seen_ids": [], "turn_id": "", "updated_at": 0.0}
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return {"count": 0, "seen_ids": [], "turn_id": "", "updated_at": 0.0}
        updated = float(data.get("updated_at", 0.0))
        if time.time() - updated > MAX_TURN_AGE_SEC:
            return {"count": 0, "seen_ids": [], "turn_id": "", "updated_at": 0.0}
        count = int(data.get("count", 0))
        if count < 0:
            count = 0
        seen = data.get("seen_ids", [])
        if not isinstance(seen, list):
            seen = []
        seen = [str(x) for x in seen[-MAX_SEEN_IDS:]]
        tid = str(data.get("turn_id", ""))
        return {"count": count, "seen_ids": seen, "turn_id": tid, "updated_at": updated}
    except Exception:
        return {"count": 0, "seen_ids": [], "turn_id": "", "updated_at": 0.0}

def save_turn_state(path, state_obj):
    if not path:
        return
    parent = os.path.dirname(path)
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".turn-", suffix=".tmp", dir=parent)
        try:
            os.fchmod(fd, 0o600)
        except Exception:
            pass
        payload = json.dumps({
            "count": int(state_obj.get("count", 0)),
            "seen_ids": list(state_obj.get("seen_ids", []))[-MAX_SEEN_IDS:],
            "turn_id": str(state_obj.get("turn_id", "")),
            "updated_at": time.time(),
        }).encode("utf-8")
        with os.fdopen(fd, "wb") as f:
            f.write(payload)
        os.replace(tmp_path, path)
    except Exception:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except Exception:
                pass

def reset_turn_state(path):
    if not path:
        return
    try:
        if not os.path.islink(path):
            os.unlink(path)
    except FileNotFoundError:
        pass
    except Exception:
        pass

raw = arg_json if arg_json else read_stdin_bounded()
try:
    obj = json.loads(raw) if raw and raw.strip() else {}
except Exception:
    obj = {}
if not isinstance(obj, dict):
    obj = {}

# OpenCode may wrap event data under {"event": {...}} or {"properties": {...}}.
nested_event = obj.get("event") if isinstance(obj.get("event"), dict) else {}
if isinstance(obj.get("properties"), dict):
    props = obj["properties"]
elif isinstance(nested_event.get("properties"), dict):
    props = nested_event["properties"]
else:
    props = {}

ev_raw = (
    hook_event
    or pick_first_str(obj, ("hook_event_name", "hookEventName", "event_name", "eventName", "type", "event"))
    or pick_first_str(nested_event, ("type", "name", "event"))
)
ev = ev_raw.strip().lower().replace("-", "_")

tool_call_obj = None
if isinstance(obj.get("toolCall"), dict):
    tool_call_obj = obj["toolCall"]
elif isinstance(obj.get("tool_call"), dict):
    tool_call_obj = obj["tool_call"]

tool = (
    override_tool.strip()
    or pick_first_str(obj, ("tool_name", "toolName", "tool"))
    or pick_first_str(props, ("tool_name", "toolName", "tool"))
)
if not tool and tool_call_obj is not None:
    tool = pick_first_str(tool_call_obj, ("name", "tool_name", "toolName", "tool"))

tool_norm = re.sub(r"[\s\-:.\/]+", "_", tool.strip().lower()) if tool else ""
is_noise_tool = tool_norm in IGNORED_TOOLS

# Normalize event classification sets before checking call_id allowlist.
start_events = {
    "sessionstart", "session_start", "session.created",
    "userpromptsubmit", "user_prompt_submit",
    "beforeagent", "before_agent",
    "beforesubmitprompt", "before_submit_prompt",
    "preinvocation", "pre_invocation",
}
pre_tool_events = {
    "pretooluse", "pre_tool_use",
    "beforetool", "before_tool",
    "tool.execute.before",
    "beforeshellexecution", "before_shell_execution",
    "beforereadfile", "before_read_file",
    "beforemcpexecution", "before_mcp_execution",
}
post_tool_events = {
    "posttooluse", "post_tool_use",
    "aftertool", "after_tool",
    "tool.execute.after",
    "aftershellexecution", "after_shell_execution",
    "afterfileedit", "after_file_edit", "file.edited",
    "aftermcpexecution", "after_mcp_execution",
}
post_tool_fail_events = {"posttoolusefailure", "post_tool_use_failure"}
compact_events = {"precompact", "pre_compact", "precompress", "pre_compress", "session.compacted"}
asking_events = {
    "permissionrequest", "permission_request",
    "elicitation",
    "permission.asked", "permission.updated", "question.asked",
}
notif_events = {"notification"}
fail_stop_events = {"stopfailure", "stop_failure", "interrupt", "session.error"}
stop_events = {
    "stop", "afteragent", "after_agent", "sessionend", "session_end",
    "session.idle", "agent_turn_complete", "turn_complete", "done",
    "subagentstop", "subagent_stop",
}

call_id = (
    pick_first_str(obj, ("tool_use_id", "toolUseId", "call_id", "callId", "tool_call_id", "toolCallId", "id"))
    or pick_first_str(props, ("tool_use_id", "toolUseId", "callID", "call_id"))
)
if not call_id and tool_call_obj is not None:
    call_id = pick_first_str(tool_call_obj, ("id", "callId", "call_id", "tool_use_id", "toolUseId"))
# Reuse exact tool event sets as allowlist so generic session/event IDs are never used as call IDs.
if ev not in (pre_tool_events | post_tool_events | post_tool_fail_events):
    call_id = ""

session_id = (
    override_session_id.strip()
    or pick_first_str(obj, ("session_id", "sessionId", "conversation_id", "conversationId", "thread_id", "threadId"))
    or pick_first_str(props, ("sessionID", "session_id", "sessionId"))
    or "default"
)
turn_id = (
    override_turn_id.strip()
    or pick_first_str(obj, ("turn_id", "turnId", "invocation_id", "invocationId"))
    or pick_first_str(props, ("turnID", "turn_id"))
)

raw_inv_num = obj.get("invocationNum") if "invocationNum" in obj else obj.get("invocation_num")
invocation_num = None
if raw_inv_num is not None and not isinstance(raw_inv_num, bool):
    try:
        invocation_num = int(raw_inv_num)
    except (ValueError, TypeError):
        invocation_num = None

notif_type = pick_first_str(obj, ("notification_type", "notificationType", "kind")).lower()
status_raw = pick_first_str(
    obj,
    ("terminationReason", "termination_reason", "status", "outcome", "stop_reason", "stopReason", "reason"),
).lower()
if not status_raw and isinstance(props.get("status"), dict):
    status_raw = pick_first_str(props["status"], ("type", "state")).lower()
elif not status_raw and isinstance(props.get("status"), str):
    status_raw = props["status"].strip().lower()

cancel_words = {"cancel", "cancelled", "canceled", "user_cancel", "user_canceled", "user_cancelled"}
failure_words = {"error", "failed", "failure", "abort", "aborted", "interrupt", "interrupted", "stop_failure", "denied"}
is_cancel_outcome = (
    status_raw in cancel_words
    or status_raw.endswith("_user_canceled")
    or status_raw.endswith("_user_cancelled")
    or status_raw.endswith("_canceled")
    or status_raw.endswith("_cancelled")
    or override_outcome.strip().lower() in cancel_words
)
is_failure_outcome = (
    status_raw in failure_words
    or status_raw.endswith("_error")
    or status_raw.endswith("_failed")
    or status_raw.endswith("_failure")
    or override_outcome.strip().lower() in failure_words
    or bool(obj.get("is_error"))
    or bool(obj.get("error"))
)

raw_msg = (
    override_message
    or obj.get("last-assistant-message")
    or obj.get("last_assistant_message")
    or obj.get("message")
    or obj.get("title")
    or props.get("message")
    or ""
)
msg = sanitize_text(raw_msg, limit=80)

turns_dir = get_turns_dir()
tpath = turn_file_path(turns_dir, host_app, session_id) if turns_dir else None

state = override_state.strip().lower()
activity = override_activity.strip().lower()
outcome = override_outcome.strip().lower()
big_task = override_big_task == "1"
tool_count = None
async_ask_ts = None

if override_tool_count.strip():
    try:
        tool_count = int(override_tool_count.strip())
    except ValueError:
        tool_count = None

if override_async_ask_ts.strip():
    try:
        async_ask_ts = float(override_async_ask_ts.strip())
    except ValueError:
        async_ask_ts = None

with turn_file_lock(tpath):
    tstate = load_turn_state(tpath)

    if ev in start_events:
        is_continuation_invocation = ev in ("preinvocation", "pre_invocation") and invocation_num is not None and invocation_num > 0
        same_active_turn = bool(turn_id and tstate.get("turn_id") == turn_id and tstate.get("count", 0) > 0)
        if not is_continuation_invocation and not same_active_turn:
            reset_turn_state(tpath)
            tstate = {"count": 0, "seen_ids": [], "turn_id": turn_id, "updated_at": time.time()}
            if turn_id:
                save_turn_state(tpath, tstate)
        state = state or "working"
        activity = activity or "thinking"
        if tool_count is None:
            tool_count = tstate["count"] if is_continuation_invocation else 0

    elif ev in compact_events:
        state = state or "working"
        activity = activity or "compacting"

    elif ev in asking_events:
        state = state or "waiting"
        activity = activity or "asking"
        if async_ask_ts is None:
            raw_ts = obj.get("async_ask_ts") or obj.get("asyncAskTs") or obj.get("timestamp")
            try:
                async_ask_ts = float(raw_ts) if raw_ts is not None else time.time()
            except Exception:
                async_ask_ts = time.time()

    elif ev in notif_events:
        if notif_type in ("auth_success", "info"):
            state = state or "working"
            activity = activity or "thinking"
        else:
            state = state or "waiting"
            activity = activity or "asking"
            if async_ask_ts is None:
                async_ask_ts = time.time()

    elif ev in pre_tool_events:
        mapped = map_tool_activity(tool)
        if ev == "beforeshellexecution" or ev == "before_shell_execution":
            mapped = "running_cmd"
        elif ev == "beforereadfile" or ev == "before_read_file":
            mapped = "reading"
        if mapped == "asking":
            state = state or "waiting"
            activity = activity or "asking"
            if async_ask_ts is None:
                async_ask_ts = time.time()
        else:
            state = state or "working"
            activity = activity or mapped
        if not is_noise_tool and call_id and call_id not in tstate["seen_ids"]:
            tstate["count"] += 1
            tstate["seen_ids"].append(call_id)
            if turn_id:
                tstate["turn_id"] = turn_id
            save_turn_state(tpath, tstate)
        if tool_count is None and tstate["count"] > 0:
            tool_count = tstate["count"]

    elif ev in post_tool_events or ev in post_tool_fail_events:
        mapped = map_tool_activity(tool)
        if ev in ("aftershellexecution", "after_shell_execution"):
            mapped = "running_cmd"
        elif ev in ("afterfileedit", "after_file_edit", "file.edited"):
            mapped = "coding"
        # After an asking tool completes, NEVER re-emit asking (avoids stuck amber state & duplicate sound).
        if mapped == "asking":
            mapped = "thinking"
        state = state or "working"
        activity = activity or mapped
        if not is_noise_tool and (not call_id or call_id not in tstate["seen_ids"]):
            tstate["count"] += 1
            if call_id:
                tstate["seen_ids"].append(call_id)
            if turn_id:
                tstate["turn_id"] = turn_id
            save_turn_state(tpath, tstate)
        if tool_count is None and tstate["count"] > 0:
            tool_count = tstate["count"]

    elif ev in fail_stop_events:
        reset_turn_state(tpath)
        state = state or "failed"
        outcome = outcome or "failure"

    elif ev == "session.status":
        if status_raw in ("retry", "busy", "running", "working"):
            state = state or "working"
            activity = activity or "thinking"
        elif status_raw == "idle":
            final_count = tool_count if tool_count is not None else tstate["count"]
            reset_turn_state(tpath)
            state = state or "done"
            if final_count > 0:
                tool_count = final_count
            if final_count >= BIG_TASK_THRESHOLD:
                big_task = True
                activity = activity or "proud"
        else:
            state = state or "working"
            activity = activity or "thinking"

    elif ev in stop_events or (mode == "codex" and not ev) or (not ev and state == "done"):
        is_subagent = ev in ("subagentstop", "subagent_stop")
        if is_cancel_outcome:
            if not is_subagent:
                reset_turn_state(tpath)
            state = state or "idle"
            outcome = outcome or "cancellation"
        elif is_failure_outcome or state == "failed":
            if not is_subagent:
                reset_turn_state(tpath)
            state = state or "failed"
            outcome = outcome or "failure"
        else:
            final_count = tool_count if tool_count is not None else (0 if is_subagent else tstate["count"])
            if not is_subagent:
                reset_turn_state(tpath)
            state = state or "done"
            outcome = outcome or "success"
            if final_count > 0:
                tool_count = final_count
            if not is_subagent and (big_task or final_count >= BIG_TASK_THRESHOLD):
                big_task = True
                activity = activity or "proud"
            if mode == "codex" and not msg:
                msg = "Turn complete"

    elif "fail" in ev or "error" in ev:
        reset_turn_state(tpath)
        state = state or "failed"
        outcome = outcome or "failure"

    else:
        state = state or "working"
        if not activity and tool:
            mapped = map_tool_activity(tool)
            activity = "thinking" if mapped == "asking" else mapped

if state == "asking" and not activity:
    activity = "asking"
if activity == "asking" and async_ask_ts is None:
    async_ask_ts = time.time()

payload = {
    "type": "agent.status",
    "bot": bot,
    "displayName": display_name,
    "source": source,
    "state": state,
    "host_app": host_app,
}
if activity:
    payload["activity"] = activity
if tool:
    payload["tool"] = tool
if tool_count is not None:
    payload["tool_count"] = tool_count
if big_task:
    payload["big_task"] = True
if async_ask_ts is not None:
    payload["async_ask_ts"] = async_ask_ts
if session_id and session_id != "default":
    payload["session_id"] = session_id
if turn_id:
    payload["turn_id"] = turn_id
if outcome:
    payload["outcome"] = outcome
if msg:
    payload["message"] = msg

stdout_json = ""
if mode in ("antigravity", "gemini"):
    stdout_json = "{}"
elif mode == "cursor":
    stdout_json = '{"continue": true}' if ev.replace("_", "") == "beforesubmitprompt" else "{}"

print(stdout_json)
print(json.dumps(payload, ensure_ascii=False))
PY
  set +e
  HOOK_OUT="$(python3 -c "${HOOK_PY}" \
    "${HOOK_MODE}" \
    "${HOOK_EVENT}" \
    "${CODEX_JSON}" \
    "${BOT}" \
    "${DISPLAY_NAME}" \
    "${SOURCE}" \
    "${STATE}" \
    "${ACTIVITY}" \
    "${TOOL_NAME}" \
    "${TOOL_COUNT}" \
    "${BIG_TASK}" \
    "${HOST_APP}" \
    "${SESSION_ID}" \
    "${TURN_ID}" \
    "${ASYNC_ASK_TS}" \
    "${OUTCOME}" \
    "${MESSAGE}")"
  HOOK_RC=$?
  set -e
  if [[ "${HOOK_RC}" -ne 0 || -z "${HOOK_OUT}" ]]; then
    if [[ "${BEST_EFFORT}" -eq 1 ]]; then
      emit_stdout_json_and_exit
    fi
    echo "ERROR: failed to build hook payload" >&2
    exit 1
  fi
  STDOUT_JSON="$(printf '%s\n' "${HOOK_OUT}" | sed -n '1p')"
  PAYLOAD="$(printf '%s\n' "${HOOK_OUT}" | sed -n '2,$p')"
  if [[ -z "${PAYLOAD}" ]]; then
    if [[ "${BEST_EFFORT}" -eq 1 ]]; then
      emit_stdout_json_and_exit
    fi
    echo "ERROR: failed to build hook payload" >&2
    exit 1
  fi
else
  if [[ -z "${BOT}" ]]; then
    echo "ERROR: --bot is required" >&2
    usage >&2
    exit 2
  fi
  SOURCE="${SOURCE:-${BOT}}"
  if [[ -n "${BUBBLE}" ]]; then
    ENDPOINT="/bubble"
    PAYLOAD="$(python3 - "${BOT}" "${DISPLAY_NAME}" "${SOURCE}" "${BUBBLE}" "${DURATION}" <<'PY'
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
PY
)"
  else
    if [[ -z "${STATE}" ]]; then
      echo "ERROR: --state or --bubble is required" >&2
      usage >&2
      exit 2
    fi
    PAYLOAD="$(python3 - \
      "${BOT}" \
      "${DISPLAY_NAME}" \
      "${SOURCE}" \
      "${STATE}" \
      "${OUTCOME}" \
      "${MESSAGE}" \
      "${ACTIVITY}" \
      "${TOOL_NAME}" \
      "${TOOL_COUNT}" \
      "${BIG_TASK}" \
      "${HOST_APP}" \
      "${SESSION_ID}" \
      "${TURN_ID}" \
      "${ASYNC_ASK_TS}" <<'PY'
import json, sys, time
(
    bot,
    display_name,
    source,
    state,
    outcome,
    message,
    activity,
    tool,
    tool_count,
    big_task,
    host_app,
    session_id,
    turn_id,
    async_ask_ts,
) = sys.argv[1:15]
obj = {"type": "agent.status", "bot": bot, "source": source, "state": state}
if display_name:
    obj["displayName"] = display_name
if outcome:
    obj["outcome"] = outcome
if message:
    obj["message"] = message
if activity:
    obj["activity"] = activity
elif state.strip().lower() == "asking":
    obj["activity"] = "asking"
if tool:
    obj["tool"] = tool
if tool_count:
    try:
        obj["tool_count"] = int(tool_count)
    except ValueError:
        pass
if big_task == "1":
    obj["big_task"] = True
    obj.setdefault("activity", "proud")
if host_app:
    obj["host_app"] = host_app
if session_id:
    obj["session_id"] = session_id
if turn_id:
    obj["turn_id"] = turn_id
if async_ask_ts:
    try:
        obj["async_ask_ts"] = float(async_ask_ts)
    except ValueError:
        pass
elif obj.get("activity") == "asking":
    obj["async_ask_ts"] = time.time()
print(json.dumps(obj, ensure_ascii=False))
PY
)"
  fi
fi

# Pass both Authorization header (fd) and JSON payload (stdin) so neither token nor message leaks in argv.
CURL_ARGS=(
  -sS
  --connect-timeout 0.5
  --max-time 1.2
  -X POST
  -H "Content-Type: application/json"
  --data-binary @-
  "${BASE_URL}${ENDPOINT}"
)

if [[ "${BEST_EFFORT}" -eq 1 ]]; then
  printf '%s' "${PAYLOAD}" | curl "${CURL_ARGS[@]}" -H @<(printf 'Authorization: Bearer %s\n' "${TOKEN}") >/dev/null 2>&1 || true
  emit_stdout_json_and_exit
fi

printf '%s' "${PAYLOAD}" | curl "${CURL_ARGS[@]}" -H @<(printf 'Authorization: Bearer %s\n' "${TOKEN}")
echo ""
