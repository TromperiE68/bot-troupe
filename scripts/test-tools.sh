#!/usr/bin/env bash
set -euo pipefail

# Fully offline, zero-side-effect tests for the StageHelper-backed notify-stage.sh
# thin wrapper and integrate-tools.py. Uses a temporary fake HOME/TMPDIR, external
# SwiftPM scratch path, co-located bin/ layout, and an ephemeral loopback mock server.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
STAGE_APP_DIR="${ROOT_DIR}/stage-app"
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
BIN_DIR="${WORK_DIR}/bin"
MISSING_BIN_DIR="${WORK_DIR}/missing-bin"
BUILD_DIR="${WORK_DIR}/build"
TOKEN_FILE="${FAKE_HOME}/.local/share/orca-pet-stage/auth.token"
INSECURE_TOKEN_FILE="${WORK_DIR}/insecure.token"
SYMLINK_TOKEN_FILE="${WORK_DIR}/symlink.token"
REQUEST_LOG="${WORK_DIR}/requests.jsonl"
PORT_FILE="${WORK_DIR}/mock.port"
REDIRECT_PORT_FILE="${WORK_DIR}/redirect.port"
EXPECTED_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"

mkdir -p "$(dirname "${TOKEN_FILE}")" "${FAKE_TMP}" "${BIN_DIR}" "${MISSING_BIN_DIR}"
chmod 700 "${WORK_DIR}" "${FAKE_HOME}" "${FAKE_TMP}" "${BIN_DIR}" "${MISSING_BIN_DIR}"
printf '%s\n' "${EXPECTED_TOKEN}" > "${TOKEN_FILE}"
chmod 600 "${TOKEN_FILE}"
printf '%s\n' "${EXPECTED_TOKEN}" > "${INSECURE_TOKEN_FILE}"
chmod 644 "${INSECURE_TOKEN_FILE}"
ln -s "${TOKEN_FILE}" "${SYMLINK_TOKEN_FILE}"
: > "${REQUEST_LOG}"

echo "==> [1/5] Building StageHelper into temp scratch dir and staging co-located bin/"
HOME="${FAKE_HOME}" swift build --package-path "${STAGE_APP_DIR}" --scratch-path "${BUILD_DIR}" --product StageHelper >/dev/null
HELPER_SRC="${BUILD_DIR}/debug/StageHelper"
if [[ ! -x "${HELPER_SRC}" ]]; then
  echo "ERROR: built StageHelper binary not found at ${HELPER_SRC}" >&2
  exit 1
fi
cp "${SCRIPT_DIR}/notify-stage.sh" "${BIN_DIR}/notify-stage.sh"
cp "${HELPER_SRC}" "${BIN_DIR}/StageHelper"
chmod 755 "${BIN_DIR}/notify-stage.sh" "${BIN_DIR}/StageHelper"
cp "${SCRIPT_DIR}/notify-stage.sh" "${MISSING_BIN_DIR}/notify-stage.sh"
chmod 755 "${MISSING_BIN_DIR}/notify-stage.sh"
NOTIFY_SCRIPT="${BIN_DIR}/notify-stage.sh"
MISSING_NOTIFY_SCRIPT="${MISSING_BIN_DIR}/notify-stage.sh"

# Start local mock HTTP server + 302 redirect trap on ephemeral loopback ports.
MOCK_SERVER_PY="${WORK_DIR}/mock_servers.py"
MOCK_STDERR="${WORK_DIR}/mock_servers.stderr"
cat > "${MOCK_SERVER_PY}" <<'PY'
import http.server, json, os, socketserver, threading, sys

port_file, redirect_port_file, log_file = sys.argv[1:4]
log_lock = threading.Lock()

class OkHandler(http.server.BaseHTTPRequestHandler):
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
            "host": self.headers.get("Host", ""),
            "auth": self.headers.get("Authorization", ""),
            "content_type": self.headers.get("Content-Type", ""),
            "body": body,
        }
        with log_lock:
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

class RedirectHandler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length > 0:
            self.rfile.read(length)
        self.send_response(302)
        self.send_header("Location", "http://127.0.0.1:1/should-not-follow")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, format, *args):
        return

class LoopbackThreadingHTTPServer(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # Avoid socket.getfqdn("127.0.0.1") reverse-DNS stalls on CI runners.
        socketserver.TCPServer.server_bind(self)
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]

ok_server = LoopbackThreadingHTTPServer(("127.0.0.1", 0), OkHandler)
rd_server = LoopbackThreadingHTTPServer(("127.0.0.1", 0), RedirectHandler)

for path, port in ((port_file, ok_server.server_address[1]), (redirect_port_file, rd_server.server_address[1])):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(str(port))
    os.replace(tmp, path)

t = threading.Thread(target=rd_server.serve_forever, daemon=True)
t.start()
ok_server.serve_forever()
PY
python3 "${MOCK_SERVER_PY}" "${PORT_FILE}" "${REDIRECT_PORT_FILE}" "${REQUEST_LOG}" </dev/null >/dev/null 2>"${MOCK_STDERR}" &
MOCK_PID=$!

for _ in $(seq 1 200); do
  if [[ -s "${PORT_FILE}" && -s "${REDIRECT_PORT_FILE}" ]]; then
    break
  fi
  if ! kill -0 "${MOCK_PID}" 2>/dev/null; then
    break
  fi
  sleep 0.05
done
if [[ ! -s "${PORT_FILE}" || ! -s "${REDIRECT_PORT_FILE}" ]]; then
  echo "ERROR: mock servers failed to start (pid=${MOCK_PID})" >&2
  if [[ -s "${MOCK_STDERR}" ]]; then
    cat "${MOCK_STDERR}" >&2
  fi
  exit 1
fi
MOCK_PORT="$(cat "${PORT_FILE}")"
REDIRECT_PORT="$(cat "${REDIRECT_PORT_FILE}")"

export HOME="${FAKE_HOME}"
export TMPDIR="${FAKE_TMP}"
export ORCA_PET_STAGE_PORT="${MOCK_PORT}"
export ORCA_PET_STAGE_TOKEN_PATH="${TOKEN_FILE}"
# Point proxies at an unreachable port to prove direct loopback delivery ignores proxy env vars.
export http_proxy="http://127.0.0.1:1"
export https_proxy="http://127.0.0.1:1"
export ALL_PROXY="socks5://127.0.0.1:1"
export HTTP_PROXY="http://127.0.0.1:1"
export HTTPS_PROXY="http://127.0.0.1:1"

echo "==> [2/5] Testing co-located notify-stage.sh legacy CLI, security guards, redirects, and missing-helper fallback"

# Legacy CLI with v2 fields + --message (message MUST be dropped on v2 POST /event)
"${NOTIFY_SCRIPT}" \
  --bot claude \
  --display-name "Claude Helper Label That Is Intentionally Way Longer Than Forty Eight Characters" \
  --state working \
  --activity coding \
  --tool edit_file \
  --tool-count 3 \
  --cwd "/tmp/secret-parent/project-alpha" \
  --connection-id "conn-cli-1" \
  --host-app "claude-code" \
  --message "SECRET_PROMPT_SHOULD_NOT_BE_SENT" >/dev/null

# Explicit Orca source preserves bot namespace
"${NOTIFY_SCRIPT}" \
  --source orca \
  --bot reviewer-bot \
  --state working \
  --session-id "orca-s1" \
  --parent-session-id "orca-root" \
  --event-id "evt-orca-1" \
  --occurred-at-ms 1766179010123 \
  --seq 7 >/dev/null

# Unknown external emitter isolates into harness=external with bot omitted
"${NOTIFY_SCRIPT}" agent-beta "done" "Should be dropped from v2" >/dev/null
"${NOTIFY_SCRIPT}" --bot agent-beta --bubble "Ping" --duration 5 >/dev/null

# Built-in persona bubble CLI: notify-stage.sh --say maps onto `StageHelper say --text ...`
"${NOTIFY_SCRIPT}" --say "主人，全部收工了" --bot deepseek-harness --session "say-sess" --turn "say-turn" >/dev/null

# Built-in zero-dependency MCP stdio server: initialize + tools/list answer offline with stage_say.
MCP_OUT="$(printf '%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | "${BIN_DIR}/StageHelper" mcp)"
if ! grep -q '"stage_say"' <<< "${MCP_OUT}"; then
  echo "ERROR: StageHelper mcp tools/list must expose stage_say" >&2
  exit 1
fi
if [[ "$(printf '%s\n' "${MCP_OUT}" | grep -c '"jsonrpc"')" -ne 2 ]]; then
  echo "ERROR: StageHelper mcp must answer both initialize and tools/list" >&2
  exit 1
fi

# --handoff with newlines and >80 char summary
LONG_SUMMARY=$'Pass baseline\nwith extra context and a very long explanation that should be truncated cleanly past eighty characters total'
"${NOTIFY_SCRIPT}" --handoff agent-alpha agent-beta handoff "${LONG_SUMMARY}" >/dev/null

# Missing / insecure (0644) / symlink token checks
for bad_tok in "${WORK_DIR}/missing.token" "${INSECURE_TOKEN_FILE}" "${SYMLINK_TOKEN_FILE}"; do
  set +e
  ORCA_PET_STAGE_TOKEN_PATH="${bad_tok}" "${NOTIFY_SCRIPT}" --bot agent-alpha --state working >/dev/null 2>&1
  BAD_RC=$?
  set -e
  if [[ "${BAD_RC}" -eq 0 ]]; then
    echo "ERROR: expected non-zero exit for invalid token path ${bad_tok}" >&2
    exit 1
  fi
  ORCA_PET_STAGE_TOKEN_PATH="${bad_tok}" "${NOTIFY_SCRIPT}" --bot agent-alpha --state working --quiet
  AG_BAD_OUT="$(ORCA_PET_STAGE_TOKEN_PATH="${bad_tok}" "${NOTIFY_SCRIPT}" --antigravity-hook Stop)"
  if [[ "${AG_BAD_OUT}" != "{}" ]]; then
    echo "ERROR: antigravity hook with bad token must print {}, got: ${AG_BAD_OUT}" >&2
    exit 1
  fi
done

# 302 redirect must NOT be followed: strict CLI exits 1, hook mode fails open with exit 0 + {}
set +e
ORCA_PET_STAGE_PORT="${REDIRECT_PORT}" "${NOTIFY_SCRIPT}" --bot agent-alpha --state working >/dev/null 2>&1
RD_RC=$?
set -e
if [[ "${RD_RC}" -eq 0 ]]; then
  echo "ERROR: expected non-zero exit when server returns 302 redirect" >&2
  exit 1
fi
RD_AG_OUT="$(ORCA_PET_STAGE_PORT="${REDIRECT_PORT}" "${NOTIFY_SCRIPT}" --antigravity-hook Stop)"
if [[ "${RD_AG_OUT}" != "{}" ]]; then
  echo "ERROR: antigravity hook on 302 redirect must print {}, got: ${RD_AG_OUT}" >&2
  exit 1
fi

# Missing co-located StageHelper fallback
test "$( "${MISSING_NOTIFY_SCRIPT}" --antigravity-hook Stop )" = "{}"
test "$( "${MISSING_NOTIFY_SCRIPT}" --gemini-hook BeforeTool )" = "{}"
test "$( "${MISSING_NOTIFY_SCRIPT}" --cursor-hook beforeSubmitPrompt )" = '{"continue": true}'
test "$( "${MISSING_NOTIFY_SCRIPT}" --cursor-hook stop )" = "{}"
test -z "$( "${MISSING_NOTIFY_SCRIPT}" --claude-hook )"
"${MISSING_NOTIFY_SCRIPT}" --bot agent-alpha --state working --quiet
set +e
"${MISSING_NOTIFY_SCRIPT}" --bot agent-alpha --state working >/dev/null 2>&1
MISS_BIN_RC=$?
set -e
if [[ "${MISS_BIN_RC}" -eq 0 ]]; then
  echo "ERROR: expected non-zero exit when StageHelper binary is missing in strict mode" >&2
  exit 1
fi

echo "==> [3/5] Testing all 7 stateless hook modes via co-located notify-stage.sh"

# Claude: activities, explicit asking, post-asking downgrade, ambiguous Notification ignored, stateless 8 tools (no proud synthesis!)
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"Edit","tool_use_id":"u1","cwd":"/tmp/org/repo-c","event_id":"ev-c1-1"}' | "${NOTIFY_SCRIPT}" --claude-hook --connection-id "conn-claude"
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"Bash","tool_use_id":"u2"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"Read","tool_use_id":"u3"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"WebSearch","tool_use_id":"u4"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreCompact","session_id":"c1"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PermissionRequest","session_id":"c1","message":"SECRET_APPROVAL_TEXT"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"Notification","session_id":"c1","notification_type":"elicitation_dialog","message":"Choose option"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"Notification","session_id":"c-ambig","message":"generic text without notification_type"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"c1","tool_name":"AskUserQuestion"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"PostToolUse","session_id":"c-ask-done","tool_name":"AskUserQuestion","tool_use_id":"aq1"}' | "${NOTIFY_SCRIPT}" --claude-hook
# Missing session_id must omit session_id (no "default" synthesis)
printf '%s' '{"hook_event_name":"UserPromptSubmit","event_id":"ev-nosess"}' | "${NOTIFY_SCRIPT}" --claude-hook --connection-id "conn-nosess"

# Statelessness: 8 tool calls do NOT synthesize tool_count or big_task/proud on Stop
for i in 1 2 3 4 5 6 7 8; do
  printf '{"hook_event_name":"PreToolUse","session_id":"c8","tool_name":"Edit","tool_use_id":"t%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
  printf '{"hook_event_name":"PostToolUse","session_id":"c8","tool_name":"Edit","tool_use_id":"t%s"}' "${i}" | "${NOTIFY_SCRIPT}" --claude-hook
done
printf '%s' '{"hook_event_name":"Stop","session_id":"c8"}' | "${NOTIFY_SCRIPT}" --claude-hook
printf '%s' '{"hook_event_name":"StopFailure","session_id":"cf"}' | "${NOTIFY_SCRIPT}" --claude-hook

# SSH_CONNECTION must suppress all host metadata (no host_bundle/host_pid/host_started_at)
printf '%s' '{"hook_event_name":"UserPromptSubmit","session_id":"ssh1"}' | SSH_CONNECTION="10.0.0.1 1234 10.0.0.2 22" __CFBundleIdentifier="com.apple.Terminal" "${NOTIFY_SCRIPT}" --claude-hook

# Codex: legacy arg JSON (thread-id/turn-id/cwd/last-assistant-message) + hook stdin + Interrupt
"${NOTIFY_SCRIPT}" --codex-notify '{"type":"agent-turn-complete","thread-id":"codex-th1","turn-id":"codex-tu1","cwd":"/tmp/a/codex-proj","last-assistant-message":"SECRET_CODEX_REPLY"}'
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"x1","tool_name":"apply_patch","call_id":"k0"}' | "${NOTIFY_SCRIPT}" --codex-notify --connection-id "conn-codex"
printf '%s' '{"hook_event_name":"PreToolUse","session_id":"x1","tool_name":"request_user_input_async","call_id":"ka"}' | "${NOTIFY_SCRIPT}" --codex-notify
printf '%s' '{"hook_event_name":"Interrupt","session_id":"x9"}' | "${NOTIFY_SCRIPT}" --codex-notify

# Antigravity: strict "{}" stdout, camelCase, invocationNum -> seq, noise tools ignored, cancel/error outcomes
for ev_payload in \
  'PreInvocation:{"conversationId":"ag1","invocationNum":0}' \
  'PostToolUse:{"conversationId":"ag1","invocationNum":1,"toolCall":{"name":"update_steps","id":"noise1"}}' \
  'PostToolUse:{"conversationId":"ag1","invocationNum":2,"toolCall":{"name":"run_command","id":"ag-cmd-1"}}' \
  'Stop:{"conversationId":"ag-cancel","terminationReason":"TERMINATION_REASON_USER_CANCELED"}' \
  'Stop:{"conversationId":"ag-err","terminationReason":"TERMINATION_REASON_ERROR"}' \
  'Stop:{"conversationId":"ag1","terminationReason":"STOP_END_TURN"}'; do
  ev_name="${ev_payload%%:*}"
  ev_json="${ev_payload#*:}"
  out="$(printf '%s' "${ev_json}" | "${NOTIFY_SCRIPT}" --antigravity-hook "${ev_name}")"
  if [[ "${out}" != "{}" ]]; then
    echo "ERROR: antigravity ${ev_name} must output {}, got: ${out}" >&2
    exit 1
  fi
done

# Unclosed stdin pipe must return quickly with "{}"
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
proc.stdin.write('{"conversationId":"pipe1","toolCall":{"name":"view_file","id":"pv1"}}')
proc.stdin.flush()
try:
    out, err = proc.communicate(timeout=2.5)
except subprocess.TimeoutExpired:
    proc.kill()
    sys.exit(1)
if proc.returncode != 0 or err != "" or (time.monotonic() - t0) > 2.0:
    sys.exit(1)
print(out.strip(), end="")
PY
)"
if [[ "${UNCLOSED_OUT}" != "{}" ]]; then
  echo "ERROR: unclosed pipe test failed, got: ${UNCLOSED_OUT}" >&2
  exit 1
fi

# Real StageHelper binary edge checks: early EOF mid-JSON, chunked delayed stdin, and broken stdout pipe
python3 - "${NOTIFY_SCRIPT}" <<'PY'
import subprocess, sys, time
script = sys.argv[1]

# A. Early EOF mid-JSON fails open with "{}" and empty stderr
proc_eof = subprocess.run(
    [script, "--antigravity-hook", "PostToolUse"],
    input=b'{"conversationId":"eof-partial","toolCall":{"name":"view_file"',
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=2.0,
)
assert proc_eof.returncode == 0 and proc_eof.stdout == b"{}\n" and proc_eof.stderr == b"", (proc_eof.returncode, proc_eof.stdout, proc_eof.stderr)

# B. Chunked delayed stdin (< 120ms production chunkTimeoutMs) delivers full event cleanly.
# Retry only if host scheduling stalled past 100ms (approaching the 120ms production deadline).
chunk_ok = False
for attempt in range(1, 4):
    proc_chunk = subprocess.Popen(
        [script, "--claude-hook"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc_chunk.stdin is not None
    t_chunk = time.monotonic()
    try:
        proc_chunk.stdin.write(b'{"hook_event_name":"PreToolUse","session_id":"chunk-live",')
        proc_chunk.stdin.flush()
        time.sleep(0.015)
        proc_chunk.stdin.write(b'"tool_name":"Read","tool_use_id":"ch1"}')
        proc_chunk.stdin.flush()
        proc_chunk.stdin.close()
    except BrokenPipeError as exc:
        gap_ms = (time.monotonic() - t_chunk) * 1000.0
        try:
            proc_chunk.stdin.close()
        except OSError:
            pass
        out_c, err_c = proc_chunk.communicate(timeout=2.5)
        if gap_ms >= 100.0 and attempt < 3:
            continue
        raise AssertionError(
            f"chunked stdin BrokenPipeError on attempt {attempt} after {gap_ms:.1f}ms "
            f"(rc={proc_chunk.returncode}, out={out_c!r}, err={err_c!r}): {exc}"
        ) from exc
    out_c, err_c = proc_chunk.communicate(timeout=2.5)
    assert proc_chunk.returncode == 0 and out_c == b"" and err_c == b"", (proc_chunk.returncode, out_c, err_c)
    chunk_ok = True
    break
assert chunk_ok

# C. Broken stdout pipe (reader closes stdout before StageHelper writes "{}\n") exits 0, never signal 13 (141/-13)
proc_broken = subprocess.Popen(
    [script, "--antigravity-hook", "Stop"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
assert proc_broken.stdout is not None and proc_broken.stdin is not None
proc_broken.stdout.close()
proc_broken.stdin.write(b'{"conversationId":"broken-out"}')
proc_broken.stdin.flush()
proc_broken.stdin.close()
err_b = proc_broken.stderr.read() if proc_broken.stderr is not None else b""
rc_b = proc_broken.wait(timeout=2.0)
assert rc_b == 0 and err_b == b"", (rc_b, err_b)
PY

# Cursor hooks (beforeSubmitPrompt via stdin & argv)
CURSOR_OUT="$(printf '%s' '{"hook_event_name":"beforeSubmitPrompt","conversation_id":"cu1","workspace_roots":["/tmp/w/cursor-repo"]}' | "${NOTIFY_SCRIPT}" --cursor-hook)"
if [[ "${CURSOR_OUT}" != '{"continue": true}' ]]; then
  echo "ERROR: cursor beforeSubmitPrompt must output {\"continue\": true}, got: ${CURSOR_OUT}" >&2
  exit 1
fi
test "$(printf '%s' '{"hook_event_name":"postToolUse","conversation_id":"cu1","tool_name":"grep"}' | "${NOTIFY_SCRIPT}" --cursor-hook)" = "{}"
test "$(printf '%s' '{"hook_event_name":"preCompact","conversation_id":"cu1"}' | "${NOTIFY_SCRIPT}" --cursor-hook)" = "{}"
test "$(printf '%s' '{"hook_event_name":"stop","conversation_id":"cu1"}' | "${NOTIFY_SCRIPT}" --cursor-hook)" = "{}"

# Gemini CLI hooks (structured ToolPermission notification)
for g_json in \
  '{"hook_event_name":"BeforeAgent","session_id":"g1"}' \
  '{"hook_event_name":"BeforeTool","session_id":"g1","tool_name":"read_file"}' \
  '{"hook_event_name":"AfterTool","session_id":"g1","tool_name":"write_file"}' \
  '{"hook_event_name":"PreCompress","session_id":"g1"}' \
  '{"hook_event_name":"Notification","session_id":"g1","notification_type":"ToolPermission"}' \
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
printf '%s' '{"event":{"id":"oc-ev-1","type":"permission.asked","properties":{"sessionID":"o1"}}}' | "${NOTIFY_SCRIPT}" --opencode-hook
printf '%s' '{"event":{"id":"oc-ev-2","type":"session.idle","properties":{"sessionID":"o1"}}}' | "${NOTIFY_SCRIPT}" --opencode-hook

echo "==> [4/5] Asserting captured v2 HTTP requests, auth, forbidden fields, statelessness, and host guards"

python3 - "${REQUEST_LOG}" "${EXPECTED_TOKEN}" "${MOCK_PORT}" "${FAKE_HOME}" <<'PY'
import json, os, sys

log_file, expected_token, mock_port, fake_home = sys.argv[1:5]
rows = [json.loads(line) for line in open(log_file, encoding="utf-8") if line.strip()]
assert rows, "No HTTP requests captured"

FORBIDDEN_FIELDS = {
    "prompt", "message", "last_assistant_message", "last-assistant-message",
    "transcript", "tool_input", "tool_output", "args", "arguments",
    "stdout", "stderr", "cwd", "full_path", "env", "command",
    "token", "authorization", "api_key", "secret",
}

for i, r in enumerate(rows):
    assert r["host"] == f"127.0.0.1:{mock_port}", f"Row {i} bad Host: {r['host']!r}"
    assert r["auth"] == f"Bearer {expected_token}", f"Row {i} bad auth"
    assert r["content_type"] == "application/json", f"Row {i} bad content type"
    if r["path"] == "/event":
        b = r["body"]
        assert b.get("v") == 2, f"Row {i} missing v=2: {b}"
        assert b.get("type") == "agent.status", f"Row {i} bad type: {b}"
        assert b.get("source") in ("hook", "orca"), f"Row {i} bad source: {b}"
        assert isinstance(b.get("event_id"), str) and 1 <= len(b["event_id"]) <= 128, b
        assert isinstance(b.get("occurred_at_ms"), int) and b["occurred_at_ms"] > 0, b
        leaked = FORBIDDEN_FIELDS & set(b.keys())
        assert not leaked, f"Row {i} leaked forbidden fields {leaked}: {b}"
        if "display_name" in b:
            assert len(b["display_name"]) <= 48, b["display_name"]
        if "cwd_basename" in b:
            assert "/" not in b["cwd_basename"] and "\\" not in b["cwd_basename"] and b["cwd_basename"] not in (".", ".."), b
        if "host_bundle" in b:
            assert "." in b["host_bundle"], f"Non-bundle host_bundle leaked: {b['host_bundle']!r}"
        # Never leak raw secret strings from test inputs.
        serialized = json.dumps(b)
        for secret in ("SECRET_PROMPT_SHOULD_NOT_BE_SENT", "SECRET_APPROVAL_TEXT", "SECRET_CODEX_REPLY"):
            assert secret not in serialized, f"Row {i} leaked secret text"

# No turn files should be created under fake HOME or TMPDIR.
assert not os.path.exists(os.path.join(fake_home, ".local/share/orca-pet-stage/turns"))

def events(**pred):
    return [r["body"] for r in rows if r["path"] == "/event" and all(r["body"].get(k) == v for k, v in pred.items())]

# Legacy CLI alias & Orca namespace & external isolation
cli_claude = events(harness="claude-code", connection_id="conn-cli-1")
assert len(cli_claude) == 1
assert cli_claude[0]["source"] == "hook" and "bot" not in cli_claude[0]
assert cli_claude[0]["cwd_basename"] == "project-alpha" and cli_claude[0]["tool_count"] == 3
assert "host_bundle" not in cli_claude[0] or cli_claude[0]["host_bundle"] != "claude-code"

orca_ev = events(harness="orca", event_id="evt-orca-1")
assert len(orca_ev) == 1
assert orca_ev[0]["source"] == "orca" and orca_ev[0]["bot"] == "reviewer-bot"
assert orca_ev[0]["session_id"] == "orca-s1" and orca_ev[0]["parent_session_id"] == "orca-root"
assert orca_ev[0]["occurred_at_ms"] == 1766179010123 and orca_ev[0]["seq"] == 7

ext_ev = events(harness="external")
assert len(ext_ev) == 1 and "bot" not in ext_ev[0] and ext_ev[0]["state"] == "done"

say_ev = events(harness="deepseek-harness", session_id="say-sess", bubble_source="agent_say")
assert len(say_ev) == 1, say_ev
assert say_ev[0]["summary"] == "主人，全部收工了" and say_ev[0]["state"] == "working", say_ev
assert say_ev[0]["turn_id"] == "say-turn", say_ev

assert any(r["path"] == "/bubble" and r["body"].get("bot") == "agent-beta" and r["body"].get("text") == "Ping" and r["body"].get("durationSec") == 5.0 for r in rows)
handoffs = [r["body"] for r in rows if r["path"] == "/interaction"]
assert len(handoffs) == 1 and handoffs[0]["fromBot"] == "agent-alpha" and handoffs[0]["toBot"] == "agent-beta"
assert "\n" not in handoffs[0]["summary"] and len(handoffs[0]["summary"]) <= 80

# Claude hook checks
c1 = events(harness="claude-code", session_id="c1")
assert [b.get("activity") for b in c1[:5]] == ["coding", "running_cmd", "reading", "searching", "compacting"], c1[:5]
assert c1[0]["event_id"] == "ev-c1-1" and c1[0]["connection_id"] == "conn-claude" and c1[0]["cwd_basename"] == "repo-c" and c1[0]["call_id"] == "u1"
for ask_ev in c1[5:8]:
    assert ask_ev["state"] == "asking" and ask_ev["activity"] == "asking", ask_ev

assert not events(harness="claude-code", session_id="c-ambig"), "Ambiguous Notification must not synthesize asking"
ask_post = events(harness="claude-code", session_id="c-ask-done")
assert len(ask_post) == 1 and ask_post[0]["state"] == "working" and ask_post[0]["activity"] == "thinking"

nosess = events(harness="claude-code", event_id="ev-nosess")
assert len(nosess) == 1 and "session_id" not in nosess[0] and nosess[0]["connection_id"] == "conn-nosess"

# Statelessness: 8 tool calls do NOT synthesize tool_count or big_task/proud
c8_stop = [b for b in events(harness="claude-code", session_id="c8") if b["state"] == "done"]
assert len(c8_stop) == 1 and "tool_count" not in c8_stop[0] and "big_task" not in c8_stop[0] and c8_stop[0].get("activity") != "proud", c8_stop

cf = events(harness="claude-code", session_id="cf")
assert len(cf) == 1 and cf[0]["state"] == "failed" and cf[0]["outcome"] == "failure"

# SSH ambiguity suppresses host metadata completely
ssh_ev = events(harness="claude-code", session_id="ssh1")
assert len(ssh_ev) == 1 and "host_bundle" not in ssh_ev[0] and "host_pid" not in ssh_ev[0] and "host_started_at" not in ssh_ev[0], ssh_ev

# Codex checks
codex_legacy = events(harness="codex", session_id="codex-th1")
assert len(codex_legacy) == 1 and codex_legacy[0]["turn_id"] == "codex-tu1" and codex_legacy[0]["cwd_basename"] == "codex-proj" and codex_legacy[0]["state"] == "done"
assert any(b.get("harness") == "codex" and b.get("session_id") == "x1" and b.get("activity") == "coding" and b.get("connection_id") == "conn-codex" for b in events())
assert any(b.get("harness") == "codex" and b.get("session_id") == "x1" and b.get("state") == "asking" and b.get("activity") == "asking" for b in events())
assert any(b.get("harness") == "codex" and b.get("session_id") == "x9" and b.get("state") == "failed" for b in events())

# Antigravity: noise tool ignored, invocationNum -> seq, cancel/error outcomes, unclosed pipe
ag1 = events(harness="antigravity", session_id="ag1")
assert len(ag1) == 3, ag1
assert [b.get("seq") for b in ag1[:2]] == [0, 2], ag1
assert ag1[1]["call_id"] == "ag-cmd-1" and ag1[1]["activity"] == "running_cmd"
assert ag1[2]["state"] == "done" and ag1[2]["outcome"] == "success"
assert events(harness="antigravity", session_id="ag-cancel")[0]["state"] == "idle"
assert events(harness="antigravity", session_id="ag-cancel")[0]["outcome"] == "cancellation"
assert events(harness="antigravity", session_id="ag-err")[0]["state"] == "failed"
assert events(harness="antigravity", session_id="ag-err")[0]["outcome"] == "failure"
assert not events(harness="antigravity", session_id="eof-partial"), "Early-EOF partial JSON must not emit event"
assert any(b.get("harness") == "claude-code" and b.get("session_id") == "chunk-live" and b.get("activity") == "reading" and b.get("call_id") == "ch1" for b in events()), "Missing chunked live stdin event"
assert any(b.get("harness") == "antigravity" and b.get("session_id") == "pipe1" and b.get("activity") == "reading" for b in events())

# Cursor, Gemini, DSH, OpenCode
cu1 = events(harness="cursor", session_id="cu1")
assert [b.get("activity") for b in cu1[:3]] == ["thinking", "reading", "compacting"] and cu1[0]["cwd_basename"] == "cursor-repo"
g1 = events(harness="gemini-cli", session_id="g1")
assert [b.get("activity") for b in g1[:5]] == ["thinking", "reading", "coding", "compacting", "asking"]
assert any(b.get("harness") == "deepseek-harness" and b.get("session_id") == "d1" and b.get("activity") == "searching" for b in events())
oc1 = events(harness="opencode", session_id="o1")
assert any(b.get("activity") == "running_cmd" and b.get("call_id") == "oc1" for b in oc1)
assert any(b.get("event_id") == "oc-ev-1" and b.get("state") == "asking" for b in oc1)
assert any(b.get("event_id") == "oc-ev-2" and b.get("state") == "done" for b in oc1)

print(f"   Captured and verified {len(rows)} v2/legacy HTTP requests cleanly.")
PY

echo "==> [5/5] Testing integrate-tools.py across all 7 tools in isolated fake HOME"

IT_HOME="${WORK_DIR}/integrate-home"
mkdir -p \
  "${IT_HOME}/.claude" \
  "${IT_HOME}/.codex" \
  "${IT_HOME}/.gemini/config" \
  "${IT_HOME}/.cursor" \
  "${IT_HOME}/.config/opencode"

SKIP_OUT="$(PATH="/usr/bin:/bin" python3 "${INTEGRATE_SCRIPT}" install all --home "${IT_HOME}" --notify-script "${NOTIFY_SCRIPT}")"
grep -q "\[skip\] dsh:" <<< "${SKIP_OUT}"
grep -q "\[skip\] gemini:" <<< "${SKIP_OUT}"

DANGLING_HOME="${WORK_DIR}/dangling-home"
mkdir -p "${DANGLING_HOME}/.claude"
ln -s "${WORK_DIR}/does-not-exist.json" "${DANGLING_HOME}/.claude/settings.json"
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${DANGLING_HOME}" --notify-script "${NOTIFY_SCRIPT}" >/dev/null 2>&1; then
  echo "ERROR: dangling symlink should have been refused" >&2
  exit 1
fi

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
    "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo user-claude"}]}]}
}, 0o600)
seed(".codex/hooks.json", {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo user-codex"}]}]}}, 0o640)
seed(".gemini/config/hooks.json", {"user-custom-key": {"PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": "echo user-ag"}]}]}}, 0o600)
seed(".cursor/hooks.json", {"version": 1, "hooks": {"stop": [{"command": "echo user-cursor", "timeout": 1}]}}, 0o644)
seed(".gemini/settings.json", {"theme": "Default", "hooks": {"BeforeTool": [{"matcher": ".*", "hooks": [{"name": "user-gemini", "type": "command", "command": "echo user-g"}]}]}}, 0o600)
seed(".dsh/hooks.json", {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo user-dsh"}]}]}}, 0o600)
PY

mkdir -p "${WORK_DIR}/orig"
cp "${IT_HOME}/.claude/settings.json" "${WORK_DIR}/orig/claude.json"
cp "${IT_HOME}/.codex/hooks.json" "${WORK_DIR}/orig/codex.json"
cp "${IT_HOME}/.gemini/config/hooks.json" "${WORK_DIR}/orig/antigravity.json"
cp "${IT_HOME}/.cursor/hooks.json" "${WORK_DIR}/orig/cursor.json"
cp "${IT_HOME}/.gemini/settings.json" "${WORK_DIR}/orig/gemini.json"
cp "${IT_HOME}/.dsh/hooks.json" "${WORK_DIR}/orig/dsh.json"

python3 "${INTEGRATE_SCRIPT}" --home "${IT_HOME}" --dry-run install all --notify-script "${NOTIFY_SCRIPT}" >/dev/null
cmp -s "${IT_HOME}/.claude/settings.json" "${WORK_DIR}/orig/claude.json"
if compgen -G "${IT_HOME}/.claude/settings.json.bak.*" >/dev/null; then
  echo "ERROR: --dry-run created a backup file" >&2
  exit 1
fi

python3 "${INTEGRATE_SCRIPT}" --home "${IT_HOME}" install all --notify-script "${NOTIFY_SCRIPT}" >/dev/null
IDEMP_OUT="$(python3 "${INTEGRATE_SCRIPT}" install all --home "${IT_HOME}" --notify-script "${NOTIFY_SCRIPT}")"
python3 - "${IT_HOME}" "${WORK_DIR}/orig" "${IDEMP_OUT}" "${INTEGRATE_SCRIPT}" "${NOTIFY_SCRIPT}" <<'PY'
import json, os, pathlib, stat, subprocess, sys

home = pathlib.Path(sys.argv[1])
orig = pathlib.Path(sys.argv[2])
idemp_out = sys.argv[3]
integrate = sys.argv[4]
notify = sys.argv[5]

for tool in ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode"):
    assert f"[unchanged] {tool}:" in idemp_out, f"Expected unchanged for {tool}, got:\n{idemp_out}"

st_raw = subprocess.check_output(["python3", integrate, "status", "--json", "--home", str(home), "--notify-script", notify], text=True)
st = json.loads(st_raw)
by_tool = {r["tool"]: r for r in st["tools"]}
for tool in ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode"):
    assert by_tool[tool]["installed"] is True, f"{tool} not marked installed"

claude_path = home / ".claude/settings.json"
claude_baks = list((home / ".claude").glob("settings.json.bak.*"))
assert len(claude_baks) == 1
assert stat.S_IMODE(os.lstat(claude_path).st_mode) == 0o600
assert stat.S_IMODE(os.lstat(claude_baks[0]).st_mode) == 0o600
assert stat.S_IMODE(os.lstat(home / ".codex/hooks.json").st_mode) == 0o640
assert stat.S_IMODE(os.lstat(home / ".cursor/hooks.json").st_mode) == 0o644

oc_path = home / ".config/opencode/plugins/orca-pet-stage.js"
assert oc_path.exists() and "orca-pet-stage" in oc_path.read_text()

subprocess.check_call(["python3", integrate, "uninstall", "all", "--home", str(home), "--notify-script", notify], stdout=subprocess.DEVNULL)
st_after = json.loads(subprocess.check_output(["python3", integrate, "status", "--json", "--home", str(home), "--notify-script", notify], text=True))
assert all(not r["installed"] for r in st_after["tools"])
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
