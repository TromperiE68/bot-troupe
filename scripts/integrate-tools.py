#!/usr/bin/env python3
"""Safe, idempotent hook installer for Orca Pet Stage across 7 AI coding tools.

Zero third-party dependencies (Python 3 standard library only).

Subcommands:
  status                    Detect installed tools and integration status
  install <tool|all>        Add orca-pet-stage entries with .bak.<timestamp> backup
  uninstall <tool|all>      Remove only orca-pet-stage entries, preserving user config

Supported tools:
  claude, codex, antigravity, cursor, gemini, dsh, opencode

Options:
  --dry-run                 Print planned actions without writing files
  --home <dir>              Override target home directory (useful for offline tests)
  --notify-script <path>    Override path to notify-stage.sh
  --json                    Emit JSON output for status
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import shlex
import shutil
import stat
import sys
import tempfile
from pathlib import Path
from typing import Any, Callable

MARKER = "orca-pet-stage"
ALL_TOOLS = ("claude", "codex", "antigravity", "cursor", "gemini", "dsh", "opencode")

CLAUDE_EVENTS = ("PreToolUse", "PostToolUse", "Stop", "StopFailure", "PreCompact", "Notification")
CODEX_EVENTS = ("UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Interrupt")
CURSOR_EVENTS = ("beforeSubmitPrompt", "postToolUse", "postToolUseFailure", "preCompact", "stop")
GEMINI_EVENTS = ("BeforeAgent", "BeforeTool", "AfterTool", "AfterAgent", "PreCompress", "Notification")
DSH_EVENTS = ("UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "PreCompact", "Notification", "Stop", "Interrupt")


def _timestamp() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def _quote_cmd(script_path: Path, *args: str) -> str:
    parts = [shlex.quote(str(script_path)), *args]
    return " ".join(parts)


def _is_our_command(command: Any, script_path: Path) -> bool:
    if not isinstance(command, str) or not command:
        return False
    raw_path = str(script_path)
    quoted_path = shlex.quote(raw_path)
    if raw_path in command or quoted_path in command:
        return True
    return MARKER in command and "notify-stage.sh" in command


def _is_our_hook_item(item: Any, script_path: Path) -> bool:
    if not isinstance(item, dict):
        return False
    if item.get("name") == MARKER:
        return True
    return _is_our_command(item.get("command"), script_path)


def _load_json_object(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    text = path.read_text(encoding="utf-8")
    if not text.strip():
        return {}
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON in {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError(f"Expected top-level JSON object in {path}")
    return data


def _dump_json(data: dict[str, Any]) -> str:
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def _make_backup(path: Path) -> Path:
    base = path.with_name(f"{path.name}.bak.{_timestamp()}")
    backup = base
    counter = 1
    while backup.exists():
        backup = path.with_name(f"{base.name}-{counter}")
        counter += 1
    shutil.copy2(path, backup)
    mode = stat.S_IMODE(os.lstat(path).st_mode)
    os.chmod(backup, mode)
    return backup


def _write_file_preserving_mode(path: Path, content: str, default_mode: int = 0o600) -> Path | None:
    path.parent.mkdir(parents=True, exist_ok=True)
    backup: Path | None = None
    mode = default_mode
    if path.is_symlink():
        raise ValueError(f"Refusing to modify symlink directly: {path}")
    if path.exists():
        st = os.lstat(path)
        mode = stat.S_IMODE(st.st_mode)
        backup = _make_backup(path)

    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return backup


def _merge_matcher_hooks(
    container: dict[str, Any],
    events: tuple[str, ...],
    matcher_events: set[str],
    matcher_value: str,
    build_item: Callable[[str], dict[str, Any]],
    script_path: Path,
) -> bool:
    changed = False
    for event in events:
        existing_groups = container.get(event)
        if existing_groups is None:
            groups: list[Any] = []
        elif isinstance(existing_groups, list):
            groups = list(existing_groups)
        else:
            raise ValueError(f"Expected list for hook event '{event}'")

        desired = build_item(event)
        found_idx: tuple[int, int] | None = None
        new_groups: list[Any] = []
        for group in groups:
            if not isinstance(group, dict):
                new_groups.append(group)
                continue
            hooks = group.get("hooks")
            if isinstance(hooks, list):
                cleaned_hooks: list[Any] = []
                for hook in hooks:
                    if _is_our_hook_item(hook, script_path):
                        if found_idx is None:
                            cleaned_hooks.append(desired)
                            found_idx = (len(new_groups), len(cleaned_hooks) - 1)
                            if hook != desired:
                                changed = True
                        else:
                            changed = True
                    else:
                        cleaned_hooks.append(hook)
                updated_group = dict(group)
                updated_group["hooks"] = cleaned_hooks
                if updated_group["hooks"]:
                    new_groups.append(updated_group)
            elif _is_our_hook_item(group, script_path):
                # Collapse stray flat duplicate entry if present.
                changed = True
            else:
                new_groups.append(group)

        if found_idx is None:
            new_entry: dict[str, Any] = {"hooks": [desired]}
            if event in matcher_events:
                new_entry["matcher"] = matcher_value
            new_groups.append(new_entry)
            changed = True

        if container.get(event) != new_groups:
            container[event] = new_groups
            changed = True
    return changed


def _remove_matcher_hooks(container: dict[str, Any], script_path: Path) -> bool:
    changed = False
    for event in list(container.keys()):
        groups = container.get(event)
        if not isinstance(groups, list):
            continue
        new_groups: list[Any] = []
        event_changed = False
        for group in groups:
            if not isinstance(group, dict):
                new_groups.append(group)
                continue
            hooks = group.get("hooks")
            if isinstance(hooks, list):
                filtered = [h for h in hooks if not _is_our_hook_item(h, script_path)]
                if len(filtered) != len(hooks):
                    event_changed = True
                    if filtered:
                        updated_group = dict(group)
                        updated_group["hooks"] = filtered
                        new_groups.append(updated_group)
                else:
                    new_groups.append(group)
            elif _is_our_hook_item(group, script_path):
                event_changed = True
            else:
                new_groups.append(group)
        if event_changed:
            changed = True
            if new_groups:
                container[event] = new_groups
            else:
                del container[event]
    return changed


def _count_matcher_hooks(container: dict[str, Any], script_path: Path) -> int:
    count = 0
    for groups in container.values():
        if not isinstance(groups, list):
            continue
        for group in groups:
            if not isinstance(group, dict):
                continue
            hooks = group.get("hooks")
            if isinstance(hooks, list):
                count += sum(1 for h in hooks if _is_our_hook_item(h, script_path))
            elif _is_our_hook_item(group, script_path):
                count += 1
    return count


def _opencode_plugin_source(script_path: Path) -> str:
    js_script = json.dumps(str(script_path))
    return f"""// {MARKER} OpenCode lifecycle hook plugin (MIT-style, zero external dependencies).
import {{ spawn }} from "node:child_process";

const NOTIFY_SCRIPT = {js_script};

function emitHook(eventName, payload) {{
  try {{
    const body = JSON.stringify({{ ...payload, hook_event_name: eventName }});
    const child = spawn(NOTIFY_SCRIPT, ["--opencode-hook", eventName], {{
      stdio: ["pipe", "ignore", "ignore"],
      detached: true,
    }});
    child.on("error", () => {{}});
    if (child.stdin) {{
      child.stdin.on("error", () => {{}});
      child.stdin.end(body);
    }}
    child.unref();
  }} catch {{
    // Never disrupt OpenCode.
  }}
}}

export const OrcaPetStagePlugin = async () => {{
  return {{
    event: async ({{ event }}) => {{
      const evType = event?.type || "";
      if (!evType) return;
      if (
        evType === "session.created" ||
        evType === "session.status" ||
        evType === "session.idle" ||
        evType === "session.error" ||
        evType === "session.compacted" ||
        evType === "permission.asked" ||
        evType === "permission.updated" ||
        evType === "question.asked" ||
        evType === "file.edited"
      ) {{
        emitHook(evType, {{ event }});
      }}
    }},
    "tool.execute.before": async (input) => {{
      emitHook("tool.execute.before", {{
        tool_name: input?.tool || input?.tool_name || "",
        session_id: input?.sessionID || input?.session_id || "",
        call_id: input?.callID || input?.call_id || "",
      }});
    }},
    "tool.execute.after": async (input) => {{
      emitHook("tool.execute.after", {{
        tool_name: input?.tool || input?.tool_name || "",
        session_id: input?.sessionID || input?.session_id || "",
        call_id: input?.callID || input?.call_id || "",
      }});
    }},
  }};
}};
"""


def _config_path(tool: str, home: Path) -> Path:
    mapping = {
        "claude": home / ".claude" / "settings.json",
        "codex": home / ".codex" / "hooks.json",
        "antigravity": home / ".gemini" / "config" / "hooks.json",
        "cursor": home / ".cursor" / "hooks.json",
        "gemini": home / ".gemini" / "settings.json",
        "dsh": home / ".dsh" / "hooks.json",
        "opencode": home / ".config" / "opencode" / "plugins" / f"{MARKER}.js",
    }
    return mapping[tool]


def _detect_tool(tool: str, home: Path) -> bool:
    dir_map = {
        "claude": (home / ".claude", ("claude",)),
        "codex": (home / ".codex", ("codex",)),
        "antigravity": (home / ".gemini" / "config", ("agy", "antigravity")),
        "cursor": (home / ".cursor", ("cursor",)),
        "gemini": (home / ".gemini", ("gemini",)),
        "dsh": (home / ".dsh", ("dsh",)),
        "opencode": (home / ".config" / "opencode", ("opencode",)),
    }
    cfg_dir, binaries = dir_map[tool]
    if tool == "gemini":
        return bool((home / ".gemini" / "settings.json").exists() or shutil.which("gemini") is not None)
    if cfg_dir.exists():
        return True
    return any(shutil.which(b) is not None for b in binaries)


def _tool_status(tool: str, home: Path, script_path: Path) -> dict[str, Any]:
    path = _config_path(tool, home)
    detected = _detect_tool(tool, home)
    installed = False
    events_count = 0
    error: str | None = None
    note = ""

    try:
        if tool == "opencode":
            if path.exists():
                text = path.read_text(encoding="utf-8", errors="replace")
                if MARKER in text:
                    installed = True
                    events_count = 1
        elif path.exists():
            data = _load_json_object(path)
            if tool == "antigravity":
                section = data.get(MARKER)
                if isinstance(section, dict) and section:
                    installed = True
                    events_count = sum(len(v) for v in section.values() if isinstance(v, list))
            elif tool == "cursor":
                hooks = data.get("hooks")
                if isinstance(hooks, dict):
                    for items in hooks.values():
                        if isinstance(items, list):
                            events_count += sum(1 for item in items if _is_our_hook_item(item, script_path))
                    installed = events_count > 0
            elif tool == "codex":
                hooks = data.get("hooks") if isinstance(data.get("hooks"), dict) else data
                if isinstance(hooks, dict):
                    events_count = _count_matcher_hooks(hooks, script_path)
                    installed = events_count > 0
            else:
                hooks = data.get("hooks")
                if isinstance(hooks, dict):
                    events_count = _count_matcher_hooks(hooks, script_path)
                    installed = events_count > 0
    except ValueError as exc:
        error = str(exc)

    if tool == "codex":
        note = "Run /hooks inside Codex to trust newly added hooks."
    elif tool == "antigravity":
        note = "Hooks PreInvocation/PostToolUse/Stop only (no PreToolUse); always outputs {}."
    elif tool == "dsh" and not detected:
        note = "Not detected (~/.dsh missing); skipped by 'install all'. Requires a DSH hook bridge plugin."

    return {
        "tool": tool,
        "detected": detected,
        "config_path": str(path),
        "config_exists": path.exists(),
        "installed": installed,
        "hook_entries": events_count,
        "error": error,
        "note": note,
    }


def _apply_install(tool: str, home: Path, script_path: Path, dry_run: bool) -> dict[str, Any]:
    path = _config_path(tool, home)

    if tool == "opencode":
        desired = _opencode_plugin_source(script_path)
        if path.exists():
            current = path.read_text(encoding="utf-8", errors="replace")
            if MARKER not in current:
                raise ValueError(f"Existing file lacks {MARKER} marker, refusing to overwrite: {path}")
            if current == desired:
                return {"tool": tool, "action": "unchanged", "path": str(path)}
        if dry_run:
            return {"tool": tool, "action": "would_write", "path": str(path)}
        backup = _write_file_preserving_mode(path, desired, default_mode=0o644)
        return {"tool": tool, "action": "installed", "path": str(path), "backup": str(backup) if backup else None}

    data = _load_json_object(path)
    original_dump = _dump_json(data) if path.exists() else None
    changed = False

    if tool == "claude":
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise ValueError(f"Expected 'hooks' object in {path}")
        changed = _merge_matcher_hooks(
            container=hooks,
            events=CLAUDE_EVENTS,
            matcher_events={"PreToolUse", "PostToolUse"},
            matcher_value="*",
            build_item=lambda _ev: {
                "type": "command",
                "command": _quote_cmd(script_path, "--claude-hook"),
                "timeout": 5,
            },
            script_path=script_path,
        )

    elif tool == "codex":
        # Support official {"hooks": {...}} format; preserve top-level layout only if already present without "hooks".
        if "hooks" in data:
            if not isinstance(data["hooks"], dict):
                raise ValueError(f"Expected 'hooks' object in {path}")
            container = data["hooks"]
        elif any(ev in data for ev in CODEX_EVENTS):
            container = data
        else:
            data["hooks"] = {}
            container = data["hooks"]
        changed = _merge_matcher_hooks(
            container=container,
            events=CODEX_EVENTS,
            matcher_events={"PreToolUse", "PostToolUse"},
            matcher_value=".*",
            build_item=lambda _ev: {
                "type": "command",
                "command": _quote_cmd(script_path, "--codex-notify"),
                "timeout": 5,
            },
            script_path=script_path,
        )

    elif tool == "antigravity":
        desired_block = {
            "PreInvocation": [
                {
                    "type": "command",
                    "command": _quote_cmd(script_path, "--antigravity-hook", "PreInvocation"),
                    "timeout": 5,
                }
            ],
            "PostToolUse": [
                {
                    "matcher": "*",
                    "hooks": [
                        {
                            "type": "command",
                            "command": _quote_cmd(script_path, "--antigravity-hook", "PostToolUse"),
                            "timeout": 5,
                        }
                    ],
                }
            ],
            "Stop": [
                {
                    "type": "command",
                    "command": _quote_cmd(script_path, "--antigravity-hook", "Stop"),
                    "timeout": 5,
                }
            ],
        }
        if data.get(MARKER) != desired_block:
            data[MARKER] = desired_block
            changed = True

    elif tool == "cursor":
        if "version" not in data:
            data["version"] = 1
            changed = True
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise ValueError(f"Expected 'hooks' object in {path}")
        for ev in CURSOR_EVENTS:
            existing = hooks.get(ev)
            if existing is None:
                items: list[Any] = []
            elif isinstance(existing, list):
                items = list(existing)
            else:
                raise ValueError(f"Expected list for Cursor hook '{ev}' in {path}")
            desired_entry = {
                "command": _quote_cmd(script_path, "--cursor-hook", ev),
                "timeout": 2,
                "failClosed": False,
            }
            new_items: list[Any] = []
            replaced = False
            for item in items:
                if _is_our_hook_item(item, script_path):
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

    elif tool == "gemini":
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise ValueError(f"Expected 'hooks' object in {path}")
        changed = _merge_matcher_hooks(
            container=hooks,
            events=GEMINI_EVENTS,
            matcher_events={"BeforeTool", "AfterTool"},
            matcher_value=".*",
            build_item=lambda ev: {
                "name": MARKER,
                "type": "command",
                "command": _quote_cmd(script_path, "--gemini-hook", ev),
                "timeout": 5000,
                "description": "Report agent status to Orca Pet Stage",
            },
            script_path=script_path,
        )

    elif tool == "dsh":
        hooks = data.get("hooks")
        if hooks is None:
            hooks = {}
            data["hooks"] = hooks
        elif not isinstance(hooks, dict):
            raise ValueError(f"Expected 'hooks' object in {path}")
        changed = _merge_matcher_hooks(
            container=hooks,
            events=DSH_EVENTS,
            matcher_events={"PreToolUse", "PostToolUse"},
            matcher_value=".*",
            build_item=lambda _ev: {
                "type": "command",
                "command": _quote_cmd(script_path, "--dsh-hook"),
                "timeout": 5,
            },
            script_path=script_path,
        )

    new_dump = _dump_json(data)
    if path.exists() and (not changed and new_dump == original_dump):
        return {"tool": tool, "action": "unchanged", "path": str(path)}
    if dry_run:
        return {"tool": tool, "action": "would_write", "path": str(path)}
    backup = _write_file_preserving_mode(path, new_dump, default_mode=0o600)
    return {"tool": tool, "action": "installed", "path": str(path), "backup": str(backup) if backup else None}


def _apply_uninstall(tool: str, home: Path, script_path: Path, dry_run: bool) -> dict[str, Any]:
    path = _config_path(tool, home)
    if not path.exists():
        return {"tool": tool, "action": "absent", "path": str(path)}

    if tool == "opencode":
        current = path.read_text(encoding="utf-8", errors="replace")
        if MARKER not in current:
            return {"tool": tool, "action": "skipped_foreign", "path": str(path)}
        if dry_run:
            return {"tool": tool, "action": "would_remove", "path": str(path)}
        path.unlink()
        return {"tool": tool, "action": "uninstalled", "path": str(path)}

    data = _load_json_object(path)
    changed = False

    if tool == "antigravity":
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
                filtered = [item for item in items if not _is_our_hook_item(item, script_path)]
                if len(filtered) != len(items):
                    changed = True
                    if filtered:
                        hooks[ev] = filtered
                    else:
                        del hooks[ev]
            if changed and not hooks:
                del data["hooks"]
    elif tool == "codex":
        if isinstance(data.get("hooks"), dict):
            changed = _remove_matcher_hooks(data["hooks"], script_path)
            if changed and not data["hooks"]:
                del data["hooks"]
        else:
            changed = _remove_matcher_hooks(data, script_path)
    else:
        hooks = data.get("hooks")
        if isinstance(hooks, dict):
            changed = _remove_matcher_hooks(hooks, script_path)
            if changed and not hooks:
                del data["hooks"]

    if not changed:
        return {"tool": tool, "action": "unchanged", "path": str(path)}
    if dry_run:
        return {"tool": tool, "action": "would_write", "path": str(path)}
    backup = _write_file_preserving_mode(path, _dump_json(data), default_mode=0o600)
    return {"tool": tool, "action": "uninstalled", "path": str(path), "backup": str(backup) if backup else None}


def _resolve_targets(target: str) -> list[str]:
    norm = target.strip().lower()
    if norm == "all":
        return list(ALL_TOOLS)
    if norm not in ALL_TOOLS:
        raise ValueError(f"Unknown tool '{target}'. Choose one of: {', '.join(ALL_TOOLS)}, all")
    return [norm]


def _build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--dry-run", action="store_true", default=argparse.SUPPRESS, help="Show planned edits without modifying files")
    common.add_argument("--home", type=Path, default=argparse.SUPPRESS, help="Override target home directory")
    common.add_argument("--notify-script", type=Path, default=argparse.SUPPRESS, help="Override notify-stage.sh path")

    parser = argparse.ArgumentParser(
        description="Configure Orca Pet Stage hooks for AI coding tools.",
        parents=[common],
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_status = sub.add_parser("status", parents=[common], help="Inspect tool detection and hook status")
    p_status.add_argument("--json", action="store_true", help="Output status as JSON")

    p_install = sub.add_parser("install", parents=[common], help="Install orca-pet-stage hooks")
    p_install.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)}) or 'all'")

    p_uninstall = sub.add_parser("uninstall", parents=[common], help="Remove orca-pet-stage hooks only")
    p_uninstall.add_argument("target", help=f"Tool name ({', '.join(ALL_TOOLS)}) or 'all'")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    dry_run = bool(getattr(args, "dry_run", False))
    home_arg = getattr(args, "home", None)
    script_arg = getattr(args, "notify_script", None)

    home = (home_arg if home_arg is not None else Path.home()).expanduser().resolve()
    default_script = Path(__file__).resolve().with_name("notify-stage.sh")
    script_path = (script_arg if script_arg is not None else default_script).expanduser().resolve()

    if args.command == "status":
        rows = [_tool_status(t, home, script_path) for t in ALL_TOOLS]
        if args.json:
            print(json.dumps({"home": str(home), "notify_script": str(script_path), "tools": rows}, indent=2, ensure_ascii=False))
            return 0
        print(f"Home: {home}")
        print(f"Notify script: {script_path}")
        print("")
        print(f"{'Tool':<12} {'Detected':<9} {'Status':<14} {'Config'}")
        print("-" * 72)
        for row in rows:
            det = "yes" if row["detected"] else "no"
            if row["error"]:
                st = "error"
            elif row["installed"]:
                st = f"installed ({row['hook_entries']})"
            else:
                st = "not configured"
            print(f"{row['tool']:<12} {det:<9} {st:<14} {row['config_path']}")
            if row["error"]:
                print(f"  ERROR: {row['error']}")
            elif row["note"] and (row["installed"] or not row["detected"]):
                print(f"  note: {row['note']}")
        return 0

    try:
        targets = _resolve_targets(args.target)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    is_all = args.target.strip().lower() == "all"
    had_error = False

    for tool in targets:
        try:
            if args.command == "install":
                if is_all and not _detect_tool(tool, home):
                    print(f"[skip] {tool}: not detected (pass 'install {tool}' to force)")
                    continue
                result = _apply_install(tool, home, script_path, dry_run=dry_run)
                suffix = f" (backup: {result['backup']})" if result.get("backup") else ""
                print(f"[{result['action']}] {tool}: {result['path']}{suffix}")
                if tool == "codex" and result["action"] in ("installed", "would_write"):
                    print("  note: open Codex and run /hooks to trust the newly added hooks.")
                elif tool == "antigravity" and result["action"] in ("installed", "would_write"):
                    print("  note: registered PreInvocation, PostToolUse, and Stop (no PreToolUse).")
                elif tool == "dsh" and result["action"] in ("installed", "would_write"):
                    print("  note: DSH uses a hook bridge plugin (e.g. @deepseek-ai/dsh-hooks-codex) to load hooks.json.")
            else:
                result = _apply_uninstall(tool, home, script_path, dry_run=dry_run)
                suffix = f" (backup: {result['backup']})" if result.get("backup") else ""
                print(f"[{result['action']}] {tool}: {result['path']}{suffix}")
        except Exception as exc:
            had_error = True
            print(f"[error] {tool}: {exc}", file=sys.stderr)

    return 1 if had_error else 0


if __name__ == "__main__":
    raise SystemExit(main())
