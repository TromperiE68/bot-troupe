#!/usr/bin/env bash
set -euo pipefail

# Fully offline, isolated tests for scripts/integrate-tools.py covering:
# - All 7 tools (formats, preservation, tool-specific limits, permissions)
# - Default stable path (~/.local/share/orca-pet-stage/bin/notify-stage.sh)
# - Preview redacted unified diff (home prefix & secrets redacted)
# - Legacy clone migration + simulated clone removal + executing hook command
# - Spaces & apostrophe in HOME
# - Idempotency, generation rotation on disconnect/reconnect
# - Conflict refusals (duplicate keys, shell chaining, foreign OpenCode JS, bad JSON)
# - Symlink, dangling symlink, parent symlink, hardlink, writable-mode rejections
# - --expected-sha256 TOCTOU guard and backup/restore
# - Optional temp-copy cross-test against commit 719fc78's StageHelper & test-tools.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
INTEGRATE_SCRIPT="${SCRIPT_DIR}/integrate-tools.py"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/orca-pet-install-test.XXXXXX")"
cleanup() {
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT
chmod 700 "${WORK_DIR}"

# Build fake home with spaces and apostrophe to verify quoting safety.
FAKE_HOME="${WORK_DIR}/user 'home' test"
STABLE_BIN="${FAKE_HOME}/.local/share/orca-pet-stage/bin"
mkdir -p "${STABLE_BIN}"
chmod 700 "${FAKE_HOME}"

cat > "${STABLE_BIN}/notify-stage.sh" <<'SH'
#!/usr/bin/env bash
printf 'CALLED:%s\n' "$*"
SH
cat > "${STABLE_BIN}/StageHelper" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod 755 "${STABLE_BIN}/notify-stage.sh" "${STABLE_BIN}/StageHelper"

echo "==> [1/7] Default path must NOT point to clone directory and refuses missing helper"
EMPTY_HOME="${WORK_DIR}/empty-home"
mkdir -p "${EMPTY_HOME}/.claude"
chmod 700 "${EMPTY_HOME}" "${EMPTY_HOME}/.claude"
DEFAULT_STATUS="$(python3 "${INTEGRATE_SCRIPT}" status --json --home "${EMPTY_HOME}")"
python3 - "${DEFAULT_STATUS}" "${EMPTY_HOME}" "${SCRIPT_DIR}" <<'PY'
import json, os, sys
st = json.loads(sys.argv[1])
home = os.path.realpath(sys.argv[2])
script_dir = os.path.realpath(sys.argv[3])
expected = os.path.join(home, ".local/share/orca-pet-stage/bin/notify-stage.sh")
assert st["notify_script"] == expected, f"Expected stable default {expected}, got {st['notify_script']}"
assert not st["notify_script"].startswith(script_dir), "Must never default to clone scripts dir!"
PY
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${EMPTY_HOME}" >/dev/null 2>&1; then
  echo "ERROR: install without --notify-script should fail when stable helper is missing" >&2
  exit 1
fi

echo "==> [2/7] All 7 tools: separation, preview redaction, install, idempotency, disconnect & reconnect"
mkdir -p \
  "${FAKE_HOME}/.claude" \
  "${FAKE_HOME}/.codex" \
  "${FAKE_HOME}/.gemini/config" \
  "${FAKE_HOME}/.cursor" \
  "${FAKE_HOME}/.config/opencode"

# Only ~/.gemini/config exists -> gemini must be skipped by 'install all'.
SKIP_OUT="$(PATH="/usr/bin:/bin" python3 "${INTEGRATE_SCRIPT}" install all --home "${FAKE_HOME}")"
grep -q "\[skip\] gemini:" <<< "${SKIP_OUT}"
grep -q "\[skip\] dsh:" <<< "${SKIP_OUT}"

# Seed configs including secrets for redaction check, custom modes, and Codex config.toml.
mkdir -p "${FAKE_HOME}/.dsh"
python3 - "${FAKE_HOME}" <<'PY'
import json, os, pathlib, sys
home = pathlib.Path(sys.argv[1])

def seed(rel, obj, mode):
    p = home / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    os.chmod(p, mode)

seed(".claude/settings.json", {
    "env": {
        "API_KEY": "sk-secret-do-not-leak-999",
        "AUTH": "Bearer eyJ.secret.token",
        "GH_TOKEN": "ghp_secretvalue123456"
    },
    "hooks": {
        "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo orca-pet-stage keep-me"}]}]
    }
}, 0o600)
seed(".codex/hooks.json", {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo user-codex"}]}]}}, 0o640)
(home / ".codex/config.toml").write_text('model = "demo"\n', encoding="utf-8")
os.chmod(home / ".codex/config.toml", 0o600)
seed(".gemini/config/hooks.json", {"user-custom": {"PreToolUse": []}}, 0o600)
seed(".cursor/hooks.json", {"version": 1, "hooks": {"stop": [{"command": "echo user-cursor", "timeout": 1}]}}, 0o644)
seed(".gemini/settings.json", {"theme": "Default", "hooks": {}}, 0o600)
seed(".dsh/hooks.json", {"hooks": {}}, 0o600)
PY

# Save originals.
ORIG_DIR="${WORK_DIR}/orig"
mkdir -p "${ORIG_DIR}"
cp "${FAKE_HOME}/.claude/settings.json" "${ORIG_DIR}/claude.json"
cp "${FAKE_HOME}/.codex/hooks.json" "${ORIG_DIR}/codex.json"
cp "${FAKE_HOME}/.codex/config.toml" "${ORIG_DIR}/config.toml"
cp "${FAKE_HOME}/.gemini/config/hooks.json" "${ORIG_DIR}/ag.json"
cp "${FAKE_HOME}/.cursor/hooks.json" "${ORIG_DIR}/cursor.json"
cp "${FAKE_HOME}/.gemini/settings.json" "${ORIG_DIR}/gemini.json"
cp "${FAKE_HOME}/.dsh/hooks.json" "${ORIG_DIR}/dsh.json"

# Preview redacted diff (no writes, no backups).
PREV_JSON="$(python3 "${INTEGRATE_SCRIPT}" preview claude --home "${FAKE_HOME}" --json)"
python3 - "${PREV_JSON}" "${FAKE_HOME}" <<'PY'
import json, os, sys
data = json.loads(sys.argv[1])
home = os.path.realpath(sys.argv[2])
diff = data["results"][0]["diff"]
assert diff, "Expected non-empty diff"
assert home not in diff, f"Home leaked into diff:\n{diff}"
assert "sk-secret-do-not-leak-999" not in diff
assert "eyJ.secret.token" not in diff
assert "ghp_secretvalue123456" not in diff
assert "[REDACTED]" in diff
PY
cmp -s "${FAKE_HOME}/.claude/settings.json" "${ORIG_DIR}/claude.json"
if compgen -G "${FAKE_HOME}/.claude/settings.json.bak.*" >/dev/null; then
  echo "ERROR: preview created a backup" >&2
  exit 1
fi

# Install all 7 tools with default stable path.
python3 "${INTEGRATE_SCRIPT}" install all --home "${FAKE_HOME}" >/dev/null
cmp -s "${FAKE_HOME}/.codex/config.toml" "${ORIG_DIR}/config.toml"

# Idempotent second run reports unchanged and keeps same connection_id and 1 backup.
IDEMP_JSON="$(python3 "${INTEGRATE_SCRIPT}" install all --home "${FAKE_HOME}" --json)"
STATUS_JSON="$(python3 "${INTEGRATE_SCRIPT}" status --json --home "${FAKE_HOME}")"
python3 - "${FAKE_HOME}" "${IDEMP_JSON}" "${STATUS_JSON}" "${ORIG_DIR}" <<'PY'
import json, os, pathlib, shlex, stat, subprocess, sys
home = pathlib.Path(sys.argv[1])
idemp = json.loads(sys.argv[2])
status = json.loads(sys.argv[3])
by_tool = {r["tool"]: r for r in status["tools"]}

for tool in ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode"):
    row = by_tool[tool]
    assert row["installed"] is True, row
    # Disk inspection must NEVER report 'connected'.
    assert row["connection_state"] == "pending_handshake", row
    assert row["connection_id"], row
    res = next(r for r in idemp["results"] if r["tool"] == tool)
    assert res["action"] == "unchanged", res
    assert res["connection_id"] == row["connection_id"], res

assert by_tool["dsh"]["bridge_detected"] is False
assert not (home / ".dsh/node_modules").exists()
assert len(list((home / ".claude").glob("settings.json.bak.*"))) == 1
assert stat.S_IMODE(os.lstat(home / ".codex/hooks.json").st_mode) == 0o640
assert stat.S_IMODE(os.lstat(home / ".cursor/hooks.json").st_mode) == 0o644
for bak in (home / ".codex").glob("hooks.json.bak.*"):
    assert stat.S_IMODE(os.lstat(bak).st_mode) == 0o600
for bak in (home / ".cursor").glob("hooks.json.bak.*"):
    assert stat.S_IMODE(os.lstat(bak).st_mode) == 0o600

# Verify quoted command with spaces & apostrophe actually executes under /bin/sh -c!
claude = json.loads((home / ".claude/settings.json").read_text())
cmd = [h["command"] for g in claude["hooks"]["PreToolUse"] for h in g["hooks"] if "--claude-hook" in h["command"]][0]
out = subprocess.check_output(["/bin/sh", "-c", cmd], text=True)
assert f"--claude-hook --connection-id {by_tool['claude']['connection_id']}" in out, out
assert any(h.get("command") == "echo orca-pet-stage keep-me" for g in claude["hooks"]["PreToolUse"] for h in g["hooks"])

cursor = json.loads((home / ".cursor/hooks.json").read_text())
for ev in ("beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "preCompact", "stop"):
    ours = [x for x in cursor["hooks"][ev] if "--cursor-hook" in x.get("command", "")]
    assert len(ours) == 1 and ours[0]["failClosed"] is False and ours[0]["timeout"] == 2
PY

if command -v node >/dev/null 2>&1; then
  node --input-type=module --check < "${FAKE_HOME}/.config/opencode/plugins/orca-pet-stage.js"
  echo "   OpenCode plugin JS syntax check passed."
fi

# Disconnect + reconnect rotates connection_id.
OLD_CID="$(python3 - "${STATUS_JSON}" <<'PY'
import json, sys
rows = json.loads(sys.argv[1])["tools"]
print(next(r["connection_id"] for r in rows if r["tool"] == "claude"))
PY
)"
python3 "${INTEGRATE_SCRIPT}" disconnect claude --home "${FAKE_HOME}" >/dev/null
RECONN_JSON="$(python3 "${INTEGRATE_SCRIPT}" install claude --home "${FAKE_HOME}" --json)"
python3 - "${RECONN_JSON}" "${OLD_CID}" <<'PY'
import json, sys
new_cid = json.loads(sys.argv[1])["results"][0]["connection_id"]
assert new_cid and new_cid != sys.argv[2], (new_cid, sys.argv[2])
PY

# Restore from private backup (raw original bytes).
BAK_FILE="$(python3 - "${FAKE_HOME}/.claude" <<'PY'
import pathlib, sys
baks = sorted(pathlib.Path(sys.argv[1]).glob("settings.json.bak.*"), key=lambda p: p.stat().st_mtime)
print(baks[-1])
PY
)"
python3 "${INTEGRATE_SCRIPT}" restore claude --backup "${BAK_FILE}" --home "${FAKE_HOME}" >/dev/null
# Restore back to original fixture check using earliest backup.
FIRST_BAK="$(python3 - "${FAKE_HOME}/.claude" <<'PY'
import pathlib, sys
baks = sorted(pathlib.Path(sys.argv[1]).glob("settings.json.bak.*"), key=lambda p: p.stat().st_mtime)
print(baks[0])
PY
)"
python3 "${INTEGRATE_SCRIPT}" restore claude --backup "${FIRST_BAK}" --home "${FAKE_HOME}" >/dev/null
cmp -s "${FAKE_HOME}/.claude/settings.json" "${ORIG_DIR}/claude.json"

echo "==> [3/7] Legacy clone migration and simulated clone removal"
MIG_HOME="${WORK_DIR}/mig-home"
CLONE_DIR="${WORK_DIR}/fake-clone/orca-pet-stage/scripts"
mkdir -p "${MIG_HOME}/.local/share/orca-pet-stage/bin" "${MIG_HOME}/.claude" "${CLONE_DIR}"
chmod 700 "${MIG_HOME}"
cp "${STABLE_BIN}/notify-stage.sh" "${STABLE_BIN}/StageHelper" "${MIG_HOME}/.local/share/orca-pet-stage/bin/"
printf '#!/usr/bin/env bash\nexit 1\n' > "${CLONE_DIR}/notify-stage.sh"
chmod 755 "${CLONE_DIR}/notify-stage.sh"
python3 - "${MIG_HOME}" "${CLONE_DIR}/notify-stage.sh" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]) / ".claude/settings.json"
p.write_text(json.dumps({"hooks": {"PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": f"{sys.argv[2]} --claude-hook", "timeout": 5}]}]}}), encoding="utf-8")
PY
MIG_ST="$(python3 "${INTEGRATE_SCRIPT}" status --json --home "${MIG_HOME}")"
python3 - "${MIG_ST}" <<'PY'
import json, sys
row = next(r for r in json.loads(sys.argv[1])["tools"] if r["tool"] == "claude")
assert row["needs_migration"] is True and row["connection_state"] == "error", row
PY
python3 "${INTEGRATE_SCRIPT}" install claude --home "${MIG_HOME}" >/dev/null
rm -rf "${WORK_DIR}/fake-clone"
python3 - "${MIG_HOME}" <<'PY'
import json, pathlib, subprocess, sys
home = pathlib.Path(sys.argv[1])
data = json.loads((home / ".claude/settings.json").read_text())
cmd = data["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
assert "fake-clone" not in cmd
out = subprocess.check_output(["/bin/sh", "-c", cmd], text=True)
assert "CALLED:--claude-hook --connection-id " in out, out
PY

echo "==> [4/7] Conflicts, TOCTOU --expected-sha256, symlinks, hardlinks, and permission guards"
SEC_HOME="${WORK_DIR}/sec-home"
mkdir -p "${SEC_HOME}/.local/share/orca-pet-stage/bin" "${SEC_HOME}/.claude" "${SEC_HOME}/.dsh" "${SEC_HOME}/.cursor" "${SEC_HOME}/.config/opencode/plugins"
chmod 700 "${SEC_HOME}"
cp "${STABLE_BIN}/notify-stage.sh" "${STABLE_BIN}/StageHelper" "${SEC_HOME}/.local/share/orca-pet-stage/bin/"

# Duplicate JSON keys.
printf '{"hooks": {}, "hooks": {}}\n' > "${SEC_HOME}/.claude/settings.json"
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: duplicate JSON keys should be rejected" >&2; exit 1
fi

# Shell chaining conflict.
printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo x && /tmp/notify-stage.sh --claude-hook"}]}]}}\n' > "${SEC_HOME}/.claude/settings.json"
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: shell chaining should be rejected" >&2; exit 1
fi

# Foreign OpenCode JS.
printf '// note mentioning orca-pet-stage\nexport const X = 1;\n' > "${SEC_HOME}/.config/opencode/plugins/orca-pet-stage.js"
if python3 "${INTEGRATE_SCRIPT}" install opencode --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: foreign OpenCode plugin should be rejected" >&2; exit 1
fi

# --expected-sha256 mismatch.
printf '{}\n' > "${SEC_HOME}/.claude/settings.json"
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${SEC_HOME}" --expected-sha256 "$(printf '0%.0s' {1..64})" >/dev/null 2>&1; then
  echo "ERROR: mismatched --expected-sha256 should be rejected" >&2; exit 1
fi

# Dangling symlink.
rm -f "${SEC_HOME}/.claude/settings.json"
ln -s "${WORK_DIR}/nonexistent.json" "${SEC_HOME}/.claude/settings.json"
if python3 "${INTEGRATE_SCRIPT}" install claude --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: dangling symlink should be rejected" >&2; exit 1
fi

# Parent dir symlink.
mkdir -p "${WORK_DIR}/real-codex"
ln -s "${WORK_DIR}/real-codex" "${SEC_HOME}/.codex"
if python3 "${INTEGRATE_SCRIPT}" install codex --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: symlinked parent directory should be rejected" >&2; exit 1
fi

# Hardlink.
printf '{}\n' > "${SEC_HOME}/.dsh/hooks.json"
ln "${SEC_HOME}/.dsh/hooks.json" "${WORK_DIR}/dsh-link.json"
if python3 "${INTEGRATE_SCRIPT}" install dsh --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: hardlinked file should be rejected" >&2; exit 1
fi

# Group-writable file.
printf '{}\n' > "${SEC_HOME}/.cursor/hooks.json"
chmod 664 "${SEC_HOME}/.cursor/hooks.json"
if python3 "${INTEGRATE_SCRIPT}" install cursor --home "${SEC_HOME}" >/dev/null 2>&1; then
  echo "ERROR: group-writable target should be rejected" >&2; exit 1
fi

echo "==> [5/7] Partial-failure rollback on uninstall all"
RB_HOME="${WORK_DIR}/rb-home"
mkdir -p "${RB_HOME}/.local/share/orca-pet-stage/bin" "${RB_HOME}/.claude" "${RB_HOME}/.dsh"
chmod 700 "${RB_HOME}"
cp "${STABLE_BIN}/notify-stage.sh" "${STABLE_BIN}/StageHelper" "${RB_HOME}/.local/share/orca-pet-stage/bin/"
python3 "${INTEGRATE_SCRIPT}" install claude --home "${RB_HOME}" >/dev/null
cp "${RB_HOME}/.claude/settings.json" "${WORK_DIR}/claude-before-rb.json"
printf '{broken json\n' > "${RB_HOME}/.dsh/hooks.json"
if python3 "${INTEGRATE_SCRIPT}" uninstall all --home "${RB_HOME}" >/dev/null 2>&1; then
  echo "ERROR: expected uninstall all to fail on broken dsh hooks.json" >&2; exit 1
fi
cmp -s "${RB_HOME}/.claude/settings.json" "${WORK_DIR}/claude-before-rb.json"

echo "==> [6/7] Python flock EINTR/error refusal, current-item rollback (first/middle/last), concurrent edits, and stress"
python3 - "${INTEGRATE_SCRIPT}" "${WORK_DIR}" "${STABLE_BIN}" <<'PY'
import errno
import importlib.util
import io
import json
import os
import pathlib
import shutil
import stat
import sys
from contextlib import redirect_stderr, redirect_stdout

script_path, work_dir_s, stable_bin_s = sys.argv[1:4]
work_dir = pathlib.Path(work_dir_s)
stable_bin = pathlib.Path(stable_bin_s)

spec = importlib.util.spec_from_file_location("integrate_tools", script_path)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
sys.modules["integrate_tools"] = mod
spec.loader.exec_module(mod)

ALL_7 = ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode")
REL = mod.RELATIVE_CONFIG_PATH


def make_home(name: str) -> pathlib.Path:
    h = work_dir / name
    bin_dir = h / ".local/share/orca-pet-stage/bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(h, 0o700)
    shutil.copy2(stable_bin / "notify-stage.sh", bin_dir / "notify-stage.sh")
    shutil.copy2(stable_bin / "StageHelper", bin_dir / "StageHelper")
    for d in (".claude", ".codex", ".gemini/config", ".cursor", ".dsh", ".config/opencode"):
        (h / d).mkdir(parents=True, exist_ok=True)
    # Seed ~/.gemini/settings.json so 'install all' detects Gemini CLI separately from Antigravity.
    (h / ".gemini/settings.json").write_text("{}\n", encoding="utf-8")
    return h


def run_cli(args: list[str]) -> tuple[int, str, str]:
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        rc = mod.main(args)
    return rc, out.getvalue(), err.getvalue()


def reset_hooks() -> None:
    mod._FLOCK_FN = mod.fcntl.flock
    mod._POST_WRITE_HOOK = None
    mod._BEFORE_ROLLBACK_HOOK = None
    mod._ROLLBACK_ORDER_HOOK = None


# 1) EINTR retry succeeds; non-EINTR errors refuse write without calling LOCK_UN.
h_lock = make_home("py-lock")
claude_p = h_lock / ".claude/settings.json"
claude_p.write_text('{"keep": 1}\n', encoding="utf-8")
os.chmod(claude_p, 0o640)

calls = {"ex": 0, "un": 0}
real_flock = mod.fcntl.flock


def eintr_then_ok(fd, op):
    if op == mod.fcntl.LOCK_EX:
        calls["ex"] += 1
        if calls["ex"] <= 2:
            raise OSError(errno.EINTR, "Interrupted")
    elif op == mod.fcntl.LOCK_UN:
        calls["un"] += 1
    return real_flock(fd, op)


mod._FLOCK_FN = eintr_then_ok
rc, out, err = run_cli(["install", "claude", "--home", str(h_lock)])
reset_hooks()
assert rc == 0, (out, err)
assert calls["ex"] >= 3 and calls["un"] >= 1, calls

for sim_err in (errno.EWOULDBLOCK, errno.EIO, errno.EBADF):
    before = claude_p.read_bytes()
    un_state = {"calls": 0}

    def fail_flock(fd, op, _err=sim_err, _state=un_state):
        if op == mod.fcntl.LOCK_EX:
            raise OSError(_err, os.strerror(_err))
        _state["calls"] += 1

    mod._FLOCK_FN = fail_flock
    rc, _, err = run_cli(["uninstall", "claude", "--home", str(h_lock)])
    reset_hooks()
    assert rc != 0 and "Failed to acquire directory lock" in err, err
    assert un_state["calls"] == 0
    assert claude_p.read_bytes() == before

# 2) uninstall all post-write failure on first (claude), middle (antigravity), and last (opencode unlink).
for target, expected_order in (
    ("claude", ["claude"]),
    ("antigravity", ["antigravity", "codex", "claude"]),
    ("opencode", ["opencode", "dsh", "gemini", "cursor", "antigravity", "codex", "claude"]),
):
    h = make_home(f"py-rb-{target}")
    rc, _, err = run_cli(["install", "all", "--home", str(h)])
    assert rc == 0, err
    before_bytes = {t: (h / REL[t]).read_bytes() for t in ALL_7}
    before_modes = {t: stat.S_IMODE(os.lstat(h / REL[t]).st_mode) for t in ALL_7}

    order: list[str] = []

    def post_fail(t, _target=target):
        if t == _target:
            raise OSError(errno.EIO, "injected EIO")

    mod._POST_WRITE_HOOK = post_fail
    mod._ROLLBACK_ORDER_HOOK = order.append
    rc, out, err = run_cli(["uninstall", "all", "--home", str(h), "--json"])
    reset_hooks()
    assert rc != 0
    payload = json.loads(out)
    assert payload["ok"] is False
    assert [r for r in payload["results"] if r.get("action") == "uninstalled"] == []
    assert payload["results"] == [{"tool": target, "action": "error", "error": "[Errno 5] injected EIO"}], payload
    assert payload["rolled_back"] == expected_order, (target, payload, order)
    assert order == expected_order, (target, order)
    assert payload["skipped_concurrent"] == []
    assert payload["rollback_failed"] == []
    for t in ALL_7:
        assert (h / REL[t]).read_bytes() == before_bytes[t], f"bytes mismatch for {t} on {target}"
        assert stat.S_IMODE(os.lstat(h / REL[t]).st_mode) == before_modes[t], f"mode mismatch for {t}"

# 3) install all post-write failure on a brand new file unlinks it and suppresses stdout success lines.
h_new = make_home("py-install-rb")
mod._POST_WRITE_HOOK = lambda t: (_ for _ in ()).throw(OSError(errno.EIO, "eio")) if t == "codex" else None
rc, out, err = run_cli(["install", "all", "--home", str(h_new)])
reset_hooks()
assert rc != 0
assert out == "", f"Must not print success lines on rollback, got: {out!r}"
assert not (h_new / ".claude/settings.json").exists()
assert not (h_new / ".codex/hooks.json").exists()

# 4) Concurrent external edit on current failing item (codex) must NOT be overwritten; backup retained.
h_conc = make_home("py-conc")
rc, _, err = run_cli(["install", "all", "--home", str(h_conc)])
assert rc == 0, err
claude_before = (h_conc / REL["claude"]).read_bytes()
codex_before = (h_conc / REL["codex"]).read_bytes()
ext_codex = b'{"external": true}\n'


def conc_hook(t):
    if t == "codex":
        (h_conc / REL["codex"]).write_bytes(ext_codex)


mod._POST_WRITE_HOOK = lambda t: (_ for _ in ()).throw(OSError(errno.EIO, "eio")) if t == "codex" else None
mod._BEFORE_ROLLBACK_HOOK = conc_hook
rc, out, err = run_cli(["uninstall", "all", "--home", str(h_conc), "--json"])
reset_hooks()
assert rc != 0
payload = json.loads(out)
assert payload["rolled_back"] == ["claude"], payload
assert payload["skipped_concurrent"] == ["~/.codex/hooks.json"], payload
assert len(payload["retained_backups"]) == 1
assert (h_conc / REL["claude"]).read_bytes() == claude_before
assert (h_conc / REL["codex"]).read_bytes() == ext_codex
latest_bak = sorted((h_conc / ".codex").glob("hooks.json.bak.*"), key=lambda p: p.stat().st_mtime)[-1]
assert latest_bak.read_bytes() == codex_before
assert stat.S_IMODE(os.lstat(latest_bak).st_mode) == 0o600

# 5) Rollback lock failure reports rollback_failed and retains backup without unlocked overwrite.
h_rblock = make_home("py-rblock")
rc, _, err = run_cli(["install", "claude", "--home", str(h_rblock)])
assert rc == 0, err
fail_state = {"on": False}


def post_flip(t):
    if t == "claude":
        fail_state["on"] = True
        raise OSError(errno.EIO, "eio")


def flock_rb_fail(fd, op):
    if fail_state["on"] and op == mod.fcntl.LOCK_EX:
        raise OSError(errno.EIO, "lock eio")
    return real_flock(fd, op)


mod._POST_WRITE_HOOK = post_flip
mod._FLOCK_FN = flock_rb_fail
rc, out, err = run_cli(["uninstall", "claude", "--home", str(h_rblock), "--json"])
reset_hooks()
assert rc != 0
payload = json.loads(out)
assert payload["rolled_back"] == [], payload
assert payload["rollback_failed"] == ["~/.claude/settings.json"], payload
assert len(payload["retained_backups"]) == 1

# 6) Stress regression: 20 repeated failing uninstall all rounds preserve exact bytes/modes.
h_stress = make_home("py-stress")
rc, _, err = run_cli(["install", "all", "--home", str(h_stress)])
assert rc == 0, err
snap_bytes = {t: (h_stress / REL[t]).read_bytes() for t in ALL_7}
snap_modes = {t: stat.S_IMODE(os.lstat(h_stress / REL[t]).st_mode) for t in ALL_7}
mod._POST_WRITE_HOOK = lambda t: (_ for _ in ()).throw(OSError(errno.EIO, "stress")) if t == "codex" else None
for _ in range(20):
    rc, out, _ = run_cli(["uninstall", "all", "--home", str(h_stress), "--json"])
    assert rc != 0
    payload = json.loads(out)
    assert payload["rolled_back"] == ["codex", "claude"]
    assert payload["rollback_failed"] == []
reset_hooks()
for t in ALL_7:
    assert (h_stress / REL[t]).read_bytes() == snap_bytes[t]
    assert stat.S_IMODE(os.lstat(h_stress / REL[t]).st_mode) == snap_modes[t]

print("   Python flock/rollback/stress checks passed.")
PY

echo "==> [7/7] Cross-check in temp copy against commit 719fc78's StageHelper & test-tools.sh (if reachable)"
REPO_ROOT="$(git -C "${ROOT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)"
if [[ -n "${REPO_ROOT}" ]] && git -C "${REPO_ROOT}" cat-file -e "719fc78^{commit}" 2>/dev/null; then
  CROSS_DIR="${WORK_DIR}/cross-719fc78"
  mkdir -p "${CROSS_DIR}"
  git -C "${REPO_ROOT}" archive 719fc78 orca-pet-stage | tar -x -C "${CROSS_DIR}"
  cp "${INTEGRATE_SCRIPT}" "${CROSS_DIR}/orca-pet-stage/scripts/integrate-tools.py"
  bash "${CROSS_DIR}/orca-pet-stage/scripts/test-tools.sh"
  echo "   Cross-check against 719fc78 StageHelper & test-tools.sh passed."
else
  echo "   Skipped 719fc78 cross-check (commit not reachable in this context)."
fi

echo "✅ All install-tool offline tests passed."
