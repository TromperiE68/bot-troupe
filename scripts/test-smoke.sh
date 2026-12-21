#!/usr/bin/env bash
set -euo pipefail

# Fully offline, strictly isolated tests for scripts/smoke.sh.
# Uses an ephemeral loopback HTTP server (random free port != 19882), real ad-hoc
# signed stub Mach-O binaries, temporary fake HOME/paths, and mock orca/launchctl.
# Never touches real HOME, live port 19882, shared LaunchAgents, or real Orca plugins.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE_SH="${SCRIPT_DIR}/smoke.sh"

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

TMP_BASE="$(normalize_path "${TMPDIR:-/tmp}")"
[[ -n "${TMP_BASE}" ]] || TMP_BASE="/tmp"
WORK_DIR="$(mktemp -d "${TMP_BASE}/ai-pet-stage-smoke-test.XXXXXX")"
chmod 700 "${WORK_DIR}"

MOCK_PID=""
cleanup() {
  if [[ -n "${MOCK_PID}" ]]; then
    kill "${MOCK_PID}" >/dev/null 2>&1 || true
    wait "${MOCK_PID}" >/dev/null 2>&1 || true
  fi
  chmod -R u+rwX "${WORK_DIR}" >/dev/null 2>&1 || true
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

FAKE_HOME="${WORK_DIR}/fake-home"
INSTALL_ROOT="${WORK_DIR}/install-root"
APP_DIR="${INSTALL_ROOT}/OrcaPetStage.app"
BIN_DIR="${INSTALL_ROOT}/bin"
PLIST_DIR="${WORK_DIR}/LaunchAgents"
TOKEN_FILE="${INSTALL_ROOT}/auth.token"
CONFIG_FILE="${WORK_DIR}/config/config.json"
STATE_FILE="${INSTALL_ROOT}/state.json"
MOCK_ORCA_DIR="${WORK_DIR}/mock-orca-bin"
LOCK_FILE="${WORK_DIR}/plugins.lock.json"
MOCK_LOG="${WORK_DIR}/requests.jsonl"
MOCK_MODE_FILE="${WORK_DIR}/mock.mode"
PORT_FILE="${WORK_DIR}/mock.port"
EMPTY_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
AUTH_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"

mkdir -p \
  "${FAKE_HOME}" \
  "${APP_DIR}/Contents/MacOS" \
  "${BIN_DIR}" \
  "${PLIST_DIR}" \
  "$(dirname "${CONFIG_FILE}")" \
  "${MOCK_ORCA_DIR}"
chmod 700 "${WORK_DIR}" "${FAKE_HOME}" "${INSTALL_ROOT}" "${BIN_DIR}" "${PLIST_DIR}" "$(dirname "${CONFIG_FILE}")" "${MOCK_ORCA_DIR}"

printf '%s\n' "${AUTH_TOKEN}" > "${TOKEN_FILE}"
chmod 600 "${TOKEN_FILE}"
printf '{"schemaVersion":2,"displayMode":"follow"}\n' > "${CONFIG_FILE}"
printf '{"schemaVersion":2,"placements":{}}\n' > "${STATE_FILE}"
chmod 600 "${CONFIG_FILE}" "${STATE_FILE}"
printf 'v2\n' > "${MOCK_MODE_FILE}"
: > "${MOCK_LOG}"

# Build minimal real Mach-O stubs and ad-hoc sign inside-out so codesign --verify passes.
STUB_C="${WORK_DIR}/stub.c"
cat > "${STUB_C}" <<'C'
int main(void) { return 0; }
C
if command -v clang >/dev/null 2>&1; then
  clang -O0 "${STUB_C}" -o "${APP_DIR}/Contents/MacOS/OrcaPetStage"
  clang -O0 "${STUB_C}" -o "${BIN_DIR}/StageHelper"
else
  STUB_SWIFT="${WORK_DIR}/stub.swift"
  printf 'import Foundation\n' > "${STUB_SWIFT}"
  swiftc "${STUB_SWIFT}" -o "${APP_DIR}/Contents/MacOS/OrcaPetStage"
  swiftc "${STUB_SWIFT}" -o "${BIN_DIR}/StageHelper"
fi
cat > "${BIN_DIR}/notify-stage.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod 755 "${APP_DIR}/Contents/MacOS/OrcaPetStage" "${BIN_DIR}/StageHelper" "${BIN_DIR}/notify-stage.sh"

cat > "${APP_DIR}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key><string>AI Pet Stage</string>
  <key>CFBundleName</key><string>AI Pet Stage</string>
  <key>CFBundleExecutable</key><string>OrcaPetStage</string>
  <key>CFBundleIdentifier</key><string>com.local.orca-pet-stage.test</string>
  <key>CFBundleShortVersionString</key><string>0.5.0</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict>
</plist>
PLIST
chmod 644 "${APP_DIR}/Contents/Info.plist"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - --options runtime "${BIN_DIR}/StageHelper" >/dev/null 2>&1
  codesign --force --sign - --options runtime "${APP_DIR}/Contents/MacOS/OrcaPetStage" >/dev/null 2>&1
  codesign --force --sign - --options runtime "${APP_DIR}" >/dev/null 2>&1
fi

# Clean KeepAlive=false LaunchAgent plist
cat > "${PLIST_DIR}/com.local.orca-pet-stage.test.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.local.orca-pet-stage.test</string>
  <key>ProgramArguments</key><array><string>${APP_DIR}/Contents/MacOS/OrcaPetStage</string></array>
  <key>RunAtLoad</key><false/>
  <key>KeepAlive</key><false/>
</dict>
</plist>
EOF
chmod 600 "${PLIST_DIR}/com.local.orca-pet-stage.test.plist"

# Mock orca CLI
cat > "${MOCK_ORCA_DIR}/orca" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" ]]; then
  if [[ "${MOCK_ORCA_LIST_FAIL:-0}" == "1" ]]; then
    echo "mock orca error" >&2
    exit 1
  fi
  echo "local.orca-pet-stage 0.5.0 enabled"
  exit 0
fi
exit 0
SH
chmod 755 "${MOCK_ORCA_DIR}/orca"

cat > "${LOCK_FILE}" <<JSON
{"plugins":{"local.orca-pet-stage":{"source":{"path":"${INSTALL_ROOT}/plugin"}}}}
JSON
chmod 600 "${LOCK_FILE}"

# Loopback mock HTTP server (supports dynamic modes via MOCK_MODE_FILE)
MOCK_SERVER_PY="${WORK_DIR}/mock_smoke_server.py"
MOCK_STDERR="${WORK_DIR}/mock_smoke_server.stderr"
cat > "${MOCK_SERVER_PY}" <<'PY'
import http.server, json, os, socketserver, sys

port_file, log_file, mode_file, token, fake_home = sys.argv[1:6]

class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _mode(self):
        with open(mode_file, encoding="utf-8") as fh:
            return fh.read().strip()

    def _log(self):
        with open(log_file, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"method": self.command, "path": self.path}) + "\n")

    def do_GET(self):
        self._log()
        mode = self._mode()
        if self.path == "/health":
            if mode == "health_500":
                return self._send(500, {"ok": False, "status": "error"})
            if mode == "health_bad_json":
                body = b"{broken"
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if mode == "health_leak_config":
                return self._send(200, {"ok": True, "status": "ok", "pid": os.getpid(), "config": {"enabled": True}})
            return self._send(200, {
                "ok": True,
                "status": "ok",
                "version": "0.5.0",
                "pid": os.getpid(),
                "enabled": True,
                "visible": True,
                "active_count": 1,
                "render_sleeping": False,
            })

        if self.path == "/state":
            auth = self.headers.get("Authorization", "")
            if mode == "state_no_401" and auth != f"Bearer {token}":
                return self._send(200, {"ok": True})
            if auth != f"Bearer {token}":
                return self._send(401, {"ok": False, "error": "unauthorized"})
            def v2_state():
                return {
                    "schema_version": 2,
                    "ok": True,
                    "runtime_state": "running",
                    "language": "en",
                    "visible": True,
                    "visibility_reason": "desktop",
                    "connected_harness_count": 2,
                    "total_active_sessions": 3,
                    "total_badge_count": 3,
                    "has_any_asking": False,
                    "orca_split_named_bots": True,
                    "first_run_onboarding_needed": False,
                    "orca_connection": {
                        "state": "not_connected",
                        "handshake_verified": False,
                    },
                    "harnesses": [
                        {
                            "harness": "orca",
                            "detected": True,
                            "connection": {
                                "state": "not_connected",
                                "handshake_verified": False,
                            },
                            "urgency": "idle",
                            "active_session_count": 0,
                            "badge_count": 0,
                            "pinned_always_visible": False,
                            "hidden": False,
                        }
                    ],
                    "diagnostics": {
                        "token_health": "healthy",
                        "uptime_sec": 12.3,
                        "pet_assets_count": 0,
                        "using_procedural_fallback": True,
                    },
                }

            if mode == "state_leak_home":
                payload = v2_state()
                payload["debug_path"] = fake_home
                return self._send(200, payload)
            if mode == "state_leak_prompt":
                payload = v2_state()
                payload["prompt"] = "should-never-leak"
                return self._send(200, payload)
            if mode == "state_v2_missing_conn":
                payload = v2_state()
                del payload["orca_connection"]
                return self._send(200, payload)
            if mode == "state_leak_cache":
                return self._send(200, {
                    "ok": True,
                    "version": "0.5.0",
                    "visible": True,
                    "active_count": 0,
                    "active_interactions": [],
                    "tts_cache": [],
                })
            if mode == "legacy_v1":
                return self._send(200, {
                    "ok": True,
                    "version": "0.4.0",
                    "visible": True,
                    "active_count": 2,
                    "active_interactions": [],
                })
            return self._send(200, v2_state())

        return self._send(404, {"ok": False, "error": "not_found"})

    def do_POST(self):
        self._log()
        return self._send(405, {"ok": False, "error": "write_not_allowed"})

    def log_message(self, fmt, *args):
        return

class LoopbackThreadingHTTPServer(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # Avoid socket.getfqdn("127.0.0.1") reverse-DNS stalls on CI runners.
        socketserver.TCPServer.server_bind(self)
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]

srv = LoopbackThreadingHTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
assert port != 19882
tmp = port_file + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    fh.write(str(port))
os.replace(tmp, port_file)
srv.serve_forever()
PY
python3 "${MOCK_SERVER_PY}" "${PORT_FILE}" "${MOCK_LOG}" "${MOCK_MODE_FILE}" "${AUTH_TOKEN}" "${FAKE_HOME}" </dev/null >/dev/null 2>"${MOCK_STDERR}" &
MOCK_PID=$!

for _ in $(seq 1 200); do
  [[ -s "${PORT_FILE}" ]] && break
  if ! kill -0 "${MOCK_PID}" 2>/dev/null; then
    break
  fi
  sleep 0.05
done
if [[ ! -s "${PORT_FILE}" ]]; then
  echo "ERROR: mock HTTP server failed to start (pid=${MOCK_PID})" >&2
  if [[ -s "${MOCK_STDERR}" ]]; then
    cat "${MOCK_STDERR}" >&2
  fi
  exit 1
fi
TEST_PORT="$(cat "${PORT_FILE}")"

run_smoke() {
  env \
    HOME="${FAKE_HOME}" \
    PATH="${1}" \
    ORCA_PET_STAGE_PORT="${TEST_PORT}" \
    ORCA_PET_STAGE_TOKEN_PATH="${TOKEN_FILE}" \
    ORCA_PET_STAGE_CONFIG_PATH="${CONFIG_FILE}" \
    ORCA_PET_STAGE_STATE_PATH="${STATE_FILE}" \
    ORCA_PET_STAGE_BIN_DIR="${BIN_DIR}" \
    ORCA_PET_STAGE_APP_PATH="${APP_DIR}" \
    ORCA_PET_STAGE_PLIST_DIR="${PLIST_DIR}" \
    ORCA_PET_STAGE_PLIST_LABEL="com.local.orca-pet-stage.test" \
    ORCA_PET_STAGE_PLUGINS_LOCK="${LOCK_FILE}" \
    ORCA_PET_STAGE_SKIP_LAUNCHCTL=1 \
    ORCA_PET_STAGE_SKIP_ORCA="${2:-0}" \
    ORCA_PET_STAGE_ORCA_BIN="${3:-}" \
    http_proxy="http://127.0.0.1:1" \
    https_proxy="http://127.0.0.1:1" \
    ALL_PROXY="socks5://127.0.0.1:1" \
    bash "${SMOKE_SH}"
}

assert_fail() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    echo "ERROR: Expected failure for: ${label}" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
echo "==> [1/7] Zero-Orca standalone mode passes (explicitly reports SKIPPED)"
# ---------------------------------------------------------------------------
# Use ORCA_PET_STAGE_SKIP_ORCA=1 to cover hosts where /Applications/Orca.app exists,
# and also verify real standalone fallback text when skipped.
OUT_SKIP="$(run_smoke "${EMPTY_PATH}" "1" "")"
grep -q "SKIPPED (ORCA_PET_STAGE_SKIP_ORCA=1)" <<< "${OUT_SKIP}"
grep -q "Orca plugin checks SKIPPED" <<< "${OUT_SKIP}"
grep -q "/state v2 OK" <<< "${OUT_SKIP}"

# Also verify legacy-v1 /state compatibility and zero mutating HTTP requests
printf 'legacy_v1\n' > "${MOCK_MODE_FILE}"
OUT_V1="$(run_smoke "${EMPTY_PATH}" "1" "")"
grep -q "/state legacy-v1 OK" <<< "${OUT_V1}"
printf 'v2\n' > "${MOCK_MODE_FILE}"

# ---------------------------------------------------------------------------
echo "==> [2/7] Mock Orca mode passes and rejects worktree provenance"
# ---------------------------------------------------------------------------
OUT_ORCA="$(run_smoke "${MOCK_ORCA_DIR}:${EMPTY_PATH}" "0" "${MOCK_ORCA_DIR}/orca")"
grep -q "local.orca-pet-stage 0.5.0 enabled" <<< "${OUT_ORCA}"
grep -q "Plugin source clean:" <<< "${OUT_ORCA}"

MOCK_ORCA_LIST_FAIL=1 assert_fail "orca plugin list failure" \
  run_smoke "${MOCK_ORCA_DIR}:${EMPTY_PATH}" "0" "${MOCK_ORCA_DIR}/orca"

BAD_WT_SEG="orca""/""workspaces"
cat > "${LOCK_FILE}" <<JSON
{"plugins":{"local.orca-pet-stage":{"source":{"path":"/tmp/${BAD_WT_SEG}/tmp-wt/plugin"}}}}
JSON
assert_fail "worktree plugin provenance" \
  run_smoke "${MOCK_ORCA_DIR}:${EMPTY_PATH}" "0" "${MOCK_ORCA_DIR}/orca"
cat > "${LOCK_FILE}" <<JSON
{"plugins":{"local.orca-pet-stage":{"source":{"path":"${INSTALL_ROOT}/plugin"}}}}
JSON

# ---------------------------------------------------------------------------
echo "==> [3/7] Token permission (0644) and symlink guards fail"
# ---------------------------------------------------------------------------
chmod 644 "${TOKEN_FILE}"
assert_fail "token mode 0644" run_smoke "${EMPTY_PATH}" "1" ""
chmod 600 "${TOKEN_FILE}"

SYM_TOKEN="${WORK_DIR}/sym.token"
ln -s "${TOKEN_FILE}" "${SYM_TOKEN}"
assert_fail "symlinked token" env \
  HOME="${FAKE_HOME}" PATH="${EMPTY_PATH}" \
  ORCA_PET_STAGE_PORT="${TEST_PORT}" ORCA_PET_STAGE_TOKEN_PATH="${SYM_TOKEN}" \
  ORCA_PET_STAGE_CONFIG_PATH="${CONFIG_FILE}" ORCA_PET_STAGE_STATE_PATH="${STATE_FILE}" \
  ORCA_PET_STAGE_BIN_DIR="${BIN_DIR}" ORCA_PET_STAGE_APP_PATH="${APP_DIR}" \
  ORCA_PET_STAGE_PLIST_DIR="${PLIST_DIR}" ORCA_PET_STAGE_PLIST_LABEL="com.local.orca-pet-stage.test" \
  ORCA_PET_STAGE_SKIP_LAUNCHCTL=1 ORCA_PET_STAGE_SKIP_ORCA=1 \
  bash "${SMOKE_SH}"

# ---------------------------------------------------------------------------
echo "==> [4/7] Missing or symlinked StageHelper / notify-stage.sh fail"
# ---------------------------------------------------------------------------
mv "${BIN_DIR}/StageHelper" "${WORK_DIR}/StageHelper.saved"
assert_fail "missing StageHelper" run_smoke "${EMPTY_PATH}" "1" ""
ln -s "${WORK_DIR}/StageHelper.saved" "${BIN_DIR}/StageHelper"
assert_fail "symlinked StageHelper" run_smoke "${EMPTY_PATH}" "1" ""
rm -f "${BIN_DIR}/StageHelper"
mv "${WORK_DIR}/StageHelper.saved" "${BIN_DIR}/StageHelper"

mv "${BIN_DIR}/notify-stage.sh" "${WORK_DIR}/notify-stage.sh.saved"
assert_fail "missing notify-stage.sh" run_smoke "${EMPTY_PATH}" "1" ""
ln -s "${WORK_DIR}/notify-stage.sh.saved" "${BIN_DIR}/notify-stage.sh"
assert_fail "symlinked notify-stage.sh" run_smoke "${EMPTY_PATH}" "1" ""
rm -f "${BIN_DIR}/notify-stage.sh"
mv "${WORK_DIR}/notify-stage.sh.saved" "${BIN_DIR}/notify-stage.sh"

mv "${APP_DIR}/Contents/MacOS/OrcaPetStage" "${WORK_DIR}/OrcaPetStage.saved"
assert_fail "missing app executable" run_smoke "${EMPTY_PATH}" "1" ""
ln -s "${WORK_DIR}/OrcaPetStage.saved" "${APP_DIR}/Contents/MacOS/OrcaPetStage"
assert_fail "symlinked app executable" run_smoke "${EMPTY_PATH}" "1" ""
rm -f "${APP_DIR}/Contents/MacOS/OrcaPetStage"
mv "${WORK_DIR}/OrcaPetStage.saved" "${APP_DIR}/Contents/MacOS/OrcaPetStage"

# ---------------------------------------------------------------------------
echo "==> [5/7] Legacy KeepAlive=true plist fails with migration guidance"
# ---------------------------------------------------------------------------
cat > "${PLIST_DIR}/com.local.orca-pet-stage.legacy.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.local.orca-pet-stage.legacy</string>
  <key>ProgramArguments</key><array><string>${APP_DIR}/Contents/MacOS/OrcaPetStage</string></array>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
chmod 600 "${PLIST_DIR}/com.local.orca-pet-stage.legacy.plist"
KA_ERR="$(run_smoke "${EMPTY_PATH}" "1" "" 2>&1 || true)"
grep -q "Legacy KeepAlive detected" <<< "${KA_ERR}"
assert_fail "legacy KeepAlive=true plist" run_smoke "${EMPTY_PATH}" "1" ""
rm -f "${PLIST_DIR}/com.local.orca-pet-stage.legacy.plist"

# ---------------------------------------------------------------------------
echo "==> [6/7] Bad /health, leaked fields, and non-401 unauth /state fail"
# ---------------------------------------------------------------------------
for bad_mode in health_500 health_bad_json health_leak_config state_no_401 state_leak_home state_leak_prompt state_v2_missing_conn state_leak_cache; do
  printf '%s\n' "${bad_mode}" > "${MOCK_MODE_FILE}"
  assert_fail "mock mode ${bad_mode}" run_smoke "${EMPTY_PATH}" "1" ""
done
printf 'v2\n' > "${MOCK_MODE_FILE}"

# ---------------------------------------------------------------------------
echo "==> [7/7] Trailing-slash TMPDIR & env vars pass, and zero write HTTP requests sent"
# ---------------------------------------------------------------------------
SLASH_TMP="${WORK_DIR}/slash-tmp/"
mkdir -p "${SLASH_TMP}"
TMPDIR="${SLASH_TMP}" env \
  HOME="${FAKE_HOME}/" \
  PATH="${MOCK_ORCA_DIR}:${EMPTY_PATH}" \
  ORCA_PET_STAGE_PORT="${TEST_PORT}" \
  ORCA_PET_STAGE_TOKEN_PATH="${TOKEN_FILE}/" \
  ORCA_PET_STAGE_CONFIG_PATH="${CONFIG_FILE}/" \
  ORCA_PET_STAGE_STATE_PATH="${STATE_FILE}/" \
  ORCA_PET_STAGE_BIN_DIR="${BIN_DIR}//" \
  ORCA_PET_STAGE_APP_PATH="${APP_DIR}/" \
  ORCA_PET_STAGE_PLIST_DIR="${PLIST_DIR}//" \
  ORCA_PET_STAGE_PLIST_LABEL="com.local.orca-pet-stage.test" \
  ORCA_PET_STAGE_PLUGINS_LOCK="${LOCK_FILE}/" \
  ORCA_PET_STAGE_SKIP_LAUNCHCTL=1 \
  ORCA_PET_STAGE_ORCA_BIN="${MOCK_ORCA_DIR}/orca" \
  bash "${SMOKE_SH}" >/dev/null

NO_SLASH_TMP="${WORK_DIR}/noslash-tmp"
mkdir -p "${NO_SLASH_TMP}"
TMPDIR="${NO_SLASH_TMP}" run_smoke "${EMPTY_PATH}" "1" "" >/dev/null

# Verify smoke.sh strictly issued read-only GET requests only.
python3 - "${MOCK_LOG}" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert rows, "No HTTP requests captured"
for r in rows:
    assert r["method"] == "GET", f"smoke.sh must be strictly read-only, saw {r}"
    assert r["path"] in ("/health", "/state"), f"Unexpected path requested by smoke.sh: {r}"
print(f"   Read-only audit OK: {len(rows)} GET request(s), 0 mutating request(s).")
PY

echo "✅ All smoke.sh offline isolation tests passed."
