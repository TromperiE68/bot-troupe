#!/usr/bin/env bash
set -euo pipefail

# Fully offline, zero-side-effect tests for notify-stage.sh and integrate-tools.py.
# Uses a temporary fake HOME/TMPDIR and a local ephemeral mock HTTP server.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOTIFY_SCRIPT="${SCRIPT_DIR}/notify-stage.sh"
INTEGRATE_SCRIPT="${SCRIPT_DIR}/integrate-tools.py"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/orca-pet-stage-test.XXXXXX")"
MOCK_PID=""

cleanup() {
  if [[ -n "${MOCK_PID}" ]]; then
    kill "${MOCK_PID}" >/dev/null 2>&1 || true
    wait "${MOCK_PID}" >/dev/null 2>&1 || true
  fi
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

FAKE_HOME="${WORK_DIR}/home"
FAKE_TMP="${WORK_DIR}/tmp"
TURNS_DIR="${WORK_DIR}/turns"
TOKEN_FILE="${FAKE_HOME}/.local/share/orca-pet-stage/auth.token"
REQUEST_LOG="${WORK_DIR}/requests.jsonl"
PORT_FILE="${WORK_DIR}/mock.port"
EXPECTED_TOKEN="test-token-0123456789abcdef"

mkdir -p "$(dirname "${TOKEN_FILE}")" "${FAKE_TMP}"
chmod 700 "${WORK_DIR}" "${FAKE_HOME}" "${FAKE_TMP}"
printf '%s\n' "${EXPECTED_TOKEN}" > "${TOKEN_FILE}"
chmod 600 "${TOKEN_FILE}"
: > "${REQUEST_LOG}"

# Start local mock HTTP server on an ephemeral loopback port.
python3 - "${PORT_FILE}" "${REQUEST_LOG}" <<'PY' &
import http.server, json, os, sys

port_file, log_file = sys.argv[1:3]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else ""
        try:
            body = json.loads(raw) if raw.strip() else {}
        except Exception:
            body = {"_raw": raw}
        entry = {
            "method": "POST",
            "path": self.path,
            "auth": self.headers.get("Authorization", ""),
            "content_type": self.headers.get("Content-Type", ""),
            "body": body,
        }
        with open(log_file, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry, ensure_ascii=False) + "\n")
        resp = b'{"ok":true,"interaction_id":"mock-1"}\n'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)

    def log_message(self, format, *args):
        return

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port = server.server_address[1]
tmp_port = port_file + ".tmp"
with open(tmp_port, "w", encoding="utf-8") as fh:
    fh.write(str(port))
os.replace(tmp_port, port_file)
server.serve_forever()
PY
MOCK_PID=$!

for _ in $(seq 1 50); do
  if [[ -s "${PORT_FILE}" ]]; then
    break
  fi
  sleep 0.05
done
if [[ ! -s "${PORT_FILE}" ]]; then
  echo "ERROR: mock server failed to start" >&2
  exit 1
fi
MOCK_PORT="$(cat "${PORT_FILE}")"

export HOME="${FAKE_HOME}"
export TMPDIR="${FAKE_TMP}"
export ORCA_PET_STAGE_PORT="${MOCK_PORT}"
export ORCA_PET_STAGE_TOKEN_PATH="${TOKEN_FILE}"
export ORCA_PET_STAGE_TURNS_DIR="${TURNS_DIR}"

echo "==> [1/4] Testing notify-stage.sh generic CLI, --bubble, --handoff, and fail-open guards"

# Generic CLI with new v0.4.0 flags
"${NOTIFY_SCRIPT}" \
  --bot agent-alpha \
  --display-name "Agent Alpha" \
  --state working \
  --activity coding \
  --tool edit_file \
  --tool-count 3 \
  --host-app orca \
  --message "Patching module" >/dev/null

# --big-task completion
"${NOTIFY_SCRIPT}" --bot agent-alpha --state "done" --big-task --message "Shipped" >/dev/null

# Legacy positional CLI + --bubble
"${NOTIFY_SCRIPT}" agent-beta "done" "All green" >/dev/null
"${NOTIFY_SCRIPT}" --bot agent-beta --bubble "Ping" --duration 5 >/dev/null

# --handoff with newlines and >80 char summary
LONG_SUMMARY=$'Pass baseline\nwith extra context and a very long explanation that should be truncated cleanly past eighty characters total'
"${NOTIFY_SCRIPT}" --handoff agent-alpha agent-beta handoff "${LONG_SUMMARY}" >/dev/null

# Missing token checks
set +e
ORCA_PET_STAGE_TOKEN_PATH="${WORK_DIR}/missing.token" "${NOTIFY_SCRIPT}" --bot agent-alpha --state working >/dev/null 2>&1
MISSING_RC=$?
set -e
if [[ "${MISSING_RC}" -eq 0 ]]; then
  echo "ERROR: expected non-zero exit when token missing without --quiet" >&2
  exit 1
fi
ORCA_PET_STAGE_TOKEN_PATH="${WORK_DIR}/missing.token" "${NOTIFY_SCRIPT}" --bot agent-alpha --state working --quiet

AG_MISSING_OUT="$(ORCA_PET_STAGE_TOKEN_PATH="${WORK_DIR}/missing.token" "${NOTIFY_SCRIPT}" --antigravity-hook Stop)"
if [[ "${AG_MISSING_OUT}" != "{}" ]]; then
  echo "ERROR: antigravity hook with missing token must print {}, got: ${AG_MISSING_OUT}" >&2
  exit 1
fi

echo "==> [2/4] Testing hook modes (claude, codex, antigravity, cursor, gemini, dsh, opencode)"

# Claude: tool activity mappings + asking + 8-tool proud + dedupe + StopFailure reset
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"Edit","tool_use_id":"u1"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"Bash","tool_use_id":"u2"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"Read","tool_use_id":"u3"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"WebSearch","tool_use_id":"u4"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreCompact","session_id":"c1"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PermissionRequest","session_id":"c1","message":"Approve command"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"Notification","session_id":"c1","notification_type":"elicitation_dialog","message":"Choose option"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"AskUserQuestion"}' | "${NOTIFY_SCRIPT}" --claude-hook

# 4 paired PreToolUse+PostToolUse with same tool_use_id -> count must be 4 (NOT 8)
printf '%s' '{"hook_event_name":"UserPromptSubmit","session_id":"c4"}' | "${NOTIFY_SCRIPT}" --claude-hook
for i in 1 2 3 4; do
  printf '{"hook_event_name":"PreToolUse","session_id":"c4","tool_name":"Read","tool_use_id":"p%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
  printf '{"hook_event_name":"PostToolUse","session_id":"c4","tool_name":"Read","tool_use_id":"p%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
done
printf '%s' '{"hook_event_name":"Stop","session_id":"c4"}' | "${NOTIFY_SCRIPT}" --claude-hook

# 8 paired PreToolUse+PostToolUse -> Stop MUST emit big_task=true and activity=proud, then reset!
printf '%s' '{"hook_event_name":"UserPromptSubmit","session_id":"c8"}' | "${NOTIFY_SCRIPT}" --claude-hook
for i in 1 2 3 4 5 6 7 8; do
  printf '{"hook_event_name":"PreToolUse","session_id":"c8","tool_name":"Edit","tool_use_id":"t%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
  printf '{"hook_event_name":"PostToolUse","session_id":"c8","tool_name":"Edit","tool_use_id":"t%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
done
printf '%s' '{"hook_event_name":"Stop","session_id":"c8"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"Stop","session_id":"c8"}' | "${NOTIFY_SCRIPT}" --claude-hook

# StopFailure must reset counter without proud
for i in 1 2 3 4 5 6 7 8; do
  printf '{"hook_event_name":"PostToolUse","session_id":"cf","tool_name":"Bash","tool_use_id":"f%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
done
printf '%s' '{"hook_event_name":"StopFailure","session_id":"cf"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"Stop","session_id":"cf"}' | "${NOTIFY_SCRIPT}" --claude-hook

# Codex: legacy arg mode + stdin hook mode + asking + Interrupt
"${NOTIFY_SCRIPT}" --codex-notify '{"type":"agent-turn-complete","last-assistant-message":"Codex turn done"}'
printf '%s' '{"hook_event_name":"UserPromptSubmit","session_id":"x1"}' | "${NOTIFY_SCRIPT}" --codex-notify
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"x1","tool_name":"apply_patch","call_id":"k0"}' | "${NOTIFY_SCRIPT}" --codex-notify
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"x1","tool_name":"request_user_input_async","call_id":"ka"}' | "${NOTIFY_SCRIPT}" --codex-notify
for i in 1 2 3 4 5 6 7 8; do
  printf '{"hook_event_name":"PostToolUse","session_id":"x8","tool_name":"shell","call_id":"xc%s"}' "${i}" | "${NOTIFY_SCRIPT}" --codex-notify
done
printf '%s' '{"hook_event_name":"Stop","session_id":"x8"}' | "${NOTIFY_SCRIPT}" --codex-notify
printf '%s' '{"hook_event_name":"Interrupt","session_id":"x9"}' | "${NOTIFY_SCRIPT}" --codex-notify

# Antigravity: stdout MUST strictly be "{}" on every event, including camelCase toolCall/invocationNum/terminationReason and unclosed pipe!
for ev_payload in \
  'PreInvocation:{"session_id":"a1"}' \
  'PostToolUse:{"session_id":"a1","tool_name":"run_command"}' \
  'Stop:{"session_id":"a1"}'; do
  ev_name="${ev_payload%%:*}"
  ev_json="${ev_payload#*:}"
  out="$(printf '%s' "${ev_json}" | "${NOTIFY_SCRIPT}" --antigravity-hook "${ev_name}")"
  if [[ "${out}" != "{}" ]]; then
    echo "ERROR: antigravity ${ev_name} must output {}, got: ${out}" >&2
    exit 1
  fi
done

# Antigravity real camelCase multi-step reasoning: invocationNum > 0 must NOT reset counter, noise tools ignored, 8 real tools -> proud!
printf '%s' '{"conversationId":"ag-camel","invocationNum":0}' | "${NOTIFY_SCRIPT}" --antigravity-hook PreInvocation >/dev/null
printf '%s' '{"conversationId":"ag-camel","toolCall":{"name":"update_steps","id":"noise1"}}' | "${NOTIFY_SCRIPT}" --antigravity-hook PostToolUse >/dev/null
for i in 1 2 3 4; do
  printf '{"conversationId":"ag-camel","toolCall":{"name":"edit_file","id":"ag-%s"}}' "${i}" | "${NOTIFY_SCRIPT}" --antigravity-hook PostToolUse >/dev/null
done
printf '%s' '{"conversationId":"ag-camel","invocationNum":1}' | "${NOTIFY_SCRIPT}" --antigravity-hook PreInvocation >/dev/null
printf '%s' '{"conversationId":"ag-camel","toolCall":{"name":"manage_task","id":"noise2"}}' | "${NOTIFY_SCRIPT}" --antigravity-hook PostToolUse >/dev/null
for i in 5 6 7 8; do
  printf '{"conversationId":"ag-camel","toolCall":{"name":"run_command","id":"ag-%s"}}' "${i}" | "${NOTIFY_SCRIPT}" --antigravity-hook PostToolUse >/dev/null
done
printf '%s' '{"conversationId":"ag-camel","invocationNum":2}' | "${NOTIFY_SCRIPT}" --antigravity-hook PreInvocation >/dev/null
printf '%s' '{"conversationId":"ag-camel","terminationReason":"STOP_END_TURN"}' | "${NOTIFY_SCRIPT}" --antigravity-hook Stop >/dev/null

# Antigravity USER_CANCELED & ERROR terminationReason must NOT emit done/success
printf '%s' '{"conversationId":"ag-cancel","terminationReason":"TERMINATION_REASON_USER_CANCELED"}' | "${NOTIFY_SCRIPT}" --antigravity-hook Stop >/dev/null
printf '%s' '{"conversationId":"ag-err","terminationReason":"TERMINATION_REASON_ERROR"}' | "${NOTIFY_SCRIPT}" --antigravity-hook Stop >/dev/null

# PostToolUse for asking tool must NOT re-emit waiting/asking (should transition back to working/thinking)
printf '%s' '{"hook_event_name":"PostToolUse","session_id":"ask-done","tool_name":"AskUserQuestion","tool_use_id":"aq1"}' | "${NOTIFY_SCRIPT}" --claude-hook >/dev/null

# Unclosed stdin pipe must return quickly without hanging
UNCLOSED_OUT="$(python3 - "${NOTIFY_SCRIPT}" <<'PY'
import subprocess, sys, time
script = sys.argv[1]
t0 = time.monotonic()
proc = subprocess.Popen(
    [script, "--antigravity-hook", "PostToolUse"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
assert proc.stdin is not None
proc.stdin.write('{"session_id":"pipe1","tool_name":"view_file"}')
proc.stdin.flush()
# Intentionally leave stdin open to simulate a misbehaving host.
try:
    out, _ = proc.communicate(timeout=2.5)
except subprocess.TimeoutExpired:
    proc.kill()
    print("TIMEOUT", end="")
    sys.exit(1)
elapsed = time.monotonic() - t0
if elapsed > 2.2:
    print(f"SLOW:{elapsed:.2f}", end="")
    sys.exit(1)
print(out.strip(), end="")
PY
)"
if [[ "${UNCLOSED_OUT}" != "{}" ]]; then
  echo "ERROR: unclosed pipe test failed, got: ${UNCLOSED_OUT}" >&2
  exit 1
fi

# Cursor hooks
CURSOR_OUT="$(printf '%s' '{"hook_event_name":"beforeSubmitPrompt","conversation_id":"cu1"}' | "${NOTIFY_SCRIPT}" --cursor-hook)"
if [[ "${CURSOR_OUT}" != '{"continue": true}' ]]; then
  echo "ERROR: cursor beforeSubmitPrompt must output {\"continue\": true}, got: ${CURSOR_OUT}" >&2
  exit 1
fi
printf '%s' '{"hook_event_name":"postToolUse","conversation_id":"cu1","tool_name":"grep"}' | "${NOTIFY_SCRIPT}" --cursor-hook >/dev/null
printf '%s' '{"hook_event_name":"postToolUseFailure","conversation_id":"cu1","tool_name":"Shell"}' | "${NOTIFY_SCRIPT}" --cursor-hook >/dev/null
printf '%s' '{"hook_event_name":"preCompact","conversation_id":"cu1"}' | "${NOTIFY_SCRIPT}" --cursor-hook >/dev/null
printf '%s' '{"hook_event_name":"stop","conversation_id":"cu1"}' | "${NOTIFY_SCRIPT}" --cursor-hook >/dev/null

# Gemini CLI hooks
for g_json in \
  '{"hook_event_name":"BeforeAgent","session_id":"g1"}' \
  '{"hook_event_name":"BeforeTool","session_id":"g1","tool_name":"read_file"}' \
  '{"hook_event_name":"AfterTool","session_id":"g1","tool_name":"write_file"}' \
  '{"hook_event_name":"PreCompress","session_id":"g1"}' \
  '{"hook_event_name":"Notification","session_id":"g1","message":"Need approval"}' \
  '{"hook_event_name":"AfterAgent","session_id":"g1"}'; do
  g_out="$(printf '%s' "${g_json}" | "${NOTIFY_SCRIPT}" --gemini-hook)"
  if [[ "${g_out}" != "{}" ]]; then
    echo "ERROR: gemini hook must output {}, got: ${g_out}" >&2
    exit 1
  fi
done

# DSH & OpenCode hooks
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"d1","tool_name":"search_web"}' | "${NOTIFY_SCRIPT}" --dsh-hook
printf '%s' '{"hook_event_name":"tool.execute.after","session_id":"o1","tool_name":"bash","call_id":"oc1"}' | "${NOTIFY_SCRIPT}" --opencode-hook
printf '%s' '{"event":{"type":"permission.asked","properties":{"sessionID":"o1"}}}' | "${NOTIFY_SCRIPT}" --opencode-hook
printf '%s' '{"event":{"type":"session.idle","properties":{"sessionID":"o1"}}}' | "${NOTIFY_SCRIPT}" --opencode-hook

echo "==> [3/4] Asserting captured HTTP requests, Bearer auth, activities, and turn counters"

python3 - "${REQUEST_LOG}" "${EXPECTED_TOKEN}" "${TURNS_DIR}" <<'PY'
import json, os, stat, sys

log_file, expected_token, turns_dir = sys.argv[1:4]
rows = [json.loads(line) for line in open(log_file, encoding="utf-8") if line.strip()]
assert rows, "No HTTP requests captured"

# Every single request must carry the exact Bearer token and JSON Content-Type.
for i, r in enumerate(rows):
    assert r["auth"] == f"Bearer {expected_token}", f"Row {i} bad auth: {r['auth']!r}"
    assert r["content_type"] == "application/json", f"Row {i} bad content type: {r['content_type']!r}"

# Turn dir must have 0700 permissions.
assert stat.S_IMODE(os.lstat(turns_dir).st_mode) == 0o700, "Turns dir must be mode 0700"

def events(**pred):
    out = []
    for r in rows:
        if r["path"] != "/event":
            continue
        b = r["body"]
        if all(b.get(k) == v for k, v in pred.items()):
            out.append(b)
    return out

# Generic CLI assertions
assert any(b.get("bot") == "agent-alpha" and b.get("activity") == "coding" and b.get("tool") == "edit_file" and b.get("tool_count") == 3 and b.get("host_app") == "orca" for b in events()), "Missing generic CLI coding event"
assert any(b.get("bot") == "agent-alpha" and b.get("state") == "done" and b.get("big_task") is True and b.get("activity") == "proud" for b in events()), "Missing generic --big-task event"
assert any(b.get("bot") == "agent-beta" and b.get("state") == "done" and b.get("message") == "All green" for b in events()), "Missing legacy positional event"
assert any(r["path"] == "/bubble" and r["body"].get("bot") == "agent-beta" and r["body"].get("text") == "Ping" and r["body"].get("durationSec") == 5.0 for r in rows), "Missing bubble request"

# Handoff assertion
handoffs = [r["body"] for r in rows if r["path"] == "/interaction"]
assert len(handoffs) == 1, f"Expected 1 interaction, got {len(handoffs)}"
h = handoffs[0]
assert h["fromBot"] == "agent-alpha" and h["toBot"] == "agent-beta" and h["kind"] == "handoff", h
assert "\n" not in h["summary"] and len(h["summary"]) <= 80, h["summary"]

# Claude activities & asking
c1 = events(bot="claude-code", session_id="c1")
assert [b.get("activity") for b in c1[:5]] == ["coding", "running_cmd", "reading", "searching", "compacting"], c1[:5]
for ask_ev in c1[5:8]:
    assert ask_ev.get("state") == "waiting" and ask_ev.get("activity") == "asking" and isinstance(ask_ev.get("async_ask_ts"), (int, float)), ask_ev

# Claude 4 pairs must NOT trigger proud
c4_stop = [b for b in events(bot="claude-code", session_id="c4") if b.get("state") == "done"]
assert len(c4_stop) == 1 and c4_stop[0].get("tool_count") == 4 and not c4_stop[0].get("big_task"), c4_stop

# Claude 8 pairs -> proud once, then reset on second Stop
c8_stop = [b for b in events(bot="claude-code", session_id="c8") if b.get("state") == "done"]
assert len(c8_stop) == 2, c8_stop
assert c8_stop[0].get("big_task") is True and c8_stop[0].get("activity") == "proud" and c8_stop[0].get("tool_count") == 8, c8_stop[0]
assert not c8_stop[1].get("big_task") and c8_stop[1].get("activity") != "proud", c8_stop[1]

# Claude StopFailure resets without proud
cf = events(bot="claude-code", session_id="cf")
assert cf[-2].get("state") == "failed" and cf[-1].get("state") == "done" and not cf[-1].get("big_task"), cf[-2:]

# Codex checks
assert any(b.get("bot") == "codex" and b.get("state") == "done" and b.get("message") == "Codex turn done" for b in events()), "Missing legacy codex notify"
assert any(b.get("bot") == "codex" and b.get("session_id") == "x1" and b.get("activity") == "coding" for b in events()), "Missing codex apply_patch coding"
assert any(b.get("bot") == "codex" and b.get("session_id") == "x1" and b.get("activity") == "asking" for b in events()), "Missing codex request_user_input_async asking"
x8_stop = [b for b in events(bot="codex", session_id="x8") if b.get("state") == "done"]
assert len(x8_stop) == 1 and x8_stop[0].get("big_task") is True and x8_stop[0].get("activity") == "proud" and x8_stop[0].get("tool_count") == 8, x8_stop
assert any(b.get("bot") == "codex" and b.get("session_id") == "x9" and b.get("state") == "failed" for b in events()), "Missing codex Interrupt"

# Antigravity, Cursor, Gemini, DSH, OpenCode
assert [b.get("activity") for b in events(bot="antigravity", session_id="a1")[:2]] == ["thinking", "running_cmd"]
assert any(b.get("bot") == "antigravity" and b.get("session_id") == "pipe1" and b.get("activity") == "reading" for b in events()), "Missing unclosed pipe event"
ag_camel_stop = [b for b in events(bot="antigravity", session_id="ag-camel") if b.get("state") == "done"]
assert len(ag_camel_stop) == 1 and ag_camel_stop[0].get("tool_count") == 8 and ag_camel_stop[0].get("big_task") is True and ag_camel_stop[0].get("activity") == "proud", ag_camel_stop
ag_cancel = events(bot="antigravity", session_id="ag-cancel")
assert len(ag_cancel) == 1 and ag_cancel[0].get("state") == "idle" and ag_cancel[0].get("outcome") == "cancellation", ag_cancel
ag_err = events(bot="antigravity", session_id="ag-err")
assert len(ag_err) == 1 and ag_err[0].get("state") == "failed" and ag_err[0].get("outcome") == "failure", ag_err
ask_post = events(bot="claude-code", session_id="ask-done")
assert len(ask_post) == 1 and ask_post[0].get("state") == "working" and ask_post[0].get("activity") == "thinking", ask_post
assert [b.get("activity") for b in events(bot="cursor", session_id="cu1")[:4]] == ["thinking", "reading", "running_cmd", "compacting"]
assert [b.get("activity") for b in events(bot="gemini-cli", session_id="g1")[:5]] == ["thinking", "reading", "coding", "compacting", "asking"]
assert any(b.get("bot") == "deepseek-harness" and b.get("session_id") == "d1" and b.get("activity") == "searching" for b in events()), "Missing DSH event"
assert any(b.get("bot") == "opencode" and b.get("session_id") == "o1" and b.get("activity") == "running_cmd" for b in events()), "Missing OpenCode tool event"
assert any(b.get("bot") == "opencode" and b.get("session_id") == "o1" and b.get("activity") == "asking" for b in events()), "Missing OpenCode asking event"
assert any(b.get("bot") == "opencode" and b.get("session_id") == "o1" and b.get("state") == "done" for b in events()), "Missing OpenCode idle event"

print(f"   Captured and verified {len(rows)} HTTP requests cleanly.")
PY

echo "==> [4/4] Testing integrate-tools.py across all 7 tools in isolated fake HOME"

IT_HOME="${WORK_DIR}/integrate-home"
mkdir -p \
  "${IT_HOME}/.claude" \
  "${IT_HOME}/.codex" \
  "${IT_HOME}/.gemini/config" \
  "${IT_HOME}/.cursor" \
  "${IT_HOME}/.config/opencode"

# Test 'install all' skips undetected dsh AND gemini (when only ~/.gemini/config exists for Antigravity).
SKIP_OUT="$(PATH="/usr/bin:/bin" python3 "${INTEGRATE_SCRIPT}" install all --home "${IT_HOME}" --notify-script "${NOTIFY_SCRIPT}")"
grep -q "\[skip\] dsh:" <<< "${SKIP_OUT}"
grep -q "\[skip\] gemini:" <<< "${SKIP_OUT}"

# Dangling symlink at target config path must be refused.
DANGLING_HOME="${WORK_DIR}/dangling-home"
mkdir -p "${DANGLING_HOME}/.claude"
ln -s "${WORK_DIR}/does-not-exist.json" "${DANGLING_HOME}/.claude/settings.json"
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${DANGLING_HOME}" --notify-script "${NOTIFY_SCRIPT}" >/dev/null 2>&1; then
  echo "ERROR: dangling symlink should have been refused" >&2
  exit 1
fi

# Now populate pre-existing user configs for all 7 tools (with custom permissions).
mkdir -p "${IT_HOME}/.dsh"
python3 - "${IT_HOME}" <<'PY'
import json, os, pathlib, sys
home = pathlib.Path(sys.argv[1])

def seed(rel, obj, mode):
    p = home / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    os.chmod(p, mode)

seed(".claude/settings.json", {
    "env": {"KEEP": "1"},
    "hooks": {
        "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo user-claude"}]}]
    }
}, 0o600)
seed(".codex/hooks.json", {
    "hooks": {
        "Stop": [{"hooks": [{"type": "command", "command": "echo user-codex"}]}]
    }
}, 0o640)
seed(".gemini/config/hooks.json", {
    "user-custom-key": {
        "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "echo user-ag"}]}]
    }
}, 0o600)
seed(".cursor/hooks.json", {
    "version": 1,
    "hooks": {
        "stop": [{"command": "echo user-cursor", "timeout": 1}]
    }
}, 0o644)
seed(".gemini/settings.json", {
    "theme": "Default",
    "hooks": {
        "BeforeTool": [{"matcher": ".*", "hooks": [{"name": "user-gemini", "type": "command", "command": "echo user-g"}]}]
    }
}, 0o600)
seed(".dsh/hooks.json", {
    "hooks": {
        "Stop": [{"hooks": [{"type": "command", "command": "echo user-dsh"}]}]
    }
}, 0o600)
PY

# Save clean snapshot of pre-install user configs.
mkdir -p "${WORK_DIR}/orig"
cp "${IT_HOME}/.claude/settings.json" "${WORK_DIR}/orig/claude.json"
cp "${IT_HOME}/.codex/hooks.json" "${WORK_DIR}/orig/codex.json"
cp "${IT_HOME}/.gemini/config/hooks.json" "${WORK_DIR}/orig/antigravity.json"
cp "${IT_HOME}/.cursor/hooks.json" "${WORK_DIR}/orig/cursor.json"
cp "${IT_HOME}/.gemini/settings.json" "${WORK_DIR}/orig/gemini.json"
cp "${IT_HOME}/.dsh/hooks.json" "${WORK_DIR}/orig/dsh.json"

# --dry-run must NOT alter files or create backups.
python3 "${INTEGRATE_SCRIPT}" --home "${IT_HOME}" --dry-run install all --notify-script "${NOTIFY_SCRIPT}" >/dev/null
cmp -s "${IT_HOME}/.claude/settings.json" "${WORK_DIR}/orig/claude.json"
if compgen -G "${IT_HOME}/.claude/settings.json.bak.*" >/dev/null; then
  echo "ERROR: --dry-run created a backup file" >&2
  exit 1
fi

# Real install across all 7 tools (both --home before and after subcommand tested).
python3 "${INTEGRATE_SCRIPT}" --home "${IT_HOME}" install all --notify-script "${NOTIFY_SCRIPT}" >/dev/null

# Idempotent second install must report unchanged and create no duplicate entries.
IDEMP_OUT="$(python3 "${INTEGRATE_SCRIPT}" install all --home "${IT_HOME}" --notify-script "${NOTIFY_SCRIPT}")"
python3 - "${IT_HOME}" "${WORK_DIR}/orig" "${IDEMP_OUT}" "${INTEGRATE_SCRIPT}" "${NOTIFY_SCRIPT}" <<'PY'
import json, os, pathlib, stat, subprocess, sys

home = pathlib.Path(sys.argv[1])
orig = pathlib.Path(sys.argv[2])
idemp_out = sys.argv[3]
integrate = sys.argv[4]
notify = sys.argv[5]

# Every tool must report [unchanged] on second install.
for tool in ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode"):
    assert f"[unchanged] {tool}:" in idemp_out, f"Expected unchanged for {tool}, got:\n{idemp_out}"

# status --json must report all 7 installed.
st_raw = subprocess.check_output(["python3", integrate, "status", "--json", "--home", str(home), "--notify-script", notify], text=True)
st = json.loads(st_raw)
by_tool = {r["tool"]: r for r in st["tools"]}
for tool in ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode"):
    assert by_tool[tool]["installed"] is True, f"{tool} not marked installed"

# Verify backup creation & preserved permissions.
claude_path = home / ".claude/settings.json"
claude_baks = list((home / ".claude").glob("settings.json.bak.*"))
assert len(claude_baks) == 1, f"Expected 1 backup for claude, got {claude_baks}"
assert stat.S_IMODE(os.lstat(claude_path).st_mode) == 0o600
assert stat.S_IMODE(os.lstat(claude_baks[0]).st_mode) == 0o600
assert stat.S_IMODE(os.lstat(home / ".codex/hooks.json").st_mode) == 0o640
assert stat.S_IMODE(os.lstat(home / ".cursor/hooks.json").st_mode) == 0o644

# Verify tool-specific contracts.
claude = json.loads(claude_path.read_text())
assert claude["env"] == {"KEEP": "1"}
assert set(("PreToolUse", "PostToolUse", "Stop", "StopFailure", "PreCompact", "Notification")).issubset(claude["hooks"].keys())
assert all(
    any(h.get("timeout") == 5 and ("orca-pet-stage" in h.get("command", "") or notify in h.get("command", ""))
        for g in claude["hooks"][ev] for h in g.get("hooks", []))
    for ev in ("PreToolUse", "PostToolUse", "Stop", "StopFailure", "PreCompact", "Notification")
)
# Ensure user's PreToolUse hook is still present and only 1 entry of ours per event.
assert any(h.get("command") == "echo user-claude" for g in claude["hooks"]["PreToolUse"] for h in g.get("hooks", []))
assert sum(1 for g in claude["hooks"]["PreToolUse"] for h in g.get("hooks", []) if notify in h.get("command", "")) == 1

codex = json.loads((home / ".codex/hooks.json").read_text())
assert set(("UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Interrupt")).issubset(codex["hooks"].keys())
assert any(h.get("command") == "echo user-codex" for g in codex["hooks"]["Stop"] for h in g.get("hooks", []))

ag = json.loads((home / ".gemini/config/hooks.json").read_text())
assert "user-custom-key" in ag
assert set(ag["orca-pet-stage"].keys()) == {"PreInvocation", "PostToolUse", "Stop"}
assert "PreToolUse" not in ag["orca-pet-stage"]

cursor = json.loads((home / ".cursor/hooks.json").read_text())
assert cursor["version"] == 1
assert set(("beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "preCompact", "stop")).issubset(cursor["hooks"].keys())
for ev in ("beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "preCompact", "stop"):
    ours = [x for x in cursor["hooks"][ev] if notify in x.get("command", "")]
    assert len(ours) == 1 and ours[0]["timeout"] == 2 and ours[0]["failClosed"] is False
assert any(x.get("command") == "echo user-cursor" for x in cursor["hooks"]["stop"])

gemini = json.loads((home / ".gemini/settings.json").read_text())
assert gemini["theme"] == "Default"
assert set(("BeforeAgent", "BeforeTool", "AfterTool", "AfterAgent", "PreCompress", "Notification")).issubset(gemini["hooks"].keys())
for ev in ("BeforeAgent", "BeforeTool", "AfterTool", "AfterAgent", "PreCompress", "Notification"):
    ours = [h for g in gemini["hooks"][ev] for h in g.get("hooks", []) if h.get("name") == "orca-pet-stage"]
    assert len(ours) == 1 and ours[0]["timeout"] == 5000
assert any(h.get("command") == "echo user-g" for g in gemini["hooks"]["BeforeTool"] for h in g.get("hooks", []))

dsh = json.loads((home / ".dsh/hooks.json").read_text())
assert any(h.get("command") == "echo user-dsh" for g in dsh["hooks"]["Stop"] for h in g.get("hooks", []))
assert any(notify in h.get("command", "") for g in dsh["hooks"]["PreToolUse"] for h in g.get("hooks", []))

oc_path = home / ".config/opencode/plugins/orca-pet-stage.js"
assert oc_path.exists() and "orca-pet-stage" in oc_path.read_text()
assert "hook_event_name" in oc_path.read_text()

# Uninstall all and verify exact restoration of original user configs.
subprocess.check_call(["python3", integrate, "uninstall", "all", "--home", str(home), "--notify-script", notify], stdout=subprocess.DEVNULL)
st_after = json.loads(subprocess.check_output(["python3", integrate, "status", "--json", "--home", str(home), "--notify-script", notify], text=True))
assert all(not r["installed"] for r in st_after["tools"]), st_after
assert not oc_path.exists()

pairs = [
    (home / ".claude/settings.json", orig / "claude.json"),
    (home / ".codex/hooks.json", orig / "codex.json"),
    (home / ".gemini/config/hooks.json", orig / "antigravity.json"),
    (home / ".cursor/hooks.json", orig / "cursor.json"),
    (home / ".gemini/settings.json", orig / "gemini.json"),
    (home / ".dsh/hooks.json", orig / "dsh.json"),
]
for actual, expected in pairs:
    assert json.loads(actual.read_text()) == json.loads(expected.read_text()), f"Mismatch after uninstall: {actual}"

# Corrupted JSON must refuse modification and leave file untouched.
bad_home = home.parent / "bad-home"
(bad_home / ".claude").mkdir(parents=True)
bad_file = bad_home / ".claude/settings.json"
bad_file.write_text("{broken json", encoding="utf-8")
rc = subprocess.call(["python3", integrate, "install", "claude", "--home", str(bad_home), "--notify-script", notify], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
assert rc != 0 and bad_file.read_text() == "{broken json"
PY

if command -v node >/dev/null 2>&1; then
  TMP_OC_HOME="${WORK_DIR}/oc-check"
  python3 "${INTEGRATE_SCRIPT}" install opencode --home "${TMP_OC_HOME}" --notify-script "${NOTIFY_SCRIPT}" >/dev/null
  node --input-type=module --check < "${TMP_OC_HOME}/.config/opencode/plugins/orca-pet-stage.js"
  echo "   OpenCode plugin JS syntax check passed."
fi

echo "✅ All offline tool tests passed."
