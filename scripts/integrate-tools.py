#!/usr/bin/env python3
"""Safe, idempotent hook installer for Orca Pet Stage across 7 AI coding tools.

Zero third-party dependencies (Python 3 standard library only).
Mirrors OrcaPetStageCore/HookInstaller.swift rules for merge, escaping,
security validation, redacted diffs, generation IDs, and atomic updates.

Subcommands:
  status                    Detect installed tools and hook status
  preview <tool|all>        Show redacted unified diff without modifying files
  install <tool|all>        Add or migrate orca-pet-stage hooks with 0600 backup
  uninstall <tool|all>      Remove only managed entries, preserving user config
  disconnect <tool|all>     Alias for uninstall (rotates connection generation)
  restore <tool>            Restore a private backup file after safety checks

Supported tools:
  claude, codex, antigravity, cursor, gemini, dsh, opencode

Options:
  --dry-run                 Show planned actions without writing files
  --diff                    Include redacted unified diff output
  --home <dir>              Override target home directory (offline tests)
  --notify-script <path>    Override notify-stage.sh path (dev/offline tests)
  --connection-id <id>      Explicit generation ID (otherwise reused/generated)
  --expected-sha256 <hex>   Refuse write if target digest changed after preview
  --backup <path>           Backup file path for 'restore'
  --json                    Emit JSON output
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import difflib
import errno
import fcntl
import hashlib
import json
import os
import posixpath
import re
import secrets
import shlex
import shutil
import stat
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

MARKER = "orca-pet-stage"
ALL_TOOLS = ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode")

RELATIVE_STABLE_NOTIFY = ".local/share/orca-pet-stage/bin/notify-stage.sh"
RELATIVE_STABLE_HELPER = ".local/share/orca-pet-stage/bin/StageHelper"
MAX_CONFIG_BYTES = 4 * 1024 * 1024
MAX_PLUGIN_BYTES = 256 * 1024
MAX_IDENTIFIER_LEN = 128

CLAUDE_EVENTS = ("PreToolUse", "PostToolUse", "Stop", "StopFailure", "PreCompact", "Notification")
CODEX_EVENTS = ("UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Interrupt")
CURSOR_EVENTS = ("beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "preCompact", "stop")
GEMINI_EVENTS = ("BeforeAgent", "BeforeTool", "AfterTool", "AfterAgent", "PreCompress", "Notification")
DSH_EVENTS = (
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "PermissionRequest",
    "PreCompact",
    "Notification",
    "Stop",
    "Interrupt",
)
ANTIGRAVITY_EVENTS = ("PreInvocation", "PostToolUse", "Stop")
KNOWN_OPENCODE_EVENTS = (
    "session.created",
    "session.status",
    "session.idle",
    "session.error",
    "session.compacted",
    "permission.asked",
    "permission.updated",
    "question.asked",
    "file.edited",
    "tool.execute.before",
    "tool.execute.after",
)

TOOL_FLAG = {
    "claude": "--claude-hook",
    "codex": "--codex-notify",
    "antigravity": "--antigravity-hook",
    "cursor": "--cursor-hook",
    "gemini": "--gemini-hook",
    "dsh": "--dsh-hook",
    "opencode": "--opencode-hook",
}

TOOL_EVENTS: dict[str, tuple[str, ...]] = {
    "claude": CLAUDE_EVENTS,
    "codex": CODEX_EVENTS,
    "antigravity": ANTIGRAVITY_EVENTS,
    "cursor": CURSOR_EVENTS,
    "gemini": GEMINI_EVENTS,
    "dsh": DSH_EVENTS,
    "opencode": KNOWN_OPENCODE_EVENTS,
}

RELATIVE_CONFIG_PATH = {
    "claude": ".claude/settings.json",
    "codex": ".codex/hooks.json",
    "antigravity": ".gemini/config/hooks.json",
    "cursor": ".cursor/hooks.json",
    "gemini": ".gemini/settings.json",
    "dsh": ".dsh/hooks.json",
    "opencode": f".config/opencode/plugins/{MARKER}.js",
}

CONN_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
SENSITIVE_KEY_TOKENS = (
    "token",
    "secret",
    "password",
    "passwd",
    "api_key",
    "apikey",
    "authorization",
    "credential",
    "private_key",
    "cookie",
    "access_key",
)
SECRET_PREFIXES = ("sk-", "ghp_", "gho_", "github_pat_", "xoxb-", "xoxp-", "AKIA")


class InstallerError(ValueError):
    """Structured error with safe redacted description."""


MAX_FLOCK_EINTR_RETRIES = 1024

# Test seams (module-level only; never exposed via CLI flags or environment variables).
_FLOCK_FN: Callable[[int, int], Any] = fcntl.flock
_POST_WRITE_HOOK: Callable[[str], None] | None = None
_BEFORE_ROLLBACK_HOOK: Callable[[str], None] | None = None
_ROLLBACK_ORDER_HOOK: Callable[[str], None] | None = None


@contextlib.contextmanager
def _directory_lock(dir_fd: int, display_path: str):
    retries = 0
    while True:
        try:
            _FLOCK_FN(dir_fd, fcntl.LOCK_EX)
            break
        except InterruptedError:
            retries += 1
            if retries > MAX_FLOCK_EINTR_RETRIES:
                raise InstallerError(f"Failed to acquire directory lock at {display_path}: EINTR retry limit exceeded")
            continue
        except OSError as exc:
            if exc.errno == errno.EINTR:
                retries += 1
                if retries > MAX_FLOCK_EINTR_RETRIES:
                    raise InstallerError(f"Failed to acquire directory lock at {display_path}: EINTR retry limit exceeded") from exc
                continue
            raise InstallerError(
                f"Failed to acquire directory lock at {display_path}: {exc.strerror or exc.errno}"
            ) from exc
    try:
        yield
    finally:
        try:
            _FLOCK_FN(dir_fd, fcntl.LOCK_UN)
        except OSError:
            pass


@dataclass
class FileSnapshot:
    existed: bool
    raw_bytes: bytes | None
    mode: int
    dev: int | None
    ino: int | None
    sha256: str | None
    parent_dev: int | None
    parent_ino: int | None


@dataclass
class JournalEntry:
    tool: str
    rel_path: str
    pre: FileSnapshot
    post_existed: bool
    post_dev: int | None
    post_ino: int | None
    post_sha256: str | None
    post_mode: int | None = None
    backup_path: str | None = None


class _PostCommitError(Exception):
    def __init__(self, underlying: Exception, entry: JournalEntry) -> None:
        super().__init__(str(underlying))
        self.underlying = underlying
        self.entry = entry


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _timestamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def _new_connection_id() -> str:
    return f"conn_{secrets.token_hex(8)}"


def _is_valid_connection_id(raw: Any) -> bool:
    return isinstance(raw, str) and bool(CONN_ID_RE.match(raw))


def _redact_path(raw: str, home: Path) -> str:
    home_str = str(home)
    if raw == home_str:
        return "~"
    if raw.startswith(home_str + "/"):
        return "~/" + raw[len(home_str) + 1 :]
    for prefix in ("/Users/", "/home/"):
        if raw.startswith(prefix):
            rest = raw[len(prefix) :]
            if "/" in rest:
                return "~/" + rest.split("/", 1)[1]
            return "~"
    return raw


def _redact_diff(diff_text: str, home: Path) -> str:
    home_str = str(home)
    out_lines: list[str] = []
    for line in diff_text.splitlines():
        if home_str and home_str != "/":
            line = line.replace(home_str + "/", "~/").replace(home_str, "~")
        for prefix in ("/Users/", "/home/"):
            while prefix in line:
                idx = line.find(prefix)
                tail = line[idx + len(prefix) :]
                if not tail:
                    break
                slash = tail.find("/")
                end = (idx + len(prefix) + slash) if slash != -1 else len(line)
                line = line[:idx] + "~" + line[end:]
        # Redact Bearer tokens anywhere.
        m_bearer = re.search(r"(?i)(Bearer\s+)([^\s\"']+)", line)
        if m_bearer:
            line = line[: m_bearer.start(2)] + "[REDACTED]" + line[m_bearer.end(2) :]
        # Redact sensitive JSON string values in context/removed lines.
        if line.startswith(" ") or line.startswith("-"):
            if ":" in line:
                key_part, val_part = line.split(":", 1)
                low_key = key_part.lower()
                if any(tok in low_key for tok in SENSITIVE_KEY_TOKENS):
                    stripped = val_part.strip()
                    if stripped.startswith('"'):
                        comma = "," if stripped.endswith(",") else ""
                        line = f'{key_part}: "[REDACTED]"{comma}'
        for prefix in SECRET_PREFIXES:
            line = re.sub(rf"{re.escape(prefix)}[^\s\"',;]+", "[REDACTED]", line)
        out_lines.append(line)
    return ("\n".join(out_lines) + "\n") if out_lines else ""


def _make_unified_diff(old_text: str, new_text: str, display_path: str, home: Path) -> str:
    old_lines = old_text.splitlines(keepends=False)
    new_lines = new_text.splitlines(keepends=False)
    if old_lines == new_lines:
        return ""
    lines = list(
        difflib.unified_diff(
            old_lines,
            new_lines,
            fromfile=display_path,
            tofile=display_path,
            n=3,
            lineterm="",
        )
    )
    if not lines:
        return ""
    return _redact_diff("\n".join(lines) + "\n", home)


def _quote_cmd(script_path: Path, *args: str) -> str:
    for p in (str(script_path), *args):
        if any(ord(c) < 0x20 or ord(c) == 0x7F for c in p):
            raise InstallerError("Control character rejected in hook command path or argument.")
    return " ".join(shlex.quote(p) for p in (str(script_path), *args))


def _build_hook_command(script_path: Path, flag: str, event: str | None, connection_id: str) -> str:
    if not _is_valid_connection_id(connection_id):
        raise InstallerError("Invalid connection_id format (allowed: [A-Za-z0-9._-]{1,128}).")
    parts = [flag]
    if event is not None:
        parts.append(event)
    parts.extend(["--connection-id", connection_id])
    return _quote_cmd(script_path, *parts)


def _split_posix_simple_command(command: str) -> list[str] | None:
    """Parse a simple POSIX shell command; return None on chaining/redirection/substitution."""
    tokens: list[str] = []
    cur: list[str] = []
    in_token = False
    in_single = False
    in_double = False
    escaping = False
    for ch in command:
        if escaping:
            cur.append(ch)
            escaping = False
            in_token = True
            continue
        if in_single:
            if ch == "'":
                in_single = False
            else:
                cur.append(ch)
            in_token = True
            continue
        if in_double:
            if ch == '"':
                in_double = False
            elif ch == "\\":
                escaping = True
            elif ch in ("$", "`"):
                return None
            else:
                cur.append(ch)
            in_token = True
            continue
        if ch == "'":
            in_single = True
            in_token = True
        elif ch == '"':
            in_double = True
            in_token = True
        elif ch == "\\":
            escaping = True
            in_token = True
        elif ch in (" ", "\t"):
            if in_token:
                tokens.append("".join(cur))
                cur = []
                in_token = False
        elif ch in (";", "&", "|", "<", ">", "(", ")", "`", "$", "\n", "\r"):
            return None
        else:
            cur.append(ch)
            in_token = True
    if in_single or in_double or escaping:
        return None
    if in_token:
        tokens.append("".join(cur))
    return tokens or None


def _classify_command(
    command: Any,
    tool: str,
    home: Path,
    active_script: Path,
) -> tuple[str, str | None, str | None]:
    """Return (kind, exe_path, connection_id) where kind in {'not_ours','managed','ambiguous'}."""
    if not isinstance(command, str) or not command:
        return ("not_ours", None, None)
    expected_flag = TOOL_FLAG[tool]
    argv = _split_posix_simple_command(command)
    if argv is None:
        if "notify-stage.sh" in command or "StageHelper" in command or expected_flag in command:
            return ("ambiguous", "Complex or malformed shell command references our helper.", None)
        return ("not_ours", None, None)

    exe = argv[0]
    base = posixpath.basename(exe)
    stable_helper = str(home / RELATIVE_STABLE_HELPER)
    is_our_bin = base == "notify-stage.sh" or (
        base == "StageHelper" and (exe == stable_helper or f"/{MARKER}/bin/StageHelper" in exe)
    )
    if not is_our_bin:
        return ("not_ours", None, None)

    rest = argv[1:]
    if not rest:
        return ("ambiguous", "Helper invocation is missing its tool hook flag.", None)
    if rest[0] != expected_flag:
        return ("ambiguous", f"Helper invocation uses unexpected flag '{rest[0]}' for {tool}.", None)

    idx = 1
    conn_id: str | None = None
    if idx < len(rest) and not rest[idx].startswith("--"):
        if rest[idx] in TOOL_EVENTS[tool]:
            idx += 1
        else:
            return ("ambiguous", f"Helper invocation references unknown event '{rest[idx]}' for {tool}.", None)
    while idx < len(rest):
        tok = rest[idx]
        if tok == "--connection-id":
            if idx + 1 >= len(rest) or conn_id is not None:
                return ("ambiguous", "Malformed or duplicate --connection-id option.", None)
            val = rest[idx + 1]
            if not _is_valid_connection_id(val):
                return ("ambiguous", "Invalid --connection-id value in existing hook.", None)
            conn_id = val
            idx += 2
        else:
            return ("ambiguous", f"Helper invocation contains unrecognized argument '{tok}'.", None)
    return ("managed", exe, conn_id)


def _classify_hook_item(
    item: Any,
    tool: str,
    home: Path,
    active_script: Path,
) -> tuple[str, str | None, str | None]:
    if not isinstance(item, dict):
        return ("not_ours", None, None)
    has_marker = item.get("name") == MARKER
    if "command" in item:
        cmd = item["command"]
        if not isinstance(cmd, str):
            if has_marker:
                return ("ambiguous", "Marked hook entry has non-string command.", None)
            return ("not_ours", None, None)
        kind, info, conn_id = _classify_command(cmd, tool, home, active_script)
        if has_marker and kind == "not_ours":
            return ("ambiguous", f"Entry carries name='{MARKER}' with an unrecognized command.", None)
        return (kind, info, conn_id)
    if has_marker:
        return ("ambiguous", f"Entry carries name='{MARKER}' without a command.", None)
    return ("not_ours", None, None)


def _load_json_object_strict(raw_bytes: bytes, display_path: str) -> dict[str, Any]:
    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise InstallerError(f"File is not valid UTF-8: {display_path}") from exc
    if not text.strip():
        return {}

    def no_duplicates(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        obj: dict[str, Any] = {}
        for k, v in pairs:
            if k in obj:
                raise InstallerError(f"Duplicate JSON key '{k}' in {display_path}")
            obj[k] = v
        return obj

    try:
        data = json.loads(text, object_pairs_hook=no_duplicates)
    except InstallerError:
        raise
    except json.JSONDecodeError as exc:
        raise InstallerError(f"Invalid JSON in {display_path}: {exc}") from exc
    if not isinstance(data, dict):
        raise InstallerError(f"Expected top-level JSON object in {display_path}")
    return data


def _dump_json(data: dict[str, Any]) -> str:
    return json.dumps(data, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def _json_string_literal(value: str) -> str:
    out = json.dumps(value, ensure_ascii=False)
    return out.replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")


def _opencode_plugin_source(script_path: Path, connection_id: str) -> str:
    js_script = _json_string_literal(str(script_path))
    js_conn_id = _json_string_literal(connection_id)
    return (
        f"// {MARKER} OpenCode lifecycle hook plugin (MIT-style, zero external dependencies).\n"
        'import { spawn } from "node:child_process";\n'
        "\n"
        f"const NOTIFY_SCRIPT = {js_script};\n"
        f"const CONNECTION_ID = {js_conn_id};\n"
        "\n"
        "function emitHook(eventName, payload) {\n"
        "  try {\n"
        '    if (typeof eventName !== "string" || !eventName || eventName.startsWith("-")) return;\n'
        "    const body = JSON.stringify({ ...payload, hook_event_name: eventName });\n"
        '    const args = ["--opencode-hook", eventName];\n'
        "    if (CONNECTION_ID) {\n"
        '      args.push("--connection-id", CONNECTION_ID);\n'
        "    }\n"
        "    const child = spawn(NOTIFY_SCRIPT, args, {\n"
        '      stdio: ["pipe", "ignore", "ignore"],\n'
        "      detached: true,\n"
        "    });\n"
        '    child.on("error", () => {});\n'
        "    if (child.stdin) {\n"
        '      child.stdin.on("error", () => {});\n'
        "      child.stdin.end(body);\n"
        "    }\n"
        "    child.unref();\n"
        "  } catch {\n"
        "    // Never disrupt OpenCode.\n"
        "  }\n"
        "}\n"
        "\n"
        "export const OrcaPetStagePlugin = async () => {\n"
        "  return {\n"
        "    event: async ({ event }) => {\n"
        '      const evType = event?.type || "";\n'
        "      if (!evType) return;\n"
        "      if (\n"
        '        evType === "session.created" ||\n'
        '        evType === "session.status" ||\n'
        '        evType === "session.idle" ||\n'
        '        evType === "session.error" ||\n'
        '        evType === "session.compacted" ||\n'
        '        evType === "permission.asked" ||\n'
        '        evType === "permission.updated" ||\n'
        '        evType === "question.asked" ||\n'
        '        evType === "file.edited"\n'
        "      ) {\n"
        "        emitHook(evType, { event });\n"
        "      }\n"
        "    },\n"
        '    "tool.execute.before": async (input) => {\n'
        '      emitHook("tool.execute.before", {\n'
        '        tool_name: input?.tool || input?.tool_name || "",\n'
        '        session_id: input?.sessionID || input?.session_id || "",\n'
        '        call_id: input?.callID || input?.call_id || "",\n'
        "      });\n"
        "    },\n"
        '    "tool.execute.after": async (input) => {\n'
        '      emitHook("tool.execute.after", {\n'
        '        tool_name: input?.tool || input?.tool_name || "",\n'
        '        session_id: input?.sessionID || input?.session_id || "",\n'
        '        call_id: input?.callID || input?.call_id || "",\n'
        "      });\n"
        "    },\n"
        "  };\n"
        "};\n"
    )


def _is_managed_opencode_plugin(text: str) -> bool:
    first_line = text.split("\n", 1)[0].strip()
    if not (first_line.startswith(f"// {MARKER} ") or first_line == f"// {MARKER}"):
        return False
    return "OrcaPetStagePlugin" in text or "notify-stage.sh" in text or "StageHelper" in text


def _extract_js_const_string(name: str, text: str) -> str | None:
    needle = f"const {name} = "
    idx = text.find(needle)
    if idx == -1:
        return None
    rest = text[idx + len(needle) :]
    nl = rest.find("\n")
    if nl == -1:
        return None
    literal = rest[:nl].strip()
    if literal.endswith(";"):
        literal = literal[:-1].strip()
    if not (literal.startswith('"') and literal.endswith('"')):
        return None
    try:
        decoded = json.loads(literal)
    except json.JSONDecodeError:
        return None
    return decoded if isinstance(decoded, str) else None


# ---------------------------------------------------------------------------
# Secure directory-FD filesystem primitives (O_NOFOLLOW, flock, atomic replace)
# ---------------------------------------------------------------------------


def _dir_flags() -> int:
    return os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def _open_home_fd(home: Path, expected_uid: int, create_if_missing: bool) -> int | None:
    if not os.path.lexists(str(home)):
        if not create_if_missing:
            return None
        try:
            os.makedirs(str(home), mode=0o700, exist_ok=True)
        except OSError as exc:
            raise InstallerError(f"Cannot create home directory: {exc.strerror}") from exc
    try:
        fd = os.open(str(home), _dir_flags())
    except OSError as exc:
        if exc.errno == errno.ENOENT and not create_if_missing:
            return None
        if exc.errno == errno.ELOOP:
            raise InstallerError("Refusing to traverse symlinked home directory: ~") from exc
        raise InstallerError(f"Cannot open home directory: {exc.strerror}") from exc
    st = os.fstat(fd)
    if not stat.S_ISDIR(st.st_mode):
        os.close(fd)
        raise InstallerError("Home path is not a directory: ~")
    if st.st_uid != expected_uid:
        os.close(fd)
        raise InstallerError(f"Ownership mismatch at ~ (uid {st.st_uid} != {expected_uid})")
    mode = stat.S_IMODE(st.st_mode)
    if mode & 0o022:
        os.close(fd)
        raise InstallerError(f"Insecure writable permissions (0{mode:o}) at ~")
    return fd


def _open_dir_chain(
    home: Path,
    components: list[str],
    create_if_missing: bool,
    expected_uid: int | None = None,
) -> tuple[int, str] | None:
    uid = os.getuid() if expected_uid is None else expected_uid
    cur_fd = _open_home_fd(home, uid, create_if_missing=create_if_missing)
    if cur_fd is None:
        return None
    walked: list[str] = []
    for comp in components:
        if not comp or comp in (".", "..") or "/" in comp or "\x00" in comp:
            os.close(cur_fd)
            raise InstallerError("Unsafe path component rejected.")
        walked.append(comp)
        display = "~/" + "/".join(walked)
        next_fd: int | None = None
        try:
            next_fd = os.open(comp, _dir_flags(), dir_fd=cur_fd)
        except OSError as exc:
            if exc.errno == errno.ENOENT:
                if not create_if_missing:
                    os.close(cur_fd)
                    return None
                try:
                    os.mkdir(comp, 0o700, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                except OSError as mk_exc:
                    os.close(cur_fd)
                    raise InstallerError(f"Failed to create directory {display}: {mk_exc.strerror}") from mk_exc
                try:
                    next_fd = os.open(comp, _dir_flags(), dir_fd=cur_fd)
                except OSError as retry_exc:
                    os.close(cur_fd)
                    if retry_exc.errno == errno.ELOOP:
                        raise InstallerError(f"Refusing to traverse symlink: {display}") from retry_exc
                    raise InstallerError(f"Failed to open directory {display}: {retry_exc.strerror}") from retry_exc
            elif exc.errno in (errno.ELOOP, errno.ENOTDIR):
                is_link = False
                try:
                    lst = os.stat(comp, dir_fd=cur_fd, follow_symlinks=False)
                    is_link = stat.S_ISLNK(lst.st_mode)
                except OSError:
                    pass
                os.close(cur_fd)
                if is_link or exc.errno == errno.ELOOP:
                    raise InstallerError(f"Refusing to traverse symlink: {display}") from exc
                raise InstallerError(f"Parent path is not a directory: {display}") from exc
            else:
                os.close(cur_fd)
                raise InstallerError(f"Failed to open directory {display}: {exc.strerror}") from exc

        st = os.fstat(next_fd)
        if not stat.S_ISDIR(st.st_mode):
            os.close(next_fd)
            os.close(cur_fd)
            raise InstallerError(f"Parent path is not a directory: {display}")
        if st.st_uid != uid:
            os.close(next_fd)
            os.close(cur_fd)
            raise InstallerError(f"Ownership mismatch at {display} (uid {st.st_uid} != {uid})")
        mode = stat.S_IMODE(st.st_mode)
        if mode & 0o022:
            os.close(next_fd)
            os.close(cur_fd)
            raise InstallerError(f"Insecure writable permissions (0{mode:o}) at {display}")
        os.close(cur_fd)
        cur_fd = next_fd
    return cur_fd, "~/" + "/".join(walked)


def _read_snapshot_in_dir(
    dir_fd: int,
    file_name: str,
    display_path: str,
    max_bytes: int,
    expected_uid: int,
) -> FileSnapshot:
    pst = os.fstat(dir_fd)
    try:
        lst = os.stat(file_name, dir_fd=dir_fd, follow_symlinks=False)
    except FileNotFoundError:
        return FileSnapshot(False, None, 0o600, None, None, None, pst.st_dev, pst.st_ino)
    except OSError as exc:
        raise InstallerError(f"Failed to stat {display_path}: {exc.strerror}") from exc

    if stat.S_ISLNK(lst.st_mode):
        raise InstallerError(f"Refusing to modify symlink directly: {display_path}")
    if not stat.S_ISREG(lst.st_mode):
        raise InstallerError(f"Target is not a regular file: {display_path}")
    if lst.st_uid != expected_uid:
        raise InstallerError(f"Ownership mismatch at {display_path} (uid {lst.st_uid} != {expected_uid})")
    if lst.st_nlink > 1:
        raise InstallerError(f"Refusing to modify hardlinked file ({lst.st_nlink} links): {display_path}")
    mode = stat.S_IMODE(lst.st_mode)
    if mode & 0o022:
        raise InstallerError(f"Insecure writable permissions (0{mode:o}) at {display_path}")
    if lst.st_size > max_bytes:
        raise InstallerError(f"File too large at {display_path} ({lst.st_size} bytes > {max_bytes})")

    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    try:
        fd = os.open(file_name, flags, dir_fd=dir_fd)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise InstallerError(f"Refusing to open symlink: {display_path}") from exc
        raise InstallerError(f"Failed to open {display_path}: {exc.strerror}") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != expected_uid or st.st_nlink != 1:
            raise InstallerError(f"Target failed security check during read: {display_path}")
        if stat.S_IMODE(st.st_mode) & 0o022:
            raise InstallerError(f"Insecure writable permissions at {display_path}")
        if st.st_dev != lst.st_dev or st.st_ino != lst.st_ino:
            raise InstallerError(f"File swapped concurrently during read: {display_path}")
        chunks: list[bytes] = []
        total = 0
        while True:
            chunk = os.read(fd, 16384)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise InstallerError(f"File too large at {display_path}")
            chunks.append(chunk)
        raw = b"".join(chunks)
        return FileSnapshot(
            True,
            raw,
            stat.S_IMODE(st.st_mode),
            st.st_dev,
            st.st_ino,
            _sha256_hex(raw),
            pst.st_dev,
            pst.st_ino,
        )
    finally:
        os.close(fd)


def _read_snapshot(home: Path, rel_path: str, max_bytes: int, expected_uid: int) -> FileSnapshot:
    parts = rel_path.split("/")
    display = f"~/{rel_path}"
    opened = _open_dir_chain(home, parts[:-1], create_if_missing=False, expected_uid=expected_uid)
    if opened is None:
        return FileSnapshot(False, None, 0o600, None, None, None, None, None)
    dir_fd, _ = opened
    try:
        return _read_snapshot_in_dir(dir_fd, parts[-1], display, max_bytes, expected_uid)
    finally:
        os.close(dir_fd)


def _reverify_target(
    dir_fd: int,
    file_name: str,
    display_path: str,
    expected: FileSnapshot,
    expected_uid: int,
) -> None:
    try:
        st = os.stat(file_name, dir_fd=dir_fd, follow_symlinks=False)
    except FileNotFoundError as exc:
        if not expected.existed:
            return
        raise InstallerError(f"Target disappeared before commit: {display_path}") from exc
    if stat.S_ISLNK(st.st_mode):
        raise InstallerError(f"Refusing to modify symlink: {display_path}")
    if not stat.S_ISREG(st.st_mode):
        raise InstallerError(f"Target is not a regular file: {display_path}")
    if st.st_uid != expected_uid:
        raise InstallerError(f"Ownership mismatch at {display_path}")
    if st.st_nlink > 1:
        raise InstallerError(f"Refusing to modify hardlinked file: {display_path}")
    mode = stat.S_IMODE(st.st_mode)
    if mode & 0o022:
        raise InstallerError(f"Insecure writable permissions at {display_path}")
    if not expected.existed:
        raise InstallerError(f"File appeared concurrently before commit: {display_path}")
    if st.st_dev != expected.dev or st.st_ino != expected.ino or mode != expected.mode:
        raise InstallerError(f"File changed concurrently before commit: {display_path}")


def _write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    written = 0
    while written < len(data):
        n = os.write(fd, view[written:])
        written += n


def _atomic_write_in_dir(
    dir_fd: int,
    file_name: str,
    display_path: str,
    data: bytes,
    mode: int,
    expected: FileSnapshot,
    expected_uid: int,
) -> tuple[int, int, str, int]:
    tmp_name = ""
    tmp_fd = -1
    for _ in range(8):
        candidate = f".{file_name}.tmp.{secrets.token_hex(8)}"
        try:
            tmp_fd = os.open(
                candidate,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                mode,
                dir_fd=dir_fd,
            )
            tmp_name = candidate
            break
        except FileExistsError:
            continue
    if tmp_fd < 0:
        raise InstallerError(f"Could not allocate temp file for {display_path}")

    linked = True
    try:
        os.fchmod(tmp_fd, mode)
        _write_all(tmp_fd, data)
        os.fsync(tmp_fd)
        os.close(tmp_fd)
        tmp_fd = -1

        _reverify_target(dir_fd, file_name, display_path, expected, expected_uid)
        os.replace(tmp_name, file_name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        linked = False
        try:
            os.fsync(dir_fd)
        except OSError:
            pass
        st = os.stat(file_name, dir_fd=dir_fd, follow_symlinks=False)
        return st.st_dev, st.st_ino, _sha256_hex(data), stat.S_IMODE(st.st_mode)
    finally:
        if tmp_fd >= 0:
            os.close(tmp_fd)
        if linked:
            try:
                os.unlink(tmp_name, dir_fd=dir_fd)
            except OSError:
                pass


def _make_private_backup_in_dir(dir_fd: int, file_name: str, raw_bytes: bytes, target_dir: Path) -> Path:
    stamp = _timestamp()
    for counter in range(100):
        suffix = f".bak.{stamp}" if counter == 0 else f".bak.{stamp}-{counter}"
        bak_name = f"{file_name}{suffix}"
        try:
            fd = os.open(
                bak_name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                0o600,
                dir_fd=dir_fd,
            )
        except FileExistsError:
            continue
        try:
            os.fchmod(fd, 0o600)
            _write_all(fd, raw_bytes)
            os.fsync(fd)
        finally:
            os.close(fd)
        try:
            os.fsync(dir_fd)
        except OSError:
            pass
        return target_dir / bak_name
    raise InstallerError("Unable to create unique backup file.")


def _validate_helper_file(path: Path, expected_uid: int, require_exists: bool, display_label: str) -> None:
    try:
        st = os.lstat(path)
    except FileNotFoundError as exc:
        if require_exists:
            raise InstallerError(
                f"Stable helper not installed at {display_label}. Install notify-stage.sh and StageHelper first."
            ) from exc
        return
    if stat.S_ISLNK(st.st_mode):
        raise InstallerError(f"Refusing to use symlinked helper: {display_label}")
    if not stat.S_ISREG(st.st_mode):
        raise InstallerError(f"Helper is not a regular file: {display_label}")
    if st.st_uid != expected_uid:
        raise InstallerError(f"Helper ownership mismatch: {display_label}")
    if st.st_nlink > 1:
        raise InstallerError(f"Refusing to use hardlinked helper: {display_label}")
    mode = stat.S_IMODE(st.st_mode)
    if mode & 0o022:
        raise InstallerError(f"Helper has insecure writable permissions (0{mode:o}): {display_label}")
    if not (mode & 0o100):
        raise InstallerError(f"Helper is not executable by owner: {display_label}")


# ---------------------------------------------------------------------------
# Tool Detection & Config Rules
# ---------------------------------------------------------------------------


def _detect_dsh_bridge(home: Path, expected_uid: int) -> bool:
    pkgs = ("@deepseek-ai/dsh-hooks-codex", "@deepseek-ai/dsh-hooks-claude-code")
    for pkg in pkgs:
        pkg_dir = home / ".dsh" / "node_modules" / pkg
        try:
            st = os.lstat(pkg_dir)
            if stat.S_ISDIR(st.st_mode) and st.st_uid == expected_uid:
                return True
        except OSError:
            continue
    for rel in (".dsh/package.json", ".dsh/config.json", ".dsh/dsh.json"):
        p = home / rel
        try:
            fd = os.open(str(p), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
        except OSError:
            continue
        try:
            st = os.fstat(fd)
            if (
                stat.S_ISREG(st.st_mode)
                and st.st_uid == expected_uid
                and st.st_nlink == 1
                and not (stat.S_IMODE(st.st_mode) & 0o022)
                and st.st_size <= 256 * 1024
            ):
                data = os.read(fd, 256 * 1024).decode("utf-8", errors="ignore")
                if any(pkg in data for pkg in pkgs):
                    return True
        except OSError:
            pass
        finally:
            os.close(fd)
    return False


def _detect_tool(tool: str, home: Path) -> bool:
    if tool == "gemini":
        return bool((home / ".gemini" / "settings.json").exists() or shutil.which("gemini") is not None)
    dir_map = {
        "claude": (home / ".claude", ("claude",)),
        "codex": (home / ".codex", ("codex",)),
        "antigravity": (home / ".gemini" / "config", ("agy", "antigravity")),
        "cursor": (home / ".cursor", ("cursor",)),
        "dsh": (home / ".dsh", ("dsh",)),
        "opencode": (home / ".config" / "opencode", ("opencode",)),
    }
    cfg_dir, binaries = dir_map[tool]
    if os.path.lexists(cfg_dir):
        return True
    return any(shutil.which(b) is not None for b in binaries)


def _expected_matcher_item(tool: str, event: str, script_path: Path, connection_id: str) -> dict[str, Any]:
    cmd = _build_hook_command(script_path, TOOL_FLAG[tool], event if tool == "gemini" else None, connection_id)
    if tool == "gemini":
        return {
            "name": MARKER,
            "type": "command",
            "command": cmd,
            "timeout": 5000,
            "description": "Report agent status to Orca Pet Stage",
        }
    return {"type": "command", "command": cmd, "timeout": 5}


def _expected_antigravity_block(script_path: Path, connection_id: str) -> dict[str, Any]:
    return {
        "PreInvocation": [
            {
                "type": "command",
                "command": _build_hook_command(script_path, "--antigravity-hook", "PreInvocation", connection_id),
                "timeout": 5,
            }
        ],
        "PostToolUse": [
            {
                "matcher": "*",
                "hooks": [
                    {
                        "type": "command",
                        "command": _build_hook_command(script_path, "--antigravity-hook", "PostToolUse", connection_id),
                        "timeout": 5,
                    }
                ],
            }
        ],
        "Stop": [
            {
                "type": "command",
                "command": _build_hook_command(script_path, "--antigravity-hook", "Stop", connection_id),
                "timeout": 5,
            }
        ],
    }


def _expected_cursor_item(event: str, script_path: Path, connection_id: str) -> dict[str, Any]:
    return {
        "command": _build_hook_command(script_path, "--cursor-hook", event, connection_id),
        "timeout": 2,
        "failClosed": False,
    }


def _inspect_config(
    tool: str,
    raw_bytes: bytes,
    home: Path,
    script_path: Path,
    display_path: str,
) -> dict[str, Any]:
    if tool == "opencode":
        try:
            text = raw_bytes.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise InstallerError(f"File is not valid UTF-8: {display_path}") from exc
        if not _is_managed_opencode_plugin(text):
            return {
                "installed": False,
                "hook_entries": 0,
                "connection_id": None,
                "needs_migration": False,
                "legacy_paths": [],
                "has_conflict": True,
                "conflict_detail": f"Existing file lacks {MARKER} managed plugin marker; refusing to overwrite or remove.",
            }
        conn_id = _extract_js_const_string("CONNECTION_ID", text)
        helper_str = _extract_js_const_string("NOTIFY_SCRIPT", text)
        legacy: list[str] = []
        needs_mig = False
        if helper_str is not None and helper_str != str(script_path):
            legacy.append(_redact_path(helper_str, home))
            needs_mig = True
        if not _is_valid_connection_id(conn_id):
            needs_mig = True
        elif not needs_mig and text != _opencode_plugin_source(script_path, conn_id):
            needs_mig = True
        return {
            "installed": True,
            "hook_entries": 1,
            "connection_id": conn_id if _is_valid_connection_id(conn_id) else None,
            "needs_migration": needs_mig,
            "legacy_paths": legacy,
            "has_conflict": False,
            "conflict_detail": None,
        }

    data = _load_json_object_strict(raw_bytes, display_path)
    script_str = str(script_path)
    legacy_paths: list[str] = []
    conn_ids: set[str] = set()
    found = 0
    missing_conn = False
    needs_mig = False

    def record(kind: str, info: str | None, conn_id: str | None, item_ok: bool) -> None:
        nonlocal found, missing_conn, needs_mig
        if kind == "not_ours":
            return
        if kind == "ambiguous":
            raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
        found += 1
        if info != script_str:
            if info:
                legacy_paths.append(_redact_path(info, home))
            needs_mig = True
        if conn_id is not None:
            conn_ids.add(conn_id)
        else:
            missing_conn = True
            needs_mig = True
        if not item_ok:
            needs_mig = True

    if tool == "antigravity":
        if MARKER not in data:
            return {
                "installed": False,
                "hook_entries": 0,
                "connection_id": None,
                "needs_migration": False,
                "legacy_paths": [],
                "has_conflict": False,
                "conflict_detail": None,
            }
        block = data[MARKER]
        if not isinstance(block, dict):
            return {
                "installed": False,
                "hook_entries": 0,
                "connection_id": None,
                "needs_migration": False,
                "legacy_paths": [],
                "has_conflict": True,
                "conflict_detail": f"Top-level '{MARKER}' key is not a JSON object.",
            }
        for ev, items in block.items():
            if not isinstance(items, list):
                return {
                    "installed": False,
                    "hook_entries": 0,
                    "connection_id": None,
                    "needs_migration": False,
                    "legacy_paths": [],
                    "has_conflict": True,
                    "conflict_detail": f"Antigravity '{MARKER}.{ev}' is not an array.",
                }
            for item in items:
                if ev == "PostToolUse" and isinstance(item, dict) and isinstance(item.get("hooks"), list):
                    for h in item["hooks"]:
                        kind, info, cid = _classify_hook_item(h, tool, home, script_path)
                        if kind == "not_ours":
                            return {
                                "installed": False,
                                "hook_entries": 0,
                                "connection_id": None,
                                "needs_migration": False,
                                "legacy_paths": [],
                                "has_conflict": True,
                                "conflict_detail": f"Foreign entry found inside '{MARKER}.PostToolUse'.",
                            }
                        expected = (
                            {
                                "type": "command",
                                "command": _build_hook_command(script_path, "--antigravity-hook", ev, cid),
                                "timeout": 5,
                            }
                            if cid
                            else None
                        )
                        record(kind, info, cid, h == expected)
                else:
                    kind, info, cid = _classify_hook_item(item, tool, home, script_path)
                    if kind == "not_ours":
                        return {
                            "installed": False,
                            "hook_entries": 0,
                            "connection_id": None,
                            "needs_migration": False,
                            "legacy_paths": [],
                            "has_conflict": True,
                            "conflict_detail": f"Foreign entry found inside '{MARKER}.{ev}'.",
                        }
                    expected = (
                        {
                            "type": "command",
                            "command": _build_hook_command(script_path, "--antigravity-hook", ev, cid),
                            "timeout": 5,
                        }
                        if cid and ev in ANTIGRAVITY_EVENTS
                        else None
                    )
                    record(kind, info, cid, item == expected)
        if set(block.keys()) != set(ANTIGRAVITY_EVENTS) or found != 3:
            needs_mig = True

    elif tool == "cursor":
        if "version" in data and (isinstance(data["version"], bool) or not isinstance(data["version"], int)):
            return {
                "installed": False,
                "hook_entries": 0,
                "connection_id": None,
                "needs_migration": False,
                "legacy_paths": [],
                "has_conflict": True,
                "conflict_detail": "Cursor 'version' field is not an integer.",
            }
        hooks = data.get("hooks")
        if hooks is not None:
            if not isinstance(hooks, dict):
                return {
                    "installed": False,
                    "hook_entries": 0,
                    "connection_id": None,
                    "needs_migration": False,
                    "legacy_paths": [],
                    "has_conflict": True,
                    "conflict_detail": "Cursor 'hooks' field is not a JSON object.",
                }
            covered: set[str] = set()
            for ev, items in hooks.items():
                if not isinstance(items, list):
                    return {
                        "installed": False,
                        "hook_entries": 0,
                        "connection_id": None,
                        "needs_migration": False,
                        "legacy_paths": [],
                        "has_conflict": True,
                        "conflict_detail": f"Cursor 'hooks.{ev}' is not an array.",
                    }
                ev_count = 0
                for item in items:
                    kind, info, cid = _classify_hook_item(item, tool, home, script_path)
                    if kind != "not_ours":
                        ev_count += 1
                        ok = cid is not None and ev in CURSOR_EVENTS and item == _expected_cursor_item(ev, script_path, cid)
                        record(kind, info, cid, ok)
                if ev_count == 1 and ev in CURSOR_EVENTS:
                    covered.add(ev)
                elif ev_count > 1:
                    needs_mig = True
            if found > 0 and covered != set(CURSOR_EVENTS):
                needs_mig = True

    else:
        if tool == "codex":
            if "hooks" in data:
                if not isinstance(data["hooks"], dict):
                    return {
                        "installed": False,
                        "hook_entries": 0,
                        "connection_id": None,
                        "needs_migration": False,
                        "legacy_paths": [],
                        "has_conflict": True,
                        "conflict_detail": "Codex 'hooks' field is not a JSON object.",
                    }
                container = data["hooks"]
            elif any(ev in data for ev in CODEX_EVENTS):
                container = data
            else:
                container = {}
        elif "hooks" in data:
            if not isinstance(data["hooks"], dict):
                return {
                    "installed": False,
                    "hook_entries": 0,
                    "connection_id": None,
                    "needs_migration": False,
                    "legacy_paths": [],
                    "has_conflict": True,
                    "conflict_detail": "'hooks' field is not a JSON object.",
                }
            container = data["hooks"]
        else:
            container = {}

        target_events = set(TOOL_EVENTS[tool])
        covered = set()
        for ev, groups in container.items():
            if not isinstance(groups, list):
                if ev in target_events:
                    return {
                        "installed": False,
                        "hook_entries": 0,
                        "connection_id": None,
                        "needs_migration": False,
                        "legacy_paths": [],
                        "has_conflict": True,
                        "conflict_detail": f"Expected array for hook event '{ev}'.",
                    }
                continue
            ev_count = 0
            for group in groups:
                if not isinstance(group, dict):
                    continue
                if isinstance(group.get("hooks"), list):
                    for h in group["hooks"]:
                        kind, info, cid = _classify_hook_item(h, tool, home, script_path)
                        if kind != "not_ours":
                            ev_count += 1
                            ok = cid is not None and ev in target_events and h == _expected_matcher_item(tool, ev, script_path, cid)
                            record(kind, info, cid, ok)
                else:
                    kind, info, cid = _classify_hook_item(group, tool, home, script_path)
                    if kind != "not_ours":
                        ev_count += 1
                        record(kind, info, cid, False)
            if ev_count == 1 and ev in target_events:
                covered.add(ev)
            elif ev_count > 1:
                needs_mig = True
        if found > 0 and covered != target_events:
            needs_mig = True

    if len(conn_ids) > 1 or (found > 0 and missing_conn):
        needs_mig = True
    resolved_cid = next(iter(conn_ids)) if (len(conn_ids) == 1 and not missing_conn) else None
    return {
        "installed": found > 0,
        "hook_entries": found,
        "connection_id": resolved_cid,
        "needs_migration": needs_mig,
        "legacy_paths": sorted(set(legacy_paths)),
        "has_conflict": False,
        "conflict_detail": None,
    }


def _merge_matcher_hooks(
    container: dict[str, Any],
    tool: str,
    events: tuple[str, ...],
    matcher_events: set[str],
    matcher_value: str,
    script_path: Path,
    connection_id: str,
    home: Path,
    display_path: str,
) -> bool:
    changed = False
    for event in events:
        existing_groups = container.get(event)
        if existing_groups is None:
            groups: list[Any] = []
        elif isinstance(existing_groups, list):
            groups = list(existing_groups)
        else:
            raise InstallerError(f"Expected list for hook event '{event}' in {display_path}")

        desired = _expected_matcher_item(tool, event, script_path, connection_id)
        found = False
        new_groups: list[Any] = []
        for group in groups:
            if not isinstance(group, dict):
                new_groups.append(group)
                continue
            hooks = group.get("hooks")
            if isinstance(hooks, list):
                cleaned: list[Any] = []
                for hook in hooks:
                    kind, info, _ = _classify_hook_item(hook, tool, home, script_path)
                    if kind == "ambiguous":
                        raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
                    if kind == "managed":
                        if not found:
                            cleaned.append(desired)
                            found = True
                            if hook != desired:
                                changed = True
                        else:
                            changed = True
                    else:
                        cleaned.append(hook)
                if cleaned:
                    updated = dict(group)
                    updated["hooks"] = cleaned
                    new_groups.append(updated)
                else:
                    changed = True
            else:
                kind, info, _ = _classify_hook_item(group, tool, home, script_path)
                if kind == "ambiguous":
                    raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
                if kind == "managed":
                    changed = True
                else:
                    new_groups.append(group)

        if not found:
            new_entry: dict[str, Any] = {"hooks": [desired]}
            if event in matcher_events:
                new_entry["matcher"] = matcher_value
            new_groups.append(new_entry)
            changed = True

        if container.get(event) != new_groups:
            container[event] = new_groups
            changed = True
    return changed


def _remove_matcher_hooks(
    container: dict[str, Any],
    tool: str,
    home: Path,
    script_path: Path,
    display_path: str,
) -> bool:
    changed = False
    for event in list(container.keys()):
        groups = container.get(event)
        if not isinstance(groups, list):
            continue
        new_groups: list[Any] = []
        ev_changed = False
        for group in groups:
            if not isinstance(group, dict):
                new_groups.append(group)
                continue
            hooks = group.get("hooks")
            if isinstance(hooks, list):
                filtered: list[Any] = []
                for h in hooks:
                    kind, info, _ = _classify_hook_item(h, tool, home, script_path)
                    if kind == "ambiguous":
                        raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
                    if kind == "managed":
                        ev_changed = True
                    else:
                        filtered.append(h)
                if len(filtered) != len(hooks):
                    ev_changed = True
                    if filtered:
                        updated = dict(group)
                        updated["hooks"] = filtered
                        new_groups.append(updated)
                else:
                    new_groups.append(group)
            else:
                kind, info, _ = _classify_hook_item(group, tool, home, script_path)
                if kind == "ambiguous":
                    raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
                if kind == "managed":
                    ev_changed = True
                else:
                    new_groups.append(group)
        if ev_changed:
            changed = True
            if new_groups:
                container[event] = new_groups
            else:
                del container[event]
    return changed


def _build_installed_bytes(
    tool: str,
    raw_bytes: bytes | None,
    home: Path,
    script_path: Path,
    connection_id: str,
    display_path: str,
) -> tuple[bytes, bool]:
    if tool == "opencode":
        desired = _opencode_plugin_source(script_path, connection_id)
        if raw_bytes is not None:
            current = raw_bytes.decode("utf-8", errors="replace")
            if not _is_managed_opencode_plugin(current):
                raise InstallerError(f"Existing file lacks {MARKER} marker, refusing to overwrite: {display_path}")
            if current == desired:
                return raw_bytes, False
        return desired.encode("utf-8"), True

    data = _load_json_object_strict(raw_bytes, display_path) if raw_bytes is not None else {}
    changed = False

    if tool == "claude":
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise InstallerError(f"Expected 'hooks' object in {display_path}")
        changed = _merge_matcher_hooks(
            hooks, tool, CLAUDE_EVENTS, {"PreToolUse", "PostToolUse"}, "*", script_path, connection_id, home, display_path
        )
    elif tool == "codex":
        if "hooks" in data:
            if not isinstance(data["hooks"], dict):
                raise InstallerError(f"Expected 'hooks' object in {display_path}")
            container = data["hooks"]
        elif any(ev in data for ev in CODEX_EVENTS):
            container = data
        else:
            data["hooks"] = {}
            container = data["hooks"]
        changed = _merge_matcher_hooks(
            container, tool, CODEX_EVENTS, {"PreToolUse", "PostToolUse"}, ".*", script_path, connection_id, home, display_path
        )
    elif tool == "dsh":
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise InstallerError(f"Expected 'hooks' object in {display_path}")
        changed = _merge_matcher_hooks(
            hooks, tool, DSH_EVENTS, {"PreToolUse", "PostToolUse"}, ".*", script_path, connection_id, home, display_path
        )
    elif tool == "gemini":
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise InstallerError(f"Expected 'hooks' object in {display_path}")
        changed = _merge_matcher_hooks(
            hooks, tool, GEMINI_EVENTS, {"BeforeTool", "AfterTool"}, ".*", script_path, connection_id, home, display_path
        )
    elif tool == "antigravity":
        desired_block = _expected_antigravity_block(script_path, connection_id)
        if data.get(MARKER) != desired_block:
            data[MARKER] = desired_block
            changed = True
    elif tool == "cursor":
        if "version" not in data:
            data["version"] = 1
            changed = True
        elif isinstance(data["version"], bool) or not isinstance(data["version"], int):
            raise InstallerError(f"Cursor 'version' field is not an integer in {display_path}")
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise InstallerError(f"Expected 'hooks' object in {display_path}")
        for ev in CURSOR_EVENTS:
            existing = hooks.get(ev)
            if existing is None:
                items: list[Any] = []
            elif isinstance(existing, list):
                items = list(existing)
            else:
                raise InstallerError(f"Expected list for Cursor hook '{ev}' in {display_path}")
            desired_entry = _expected_cursor_item(ev, script_path, connection_id)
            new_items: list[Any] = []
            replaced = False
            for item in items:
                kind, info, _ = _classify_hook_item(item, tool, home, script_path)
                if kind == "ambiguous":
                    raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
                if kind == "managed":
                    if not replaced:
                        new_items.append(desired_entry)
                        replaced = True
                        if item != desired_entry:
                            changed = True
                    else:
                        changed = True
                else:
                    new_items.append(item)
            if not replaced:
                new_items.append(desired_entry)
                changed = True
            if hooks.get(ev) != new_items:
                hooks[ev] = new_items
                changed = True

    if not changed and raw_bytes is not None:
        return raw_bytes, False
    return _dump_json(data).encode("utf-8"), True


def _build_uninstalled_bytes(
    tool: str,
    raw_bytes: bytes,
    home: Path,
    script_path: Path,
    display_path: str,
) -> tuple[bytes | None, bool]:
    if tool == "opencode":
        text = raw_bytes.decode("utf-8", errors="replace")
        if not _is_managed_opencode_plugin(text):
            raise InstallerError(f"Existing file lacks {MARKER} marker, refusing to delete: {display_path}")
        return None, True

    data = _load_json_object_strict(raw_bytes, display_path)
    changed = False
    if tool == "antigravity":
        insp = _inspect_config(tool, raw_bytes, home, script_path, display_path)
        if insp["has_conflict"]:
            raise InstallerError(f"Hook configuration conflict in {display_path}: {insp['conflict_detail']}")
        if MARKER in data:
            del data[MARKER]
            changed = True
    elif tool == "cursor":
        hooks = data.get("hooks")
        if isinstance(hooks, dict):
            for ev in list(hooks.keys()):
                items = hooks.get(ev)
                if not isinstance(items, list):
                    continue
                filtered: list[Any] = []
                for item in items:
                    kind, info, _ = _classify_hook_item(item, tool, home, script_path)
                    if kind == "ambiguous":
                        raise InstallerError(f"Hook configuration conflict in {display_path}: {info}")
                    if kind == "managed":
                        changed = True
                    else:
                        filtered.append(item)
                if filtered:
                    if len(filtered) != len(items):
                        hooks[ev] = filtered
                else:
                    if items:
                        del hooks[ev]
            if changed and not hooks:
                del data["hooks"]
    elif tool == "codex":
        if "hooks" in data:
            if not isinstance(data["hooks"], dict):
                raise InstallerError(f"Expected 'hooks' object in {display_path}")
            changed = _remove_matcher_hooks(data["hooks"], tool, home, script_path, display_path)
            if changed and not data["hooks"]:
                del data["hooks"]
        else:
            changed = _remove_matcher_hooks(data, tool, home, script_path, display_path)
    else:
        hooks = data.get("hooks")
        if isinstance(hooks, dict):
            changed = _remove_matcher_hooks(hooks, tool, home, script_path, display_path)
            if changed and not hooks:
                del data["hooks"]

    if not changed:
        return raw_bytes, False
    return _dump_json(data).encode("utf-8"), True


# ---------------------------------------------------------------------------
# Operations: status, preview, install, uninstall/disconnect, restore, rollback
# ---------------------------------------------------------------------------


def _rollback(
    entries: list[JournalEntry], home: Path, expected_uid: int
) -> tuple[list[str], list[str], list[str], list[str]]:
    rolled_back: list[str] = []
    skipped_concurrent: list[str] = []
    failed_paths: list[str] = []
    retained_backups: list[str] = []

    def retain_backup(entry: JournalEntry) -> None:
        if entry.backup_path and entry.backup_path not in retained_backups:
            retained_backups.append(_redact_path(entry.backup_path, home))

    for entry in reversed(entries):
        if _ROLLBACK_ORDER_HOOK is not None:
            _ROLLBACK_ORDER_HOOK(entry.tool)
        parts = entry.rel_path.split("/")
        display = f"~/{entry.rel_path}"
        max_bytes = MAX_PLUGIN_BYTES if entry.tool == "opencode" else MAX_CONFIG_BYTES
        try:
            if _BEFORE_ROLLBACK_HOOK is not None:
                _BEFORE_ROLLBACK_HOOK(entry.tool)
            opened = _open_dir_chain(home, parts[:-1], create_if_missing=False, expected_uid=expected_uid)
            if opened is None:
                failed_paths.append(display)
                retain_backup(entry)
                continue
            dir_fd, _ = opened
            try:
                with _directory_lock(dir_fd, display):
                    live = _read_snapshot_in_dir(dir_fd, parts[-1], display, max_bytes, expected_uid)
                    if entry.post_existed:
                        mode_ok = entry.post_mode is None or live.mode == entry.post_mode
                        if not (
                            live.existed
                            and live.dev == entry.post_dev
                            and live.ino == entry.post_ino
                            and mode_ok
                            and live.sha256 == entry.post_sha256
                        ):
                            skipped_concurrent.append(display)
                            retain_backup(entry)
                            continue
                    elif live.existed:
                        skipped_concurrent.append(display)
                        retain_backup(entry)
                        continue

                    if entry.pre.existed and entry.pre.raw_bytes is not None:
                        _atomic_write_in_dir(
                            dir_fd, parts[-1], display, entry.pre.raw_bytes, entry.pre.mode, live, expected_uid
                        )
                    elif live.existed:
                        _reverify_target(dir_fd, parts[-1], display, live, expected_uid)
                        os.unlink(parts[-1], dir_fd=dir_fd)
                        try:
                            os.fsync(dir_fd)
                        except OSError:
                            pass
                    rolled_back.append(entry.tool)
            finally:
                os.close(dir_fd)
        except Exception:
            failed_paths.append(display)
            retain_backup(entry)
    return rolled_back, skipped_concurrent, failed_paths, retained_backups


def _tool_status(tool: str, home: Path, script_path: Path, expected_uid: int) -> dict[str, Any]:
    rel = RELATIVE_CONFIG_PATH[tool]
    path = home / rel
    display = f"~/{rel}"
    detected = _detect_tool(tool, home)
    max_bytes = MAX_PLUGIN_BYTES if tool == "opencode" else MAX_CONFIG_BYTES
    installed = False
    events_count = 0
    connection_id: str | None = None
    needs_migration = False
    legacy_paths: list[str] = []
    has_conflict = False
    error: str | None = None
    connection_state = "not_connected"
    bridge_detected = _detect_dsh_bridge(home, expected_uid) if tool == "dsh" else None

    note = ""
    if tool == "codex":
        note = "Run /hooks inside Codex to trust newly added hooks. config.toml is never modified."
    elif tool == "antigravity":
        note = "Hooks PreInvocation/PostToolUse/Stop only (no PreToolUse); always outputs {}."
    elif tool == "dsh":
        if bridge_detected:
            note = "DSH hook bridge plugin detected."
        else:
            note = "Requires a DSH hook bridge plugin (e.g. @deepseek-ai/dsh-hooks-codex); not installed automatically."

    config_exists = False
    try:
        snap = _read_snapshot(home, rel, max_bytes, expected_uid)
        config_exists = snap.existed
        if snap.existed and snap.raw_bytes is not None:
            insp = _inspect_config(tool, snap.raw_bytes, home, script_path, display)
            installed = insp["installed"]
            events_count = insp["hook_entries"]
            connection_id = insp["connection_id"]
            needs_migration = insp["needs_migration"]
            legacy_paths = insp["legacy_paths"]
            has_conflict = insp["has_conflict"]
            if has_conflict:
                error = insp["conflict_detail"]
                connection_state = "error"
            elif needs_migration:
                connection_state = "error"
            elif installed:
                # Disk existence NEVER reports 'connected'; wait for real event handshake.
                connection_state = "pending_handshake"
    except InstallerError as exc:
        config_exists = os.path.lexists(path)
        has_conflict = True
        error = str(exc)
        connection_state = "error"

    return {
        "tool": tool,
        "detected": detected,
        "config_path": str(path),
        "config_path_display": display,
        "config_exists": config_exists,
        "installed": installed,
        "hook_entries": events_count,
        "connection_id": connection_id,
        "connection_state": connection_state,
        "needs_migration": needs_migration,
        "legacy_paths": legacy_paths,
        "has_conflict": has_conflict,
        "bridge_detected": bridge_detected,
        "error": error,
        "note": note,
    }


def _apply_install(
    tool: str,
    home: Path,
    script_path: Path,
    dry_run: bool,
    explicit_conn_id: str | None,
    expected_sha256: str | None,
    expected_uid: int,
    want_diff: bool,
) -> tuple[dict[str, Any], JournalEntry | None]:
    rel = RELATIVE_CONFIG_PATH[tool]
    parts = rel.split("/")
    display = f"~/{rel}"
    max_bytes = MAX_PLUGIN_BYTES if tool == "opencode" else MAX_CONFIG_BYTES
    default_mode = 0o644 if tool == "opencode" else 0o600

    # Dry-run path: read-only, never creates directories or backup files.
    if dry_run:
        snap = _read_snapshot(home, rel, max_bytes, expected_uid)
        if expected_sha256 is not None and snap.sha256 != expected_sha256.lower():
            raise InstallerError(f"File changed after preview (SHA-256 mismatch): {display}")
        insp = _inspect_config(tool, snap.raw_bytes, home, script_path, display) if snap.existed and snap.raw_bytes is not None else None
        if insp and insp["has_conflict"]:
            raise InstallerError(f"Hook configuration conflict in {display}: {insp['conflict_detail']}")
        can_reuse = (
            insp is not None
            and insp["installed"]
            and not insp["needs_migration"]
            and _is_valid_connection_id(insp["connection_id"])
            and (explicit_conn_id is None or explicit_conn_id == insp["connection_id"])
        )
        conn_id = insp["connection_id"] if can_reuse else (explicit_conn_id or _new_connection_id())
        new_bytes, changed = _build_installed_bytes(tool, snap.raw_bytes, home, script_path, conn_id, display)
        unchanged = snap.existed and not changed and new_bytes == snap.raw_bytes
        old_text = snap.raw_bytes.decode("utf-8") if snap.existed and snap.raw_bytes is not None else ""
        new_text = new_bytes.decode("utf-8")
        diff = _make_unified_diff(old_text, new_text, display, home) if (want_diff and not unchanged) else ""
        res: dict[str, Any] = {
            "tool": tool,
            "action": "unchanged" if unchanged else "would_write",
            "path": str(home / rel),
            "path_display": display,
            "connection_id": conn_id,
            "connection_state": "pending_handshake",
            "sha256": snap.sha256,
        }
        if want_diff:
            res["diff"] = diff
        return res, None

    opened = _open_dir_chain(home, parts[:-1], create_if_missing=True, expected_uid=expected_uid)
    assert opened is not None
    dir_fd, _ = opened
    post_commit_error: _PostCommitError | None = None
    try:
        with _directory_lock(dir_fd, display):
            snap = _read_snapshot_in_dir(dir_fd, parts[-1], display, max_bytes, expected_uid)
            if expected_sha256 is not None and snap.sha256 != expected_sha256.lower():
                raise InstallerError(f"File changed after preview (SHA-256 mismatch): {display}")
            insp = _inspect_config(tool, snap.raw_bytes, home, script_path, display) if snap.existed and snap.raw_bytes is not None else None
            if insp and insp["has_conflict"]:
                raise InstallerError(f"Hook configuration conflict in {display}: {insp['conflict_detail']}")
            can_reuse = (
                insp is not None
                and insp["installed"]
                and not insp["needs_migration"]
                and _is_valid_connection_id(insp["connection_id"])
                and (explicit_conn_id is None or explicit_conn_id == insp["connection_id"])
            )
            conn_id = insp["connection_id"] if can_reuse else (explicit_conn_id or _new_connection_id())
            new_bytes, changed = _build_installed_bytes(tool, snap.raw_bytes, home, script_path, conn_id, display)
            if snap.existed and not changed and new_bytes == snap.raw_bytes:
                return (
                    {
                        "tool": tool,
                        "action": "unchanged",
                        "path": str(home / rel),
                        "path_display": display,
                        "connection_id": conn_id,
                        "connection_state": "pending_handshake",
                    },
                    None,
                )
            backup_path: Path | None = None
            if snap.existed and snap.raw_bytes is not None:
                backup_path = _make_private_backup_in_dir(dir_fd, parts[-1], snap.raw_bytes, (home / rel).parent)
            mode = snap.mode if snap.existed else default_mode
            post_dev, post_ino, post_sha, post_mode = _atomic_write_in_dir(
                dir_fd, parts[-1], display, new_bytes, mode, snap, expected_uid
            )
            journal = JournalEntry(
                tool,
                rel,
                snap,
                True,
                post_dev,
                post_ino,
                post_sha,
                post_mode=post_mode,
                backup_path=str(backup_path) if backup_path else None,
            )
            try:
                if _POST_WRITE_HOOK is not None:
                    _POST_WRITE_HOOK(tool)
            except Exception as exc:
                post_commit_error = _PostCommitError(exc, journal)
            else:
                return (
                    {
                        "tool": tool,
                        "action": "installed",
                        "path": str(home / rel),
                        "path_display": display,
                        "backup": str(backup_path) if backup_path else None,
                        "connection_id": conn_id,
                        "connection_state": "pending_handshake",
                    },
                    journal,
                )
    finally:
        os.close(dir_fd)
    assert post_commit_error is not None
    raise post_commit_error


def _apply_uninstall(
    tool: str,
    home: Path,
    script_path: Path,
    dry_run: bool,
    expected_sha256: str | None,
    expected_uid: int,
    want_diff: bool,
) -> tuple[dict[str, Any], JournalEntry | None]:
    rel = RELATIVE_CONFIG_PATH[tool]
    parts = rel.split("/")
    display = f"~/{rel}"
    max_bytes = MAX_PLUGIN_BYTES if tool == "opencode" else MAX_CONFIG_BYTES

    if dry_run:
        snap = _read_snapshot(home, rel, max_bytes, expected_uid)
        if expected_sha256 is not None and snap.sha256 != expected_sha256.lower():
            raise InstallerError(f"File changed after preview (SHA-256 mismatch): {display}")
        if not snap.existed or snap.raw_bytes is None:
            res: dict[str, Any] = {
                "tool": tool,
                "action": "absent",
                "path": str(home / rel),
                "path_display": display,
                "connection_state": "not_connected",
            }
            if want_diff:
                res["diff"] = ""
            return res, None
        new_bytes, changed = _build_uninstalled_bytes(tool, snap.raw_bytes, home, script_path, display)
        old_text = snap.raw_bytes.decode("utf-8")
        new_text = new_bytes.decode("utf-8") if new_bytes is not None else ""
        action = "unchanged" if not changed else ("would_remove" if new_bytes is None else "would_write")
        res = {
            "tool": tool,
            "action": action,
            "path": str(home / rel),
            "path_display": display,
            "connection_state": "not_connected" if changed else "pending_handshake",
        }
        if want_diff:
            res["diff"] = _make_unified_diff(old_text, new_text, display, home) if changed else ""
        return res, None

    opened = _open_dir_chain(home, parts[:-1], create_if_missing=False, expected_uid=expected_uid)
    if opened is None:
        return (
            {
                "tool": tool,
                "action": "absent",
                "path": str(home / rel),
                "path_display": display,
                "connection_state": "not_connected",
            },
            None,
        )
    dir_fd, _ = opened
    post_commit_error: _PostCommitError | None = None
    try:
        with _directory_lock(dir_fd, display):
            snap = _read_snapshot_in_dir(dir_fd, parts[-1], display, max_bytes, expected_uid)
            if expected_sha256 is not None and snap.sha256 != expected_sha256.lower():
                raise InstallerError(f"File changed after preview (SHA-256 mismatch): {display}")
            if not snap.existed or snap.raw_bytes is None:
                return (
                    {
                        "tool": tool,
                        "action": "absent",
                        "path": str(home / rel),
                        "path_display": display,
                        "connection_state": "not_connected",
                    },
                    None,
                )
            new_bytes, changed = _build_uninstalled_bytes(tool, snap.raw_bytes, home, script_path, display)
            if not changed:
                return (
                    {
                        "tool": tool,
                        "action": "unchanged",
                        "path": str(home / rel),
                        "path_display": display,
                        "connection_state": "not_connected",
                    },
                    None,
                )
            backup_path = _make_private_backup_in_dir(dir_fd, parts[-1], snap.raw_bytes, (home / rel).parent)
            if new_bytes is None:
                _reverify_target(dir_fd, parts[-1], display, snap, expected_uid)
                os.unlink(parts[-1], dir_fd=dir_fd)
                try:
                    os.fsync(dir_fd)
                except OSError:
                    pass
                journal = JournalEntry(
                    tool, rel, snap, False, None, None, None, post_mode=None, backup_path=str(backup_path)
                )
            else:
                post_dev, post_ino, post_sha, post_mode = _atomic_write_in_dir(
                    dir_fd, parts[-1], display, new_bytes, snap.mode, snap, expected_uid
                )
                journal = JournalEntry(
                    tool,
                    rel,
                    snap,
                    True,
                    post_dev,
                    post_ino,
                    post_sha,
                    post_mode=post_mode,
                    backup_path=str(backup_path),
                )
            try:
                if _POST_WRITE_HOOK is not None:
                    _POST_WRITE_HOOK(tool)
            except Exception as exc:
                post_commit_error = _PostCommitError(exc, journal)
            else:
                return (
                    {
                        "tool": tool,
                        "action": "uninstalled",
                        "path": str(home / rel),
                        "path_display": display,
                        "backup": str(backup_path),
                        "connection_state": "not_connected",
                    },
                    journal,
                )
    finally:
        os.close(dir_fd)
    assert post_commit_error is not None
    raise post_commit_error


def _apply_restore(
    tool: str,
    home: Path,
    backup_path: Path,
    dry_run: bool,
    expected_sha256: str | None,
    expected_uid: int,
) -> dict[str, Any]:
    rel = RELATIVE_CONFIG_PATH[tool]
    parts = rel.split("/")
    display = f"~/{rel}"
    max_bytes = MAX_PLUGIN_BYTES if tool == "opencode" else MAX_CONFIG_BYTES
    bak_resolved = backup_path.expanduser()
    bak_display = _redact_path(str(bak_resolved), home)

    try:
        bak_fd = os.open(str(bak_resolved), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise InstallerError(f"Refusing to restore from symlink: {bak_display}") from exc
        raise InstallerError(f"Cannot open backup file: {bak_display}") from exc
    try:
        bst = os.fstat(bak_fd)
        if not stat.S_ISREG(bst.st_mode):
            raise InstallerError(f"Backup is not a regular file: {bak_display}")
        if bst.st_uid != expected_uid:
            raise InstallerError(f"Backup ownership mismatch: {bak_display}")
        if bst.st_nlink > 1:
            raise InstallerError(f"Refusing hardlinked backup: {bak_display}")
        if stat.S_IMODE(bst.st_mode) & 0o022:
            raise InstallerError(f"Backup has insecure writable permissions: {bak_display}")
        if bst.st_size > max_bytes:
            raise InstallerError(f"Backup file too large: {bak_display}")
        raw_backup = b""
        while True:
            chunk = os.read(bak_fd, 16384)
            if not chunk:
                break
            raw_backup += chunk
            if len(raw_backup) > max_bytes:
                raise InstallerError(f"Backup file too large: {bak_display}")
    finally:
        os.close(bak_fd)

    if tool != "opencode":
        _load_json_object_strict(raw_backup, bak_display)

    if dry_run:
        snap = _read_snapshot(home, rel, max_bytes, expected_uid)
        if expected_sha256 is not None and snap.sha256 != expected_sha256.lower():
            raise InstallerError(f"File changed after preview (SHA-256 mismatch): {display}")
        old_text = snap.raw_bytes.decode("utf-8") if snap.existed and snap.raw_bytes is not None else ""
        new_text = raw_backup.decode("utf-8")
        return {
            "tool": tool,
            "action": "would_restore",
            "path_display": display,
            "diff": _make_unified_diff(old_text, new_text, display, home),
        }

    opened = _open_dir_chain(home, parts[:-1], create_if_missing=True, expected_uid=expected_uid)
    assert opened is not None
    dir_fd, _ = opened
    try:
        with _directory_lock(dir_fd, display):
            snap = _read_snapshot_in_dir(dir_fd, parts[-1], display, max_bytes, expected_uid)
            if expected_sha256 is not None and snap.sha256 != expected_sha256.lower():
                raise InstallerError(f"File changed after preview (SHA-256 mismatch): {display}")
            safety_backup: Path | None = None
            if snap.existed and snap.raw_bytes is not None:
                safety_backup = _make_private_backup_in_dir(dir_fd, parts[-1], snap.raw_bytes, (home / rel).parent)
            mode = snap.mode if snap.existed else (0o644 if tool == "opencode" else 0o600)
            _atomic_write_in_dir(dir_fd, parts[-1], display, raw_backup, mode, snap, expected_uid)
            return {
                "tool": tool,
                "action": "restored",
                "path_display": display,
                "backup": str(safety_backup) if safety_backup else None,
            }
    finally:
        os.close(dir_fd)


def _resolve_targets(target: str) -> list[str]:
    norm = target.strip().lower()
    if norm == "all":
        return list(ALL_TOOLS)
    if norm not in ALL_TOOLS:
        raise InstallerError(f"Unknown tool '{target}'. Choose one of: {', '.join(ALL_TOOLS)}, all")
    return [norm]


def _build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--dry-run", action="store_true", default=argparse.SUPPRESS, help="Show planned edits without modifying files")
    common.add_argument("--diff", action="store_true", default=argparse.SUPPRESS, help="Print redacted unified diff")
    common.add_argument("--home", type=Path, default=argparse.SUPPRESS, help="Override target home directory")
    common.add_argument("--notify-script", type=Path, default=argparse.SUPPRESS, help="Override notify-stage.sh path (dev/offline tests)")
    common.add_argument("--connection-id", type=str, default=argparse.SUPPRESS, help="Explicit generation connection_id")
    common.add_argument("--expected-sha256", type=str, default=argparse.SUPPRESS, help="Require target SHA-256 to match before write")
    common.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help="Output JSON")

    parser = argparse.ArgumentParser(
        description="Configure Orca Pet Stage hooks for AI coding tools.",
        parents=[common],
    )
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("status", parents=[common], help="Inspect tool detection and hook status")

    p_prev = sub.add_parser("preview", parents=[common], help="Preview redacted diff without writing")
    p_prev.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)}) or 'all'")

    p_install = sub.add_parser("install", parents=[common], help="Install or migrate orca-pet-stage hooks")
    p_install.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)}) or 'all'")

    p_uninstall = sub.add_parser("uninstall", parents=[common], help="Remove orca-pet-stage hooks only")
    p_uninstall.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)}) or 'all'")

    p_disconnect = sub.add_parser("disconnect", parents=[common], help="Disconnect tool (alias for uninstall)")
    p_disconnect.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)}) or 'all'")

    p_restore = sub.add_parser("restore", parents=[common], help="Restore a tool config from backup")
    p_restore.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)})")
    p_restore.add_argument("--backup", type=Path, required=True, help="Path to backup file")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    dry_run = bool(getattr(args, "dry_run", False))
    want_diff = bool(getattr(args, "diff", False)) or args.command == "preview"
    emit_json = bool(getattr(args, "json", False))
    home_arg = getattr(args, "home", None)
    script_arg = getattr(args, "notify_script", None)
    explicit_conn_id = getattr(args, "connection_id", None)
    expected_sha256 = getattr(args, "expected_sha256", None)

    expected_uid = os.getuid()
    home = Path(os.path.realpath((home_arg if home_arg is not None else Path.home()).expanduser()))
    canonical_script = home / RELATIVE_STABLE_NOTIFY
    using_custom_script = script_arg is not None
    script_path = Path(os.path.abspath(str(script_arg.expanduser()))) if using_custom_script else canonical_script

    if explicit_conn_id is not None and not _is_valid_connection_id(explicit_conn_id):
        print("ERROR: Invalid --connection-id (allowed: [A-Za-z0-9._-]{1,128})", file=sys.stderr)
        return 2
    if expected_sha256 is not None and not SHA256_RE.match(expected_sha256):
        print("ERROR: Invalid --expected-sha256 (expected 64 hex chars)", file=sys.stderr)
        return 2

    if using_custom_script and script_path != canonical_script and not emit_json and args.command in ("install", "preview"):
        print(
            f"WARN: Using custom --notify-script outside ~/{RELATIVE_STABLE_NOTIFY}; production hooks should use the stable installed path.",
            file=sys.stderr,
        )

    if args.command == "status":
        rows = [_tool_status(t, home, script_path, expected_uid) for t in ALL_TOOLS]
        if emit_json:
            print(json.dumps({"home": str(home), "notify_script": str(script_path), "tools": rows}, indent=2, ensure_ascii=False))
            return 0
        print(f"Home: {_redact_path(str(home), home)}")
        print(f"Notify script: {_redact_path(str(script_path), home)}")
        print("")
        print(f"{'Tool':<12} {'Detected':<9} {'State':<18} {'Config'}")
        print("-" * 76)
        for row in rows:
            det = "yes" if row["detected"] else "no"
            if row["error"]:
                st = "error"
            elif row["needs_migration"]:
                st = "needs_migration"
            elif row["installed"]:
                st = f"pending ({row['hook_entries']})"
            else:
                st = "not_connected"
            print(f"{row['tool']:<12} {det:<9} {st:<18} {row['config_path_display']}")
            if row["error"]:
                print(f"  ERROR: {row['error']}")
            elif row["needs_migration"]:
                print("  note: Legacy hook path or outdated format; re-run install to migrate.")
            elif row["note"] and (row["installed"] or not row["detected"] or row["tool"] == "dsh"):
                print(f"  note: {row['note']}")
        return 0

    if args.command == "restore":
        try:
            targets = _resolve_targets(args.target)
            if len(targets) != 1:
                raise InstallerError("restore requires a single tool name.")
            result = _apply_restore(targets[0], home, args.backup, dry_run, expected_sha256, expected_uid)
            if emit_json:
                print(json.dumps(result, indent=2, ensure_ascii=False))
            else:
                print(f"[{result['action']}] {result['tool']}: {result['path_display']}")
                if result.get("diff"):
                    print(result["diff"], end="")
            return 0
        except InstallerError as exc:
            print(f"[error] {args.target}: {exc}", file=sys.stderr)
            return 1

    try:
        targets = _resolve_targets(args.target)
    except InstallerError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    if expected_sha256 is not None and len(targets) != 1:
        print("ERROR: --expected-sha256 requires a single tool target.", file=sys.stderr)
        return 2

    if args.command == "install" and not dry_run:
        try:
            if not using_custom_script:
                _validate_helper_file(canonical_script, expected_uid, True, f"~/{RELATIVE_STABLE_NOTIFY}")
                _validate_helper_file(home / RELATIVE_STABLE_HELPER, expected_uid, True, f"~/{RELATIVE_STABLE_HELPER}")
            else:
                _validate_helper_file(script_path, expected_uid, False, _redact_path(str(script_path), home))
        except InstallerError as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 1

    is_all = args.target.strip().lower() == "all"
    effective_dry_run = dry_run or (args.command == "preview")
    journal: list[JournalEntry] = []
    results: list[dict[str, Any]] = []
    buffered_stdout: list[str] = []
    had_error = False
    rolled_back_all: list[str] = []
    skipped_concurrent_all: list[str] = []
    failed_rollback_all: list[str] = []
    retained_backups_all: list[str] = []
    error_detail: str | None = None
    should_rollback_batch = args.command in ("uninstall", "disconnect", "install") and not effective_dry_run

    for tool in targets:
        try:
            if args.command in ("install", "preview"):
                if is_all and not _detect_tool(tool, home):
                    if emit_json:
                        results.append({"tool": tool, "action": "skipped", "reason": "not_detected"})
                    else:
                        buffered_stdout.append(f"[skip] {tool}: not detected (pass '{args.command} {tool}' to force)")
                    continue
                result, entry = _apply_install(
                    tool,
                    home,
                    script_path,
                    dry_run=effective_dry_run,
                    explicit_conn_id=explicit_conn_id,
                    expected_sha256=expected_sha256,
                    expected_uid=expected_uid,
                    want_diff=want_diff,
                )
            else:
                result, entry = _apply_uninstall(
                    tool,
                    home,
                    script_path,
                    dry_run=effective_dry_run,
                    expected_sha256=expected_sha256,
                    expected_uid=expected_uid,
                    want_diff=want_diff,
                )
            if entry is not None:
                journal.append(entry)
            results.append(result)
            if not emit_json:
                suffix = f" (backup: {result['backup']})" if result.get("backup") else ""
                buffered_stdout.append(f"[{result['action']}] {tool}: {result['path']}{suffix}")
                if result.get("diff"):
                    buffered_stdout.append(result["diff"].rstrip("\n"))
                if args.command in ("install", "preview") and result["action"] in ("installed", "would_write"):
                    if tool == "codex":
                        buffered_stdout.append("  note: open Codex and run /hooks to trust the newly added hooks. config.toml is never modified.")
                    elif tool == "antigravity":
                        buffered_stdout.append("  note: registered PreInvocation, PostToolUse, and Stop (no PreToolUse).")
                    elif tool == "dsh":
                        buffered_stdout.append("  note: DSH uses a hook bridge plugin (e.g. @deepseek-ai/dsh-hooks-codex) to load hooks.json; not installed automatically.")
        except Exception as exc:
            had_error = True
            underlying = exc.underlying if isinstance(exc, _PostCommitError) else exc
            if isinstance(exc, _PostCommitError):
                journal.append(exc.entry)
            error_detail = str(underlying)
            if should_rollback_batch and journal:
                rb, sk, fl, baks = _rollback(journal, home, expected_uid)
                rolled_back_all.extend(rb)
                skipped_concurrent_all.extend(sk)
                failed_rollback_all.extend(fl)
                retained_backups_all.extend(baks)
                rb_set = set(rb)
                results = [r for r in results if r.get("tool") not in rb_set]
                if not emit_json:
                    if rb:
                        print(f"  rollback: restored {', '.join(rb)}", file=sys.stderr)
                    if sk:
                        print(f"  rollback skipped (concurrent change): {', '.join(sk)}", file=sys.stderr)
                    if fl:
                        print(f"  rollback failed: {', '.join(fl)}", file=sys.stderr)
                    if baks:
                        print(f"  retained recoverable backup(s): {', '.join(baks)}", file=sys.stderr)
                journal.clear()
            print(f"[error] {tool}: {underlying}", file=sys.stderr)
            if emit_json:
                results.append({"tool": tool, "action": "error", "error": error_detail})
            if should_rollback_batch and is_all:
                break

    if not emit_json and (not had_error or not should_rollback_batch):
        for line in buffered_stdout:
            print(line)
    if emit_json:
        payload: dict[str, Any] = {"command": args.command, "results": results, "ok": not had_error}
        if had_error:
            payload["error"] = error_detail
            payload["rolled_back"] = rolled_back_all
            payload["skipped_concurrent"] = skipped_concurrent_all
            payload["rollback_failed"] = failed_rollback_all
            payload["retained_backups"] = retained_backups_all
        print(json.dumps(payload, indent=2, ensure_ascii=False))
    return 1 if had_error else 0


if __name__ == "__main__":
    raise SystemExit(main())
