#!/usr/bin/env bash
set -euo pipefail

# Documentation consistency gate for orca-pet-stage README.md and README.zh-CN.md.
# Dynamically parses Swift source registries (StageContracts.swift, WindowTrackerCore.swift,
# HookInstaller.swift) and verifies:
#   1. All first-class harnesses, display names, config paths, and counts match source (zero drift).
#   2. All desktop host presets, bundle IDs, candidate bundle IDs, and counts match source.
#   3. Standalone install / optional --with-orca-plugin semantics (Orca never stated as required).
#   4. Zero obsolete UI strings, dangerous approve flags, or repo paths used as production hook paths.
#   5. Zero personal absolute paths (/Users/...), worktree paths, or secret prefixes.
#      Optional private term screening via ORCA_PET_STAGE_FORBIDDEN_TERMS (comma-separated)
#      or ORCA_PET_STAGE_FORBIDDEN_TERMS_FILE (one term per line) without embedding private names.
#   6. Every in-repo relative Markdown link resolves to an existing path inside orca-pet-stage/.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
README_EN=""
README_ZH=""

usage() {
  cat <<'EOF'
Usage: test-docs.sh [options]

Options:
  --root-dir <dir>     Package root directory (default: parent of scripts/)
  --readme-en <file>   English README path (default: <root-dir>/README.md)
  --readme-zh <file>   Chinese README path (default: <root-dir>/README.zh-CN.md)
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --root-dir requires an argument" >&2; exit 2; }
      ROOT_DIR="$2"
      shift 2
      ;;
    --readme-en)
      [[ $# -ge 2 ]] || { echo "ERROR: --readme-en requires an argument" >&2; exit 2; }
      README_EN="$2"
      shift 2
      ;;
    --readme-zh)
      [[ $# -ge 2 ]] || { echo "ERROR: --readme-zh requires an argument" >&2; exit 2; }
      README_ZH="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ -n "${README_EN}" ]] || README_EN="${ROOT_DIR}/README.md"
[[ -n "${README_ZH}" ]] || README_ZH="${ROOT_DIR}/README.zh-CN.md"

command -v python3 >/dev/null 2>&1 || {
  echo "ERROR: python3 is required to run test-docs.sh" >&2
  exit 1
}

python3 - "${ROOT_DIR}" "${README_EN}" "${README_ZH}" <<'PY'
import json
import os
import re
import sys
from pathlib import Path

root_dir = Path(sys.argv[1]).resolve()
readme_en_path = Path(sys.argv[2]).resolve()
readme_zh_path = Path(sys.argv[3]).resolve()

stage_contracts_path = root_dir / "stage-app/Sources/OrcaPetStageCore/StageContracts.swift"
window_tracker_path = root_dir / "stage-app/Sources/OrcaPetStageCore/WindowTrackerCore.swift"
hook_installer_path = root_dir / "stage-app/Sources/OrcaPetStageCore/HookInstaller.swift"
orca_manifest_path = root_dir / "plugin/orca-plugin.json"

errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


def read_required(path: Path) -> str:
    if not path.is_file():
        raise SystemExit(f"ERROR: Missing required file: {path}")
    return path.read_text(encoding="utf-8")


stage_contracts = read_required(stage_contracts_path)
window_tracker = read_required(window_tracker_path)
hook_installer = read_required(hook_installer_path)
orca_manifest = json.loads(read_required(orca_manifest_path))
readme_en = read_required(readme_en_path)
readme_zh = read_required(readme_zh_path)


def extract_seven_tools(src: str) -> list[dict[str, str]]:
    enum_match = re.search(
        r"public enum HarnessID:[^\n]*\{(.*?)\n\s*public static let sevenTools:",
        src,
        re.S,
    )
    if not enum_match:
        raise ValueError("Could not locate HarnessID enum cases in StageContracts.swift")
    raw_by_case = dict(
        re.findall(r'case\s+([A-Za-z0-9_]+)\s*=\s*"([^"]+)"', enum_match.group(1))
    )

    seven_match = re.search(
        r"public static let sevenTools:\s*\[HarnessID\]\s*=\s*\[(.*?)\]",
        src,
        re.S,
    )
    if not seven_match:
        raise ValueError("Could not locate HarnessID.sevenTools in StageContracts.swift")
    cases = re.findall(r"\.([A-Za-z0-9_]+)", seven_match.group(1))
    if not cases:
        raise ValueError("HarnessID.sevenTools is empty")

    display_match = re.search(
        r"public var displayName:\s*String\s*\{\s*switch self \{(.*?)\n\s*\}\s*\}",
        src,
        re.S,
    )
    if not display_match:
        raise ValueError("Could not locate HarnessID.displayName in StageContracts.swift")
    display_by_case = dict(
        re.findall(r'case\s+\.([A-Za-z0-9_]+):\s*return\s+"([^"]+)"', display_match.group(1))
    )

    key_match = re.search(
        r"public var integrationKey:\s*String\?\s*\{\s*switch self \{(.*?)\n\s*\}\s*\}",
        src,
        re.S,
    )
    if not key_match:
        raise ValueError("Could not locate HarnessID.integrationKey in StageContracts.swift")
    key_by_case = dict(
        re.findall(r'case\s+\.([A-Za-z0-9_]+):\s*return\s+"([^"]+)"', key_match.group(1))
    )

    tools: list[dict[str, str]] = []
    for c in cases:
        tools.append(
            {
                "case": c,
                "raw": raw_by_case[c],
                "displayName": display_by_case[c],
                "integrationKey": key_by_case[c],
            }
        )
    return tools


def extract_hook_paths(src: str) -> tuple[str, dict[str, str]]:
    marker_match = re.search(r'public static let marker\s*=\s*"([^"]+)"', src)
    marker = marker_match.group(1) if marker_match else "orca-pet-stage"

    stable_match = re.search(
        r'public static let relativeStableNotifyScriptPath\s*=\s*"([^"]+)"',
        src,
    )
    if not stable_match:
        raise ValueError("Could not locate relativeStableNotifyScriptPath in HookInstaller.swift")
    stable_path = "~/" + stable_match.group(1)

    fn_match = re.search(
        r"public static func relativeConfigPath\(for harness:\s*HarnessID\)\s*->\s*String\?\s*\{\s*switch harness \{(.*?)\n\s*\}\s*\}",
        src,
        re.S,
    )
    if not fn_match:
        raise ValueError("Could not locate relativeConfigPath in HookInstaller.swift")

    paths: dict[str, str] = {}
    for case_name, rel_path in re.findall(
        r'case\s+\.([A-Za-z0-9_]+):\s*return\s+"([^"]+)"',
        fn_match.group(1),
    ):
        paths[case_name] = "~/" + rel_path.replace(r"\(marker)", marker)
    return stable_path, paths


def extract_host_registry(src: str) -> tuple[list[dict[str, object]], list[str], set[str]]:
    presets_match = re.search(
        r"public static let defaultHostPresets:\s*\[HostAppPreset\]\s*=\s*\[(.*?)\n\s*\]",
        src,
        re.S,
    )
    if not presets_match:
        raise ValueError("Could not locate defaultHostPresets in WindowTrackerCore.swift")

    presets: list[dict[str, object]] = []
    allowed_bundles: set[str] = set()
    for pid, display_name, bundle_list in re.findall(
        r'HostAppPreset\(\s*id:\s*"([^"]+)",\s*displayName:\s*"([^"]+)",\s*bundleIds:\s*\[(.*?)\]',
        presets_match.group(1),
        re.S,
    ):
        bundles = re.findall(r'"([^"]+)"', bundle_list)
        presets.append(
            {
                "id": pid,
                "displayName": display_name,
                "bundleIds": bundles,
            }
        )
        allowed_bundles.update(b.lower() for b in bundles)

    if not presets:
        raise ValueError("No HostAppPreset entries extracted")

    cand_match = re.search(
        r"public static let candidateHostBundleIds:\s*Set<String>\s*=\s*Set\(\[(.*?)\]\.map",
        src,
        re.S,
    )
    if not cand_match:
        raise ValueError("Could not locate candidateHostBundleIds in WindowTrackerCore.swift")
    candidates = re.findall(r'"([^"]+)"', cand_match.group(1))
    trusted = allowed_bundles | {c.lower() for c in candidates}
    return presets, candidates, trusted


def strip_code_spans(text: str) -> str:
    # Remove fenced code blocks and inline code spans for Markdown link extraction.
    no_fenced = re.sub(r"```.*?```", "", text, flags=re.S)
    return re.sub(r"`[^`\n]*`", "", no_fenced)


def load_extra_forbidden_terms() -> list[str]:
    terms: list[str] = []
    env_terms = os.environ.get("ORCA_PET_STAGE_FORBIDDEN_TERMS", "")
    for part in env_terms.split(","):
        cleaned = part.strip()
        if cleaned:
            terms.append(cleaned)
    env_file = os.environ.get("ORCA_PET_STAGE_FORBIDDEN_TERMS_FILE", "")
    if env_file:
        p = Path(env_file)
        if not p.is_file():
            fail(f"ORCA_PET_STAGE_FORBIDDEN_TERMS_FILE not found: {env_file}")
        else:
            for line in p.read_text(encoding="utf-8").splitlines():
                cleaned = line.strip()
                if cleaned and not cleaned.startswith("#"):
                    terms.append(cleaned)
    return terms


seven_tools = extract_seven_tools(stage_contracts)
stable_notify_path, hook_config_paths = extract_hook_paths(hook_installer)
host_presets, candidate_bundles, trusted_bundles = extract_host_registry(window_tracker)

tool_count = len(seven_tools)
preset_count = len(host_presets)
preset_bundle_count = sum(len(p["bundleIds"]) for p in host_presets)
candidate_count = len(candidate_bundles)
trusted_count = len(trusted_bundles)

# Verify source registry alignment across StageContracts and HookInstaller.
for t in seven_tools:
    if t["case"] not in hook_config_paths:
        fail(f"Source mismatch: HarnessID.{t['case']} missing from HookInstaller.relativeConfigPath")

orca_plugin_id = f"local.{orca_manifest.get('id', '')}"
extra_forbidden_terms = load_extra_forbidden_terms()

# Banned obsolete UI strings, dangerous flags, repo hook paths, and private path patterns.
forbidden_patterns: list[tuple[str, str, int]] = [
    ("obsolete UI label 'Host Mode'", r"\bHost Mode\b|\bhostMode\b", re.I),
    ("obsolete UI label 'Code Workspaces'", r"\bCode Workspaces\b", re.I),
    ("obsolete UI label 'Keep All'", r"\bKeep All\b", re.I),
    ("obsolete UI label 'Dock'", r"\bDock\b|\bdockEdge\b", re.I),
    ("obsolete UI label 'Trigger'", r"\bTrigger\b", 0),
    ("obsolete UI label 'Click Voice'", r"\bClick Voice\b", re.I),
    ("obsolete sidebar demo instruction", r"Demo\s*/\s*演示|点击\s*\*{0,2}演示\*{0,2}", 0),
    ("obsolete sidebar refresh instruction", r"Refresh\s*/\s*刷新|点侧栏\s*\*{0,2}刷新\*{0,2}", 0),
    ("dangerous plugin auto-approve command", r"orca\s+plugin\s+install[^\n]*--approve", re.I),
    ("flag '--approve' in README", r"(?<![A-Za-z0-9-])--approve(?![A-Za-z0-9-])", 0),
    ("repo source path used as notify-stage.sh hook path", r"(?:\./|orca-pet-stage/)?scripts/notify-stage\.sh", 0),
    ("personal macOS absolute path (/Users/)", r"/Users/", 0),
    ("personal Linux home path (/home/<user>)", r"/home/[A-Za-z0-9_.-]+", 0),
    ("Windows user absolute path", r"[A-Za-z]:\\Users\\", 0),
    ("worktree path leakage", r"orca/workspaces/", 0),
    ("hardcoded secret prefix", r"\b(?:sk-[A-Za-z0-9]{12,}|ghp_[A-Za-z0-9]{12,}|gho_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|xoxb-[A-Za-z0-9-]{10,}|xoxp-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16})\b", 0),
    ("hardcoded real ~/.orca/bots/<name> path", r"~/\.orca/bots/(?!\*|<|stamps\b)[A-Za-z0-9._-]+", 0),
    ("obsolete HTTP config guard 'forbidden_config_fields'", r"\bforbidden_config_fields\b", 0),
    ("internal slice/track jargon", r"\b(?:Slice|Track)\s+\d+\b|切片\s*\d+", re.I),
    ("deprecated Demo/Showcase TODO slot", r"Demo\s*/\s*Showcase\s*Slots", re.I),
]

# Affirmative statements claiming Orca is mandatory (negations are checked separately below).
mandatory_orca_patterns: list[tuple[str, str]] = [
    ("EN Requirements lists Orca desktop app", r"(?i)^\*{0,2}Requirements\*{0,2}:.*Orca desktop app"),
    ("EN claims Orca is required", r"(?i)\brequires?\s+Orca\b"),
    ("EN claims Orca is mandatory", r"(?i)\bOrca\s+is\s+(?:required|mandatory)\b"),
    ("ZH claims Orca is required", r"必须(?:安装|使用)\s*Orca|需要安装\s*Orca|Orca\s*(?:为|是)必装"),
]

# Count-drift regexes: every stated count must match the extracted Swift registry count.
count_checks: list[tuple[str, str, int, int]] = [
    (
        "first-class AI tool count (EN)",
        r"\b(\d+)\s+(?:first-class\s+)?AI\s+(?:coding\s+)?tools\b",
        tool_count,
        re.I,
    ),
    (
        "first-class harness count (EN)",
        r"\b(\d+)\s+first-class\s+harnesses\b",
        tool_count,
        re.I,
    ),
    (
        "first-class AI tool count (ZH)",
        r"(\d+)\s*[个家]\s*(?:一等\s*)?AI\s*(?:编程)?工具",
        tool_count,
        0,
    ),
    (
        "desktop host preset count (EN)",
        r"\b(\d+)\s+(?:built-in\s+)?(?:desktop\s+)?host\s+presets\b",
        preset_count,
        re.I,
    ),
    (
        "desktop host preset count (ZH)",
        r"(\d+)\s*个?\s*(?:内建\s*)?(?:桌面)?宿主预设",
        preset_count,
        0,
    ),
    (
        "candidate bundle ID count (EN)",
        r"\b(\d+)\s+(?:additional\s+)?candidate\s+(?:terminal/editor\s+)?bundle\s+IDs\b",
        candidate_count,
        re.I,
    ),
    (
        "candidate bundle ID count (ZH)",
        r"(\d+)\s*个?\s*(?:额外\s*)?(?:受信任的\s*)?候选\s*(?:终端/编辑器\s*)?Bundle\s*ID",
        candidate_count,
        re.I,
    ),
    (
        "trusted bundle ID total (EN)",
        r"`?(\d+)`?\s+trusted\s+bundle\s+IDs\b",
        trusted_count,
        re.I,
    ),
    (
        "trusted bundle ID total (ZH)",
        r"`?(\d+)`?\s*个?\s*受信任\s*Bundle\s*ID",
        trusted_count,
        0,
    ),
]


def check_readme(label: str, path: Path, content: str, is_zh: bool) -> None:
    # 1. Branding & standalone positioning
    for required_token in (
        "Bot Troupe",
        "AI Pet Stage",
        "OrcaPetStage.app",
        "--with-orca-plugin",
        "install.sh",
        "uninstall.sh",
        "config_write_forbidden",
        "docs/security.md",
        "docs/acceptance.md",
    ):
        if required_token not in content:
            fail(f"{label}: missing required token '{required_token}'")

    if orca_plugin_id not in content:
        fail(f"{label}: missing Orca plugin ID '{orca_plugin_id}'")

    if is_zh:
        if "可视化多 Bot 协作的像素桌面舞台" not in content:
            fail(f"{label}: missing required ZH tagline '可视化多 Bot 协作的像素桌面舞台'")
        if "不依赖 Orca" not in content and "无需安装 Orca" not in content:
            fail(f"{label}: missing explicit standalone (zero Orca) statement")
        if "跟着对应的 AI 应用" not in content or "一直在桌面上" not in content:
            fail(f"{label}: missing v0.5.0 two-option display mode labels")
        if "分开显示 Orca Bot" not in content or "打开宠物设置" not in content:
            fail(f"{label}: missing minimal Orca plugin card labels")
        if "model-pets" not in content or ".codex-pet" not in content:
            fail(f"{label}: missing optional skin system description")
    else:
        if "A pixel desktop stage that visualizes multi-bot collaboration in real time." not in content:
            fail(f"{label}: missing required EN tagline 'A pixel desktop stage that visualizes multi-bot collaboration in real time.'")
        if "without Orca" not in content and "not required" not in content.lower():
            fail(f"{label}: missing explicit standalone (zero Orca) statement")
        if "Follow AI apps" not in content or "Always on desktop" not in content:
            fail(f"{label}: missing v0.5.0 two-option display mode labels")
        if "Split Orca bots" not in content or "Open Pet Settings" not in content:
            fail(f"{label}: missing minimal Orca plugin card labels")
        if "model-pets" not in content or ".codex-pet" not in content:
            fail(f"{label}: missing optional skin system description")

    # 2. Stable hook helper path
    if stable_notify_path not in content:
        fail(f"{label}: missing stable hook path '{stable_notify_path}'")

    # 3. All 7 first-class harnesses, installer keys, config paths, and key caveats
    for t in seven_tools:
        if t["displayName"] not in content:
            fail(f"{label}: missing harness display name '{t['displayName']}'")
        if t["raw"] not in content:
            fail(f"{label}: missing harness canonical ID '{t['raw']}'")
        cfg_path = hook_config_paths[t["case"]]
        if cfg_path not in content:
            fail(f"{label}: missing harness config path '{cfg_path}' for {t['displayName']}")

    if "/hooks" not in content:
        fail(f"{label}: missing Codex '/hooks' trust instruction")
    if "@deepseek-ai/dsh-hooks-codex" not in content:
        fail(f"{label}: missing DeepSeek Harness bridge requirement note")

    # 4. All desktop host presets, bundle IDs, and candidate bundle IDs
    for p in host_presets:
        dname = str(p["displayName"])
        if dname not in content:
            fail(f"{label}: missing host preset display name '{dname}'")
        for bid in p["bundleIds"]:  # type: ignore[union-attr]
            if bid not in content:
                fail(f"{label}: missing host preset bundle ID '{bid}' for {dname}")

    for cbid in candidate_bundles:
        if cbid not in content:
            fail(f"{label}: missing candidate bundle ID '{cbid}'")

    # 5. Registry count drift checks & required explicit counts
    tool_count_seen = False
    preset_count_seen = False
    for desc, pattern, expected, flags in count_checks:
        if desc.endswith("(ZH)") and not is_zh:
            continue
        if desc.endswith("(EN)") and is_zh:
            continue
        for match in re.finditer(pattern, content, flags):
            found = int(match.group(1))
            if found != expected:
                fail(
                    f"{label}: {desc} drift — found {found} in '{match.group(0)}', source has {expected}"
                )
            if "AI tool count" in desc:
                tool_count_seen = True
            if "host preset count" in desc:
                preset_count_seen = True

    if not tool_count_seen:
        fail(f"{label}: missing explicit first-class AI tool count ({tool_count})")
    if not preset_count_seen:
        fail(f"{label}: missing explicit desktop host preset count ({preset_count})")

    # 6. Mandatory-Orca negative phrasing checks (line-level)
    for line_no, line in enumerate(content.splitlines(), start=1):
        for desc, pattern in mandatory_orca_patterns:
            if re.search(pattern, line):
                # Allow lines that only negate "requires Orca" in prose if phrased as "does not require Orca"
                if "does not require" in line.lower() or "never requires" in line.lower():
                    continue
                fail(f"{label}:{line_no}: {desc}: '{line.strip()}'")
        if re.search(r"依赖\s*Orca", line) and not re.search(r"(?:不|无|零)依赖\s*Orca", line):
            fail(f"{label}:{line_no}: ZH states Orca dependency: '{line.strip()}'")

    # 7. Forbidden obsolete UI, dangerous command, repo hook path, and privacy patterns
    for desc, pattern, flags in forbidden_patterns:
        for match in re.finditer(pattern, content, flags):
            line_no = content.count("\n", 0, match.start()) + 1
            fail(f"{label}:{line_no}: forbidden {desc} matched '{match.group(0)}'")

    content_lower = content.lower()
    for term in extra_forbidden_terms:
        if term.lower() in content_lower:
            fail(f"{label}: forbidden term from ORCA_PET_STAGE_FORBIDDEN_TERMS matched (redacted)")

    # 8. Relative Markdown links inside repo must exist and stay under root_dir
    prose = strip_code_spans(content)
    link_targets: list[str] = []
    link_targets.extend(re.findall(r"!\[[^\]]*\]\(([^)]+)\)", prose))
    link_targets.extend(re.findall(r"(?<!!)\[[^\]]*\]\(([^)]+)\)", prose))
    link_targets.extend(re.findall(r"^\s*\[[^\]]+\]:\s*(\S+)", prose, flags=re.M))

    if not link_targets:
        fail(f"{label}: no Markdown links found")

    linked_docs: set[Path] = set()
    for raw_target in link_targets:
        target = raw_target.strip().split()[0].strip("<>")
        if not target or target.startswith("#"):
            continue
        if re.match(r"^(?:https?|mailto|orcapet):", target, flags=re.I):
            continue
        clean = target.split("#", 1)[0].split("?", 1)[0]
        if not clean:
            continue
        resolved = (path.parent / clean).resolve()
        try:
            resolved.relative_to(root_dir)
        except ValueError:
            fail(f"{label}: relative link escapes package root: '{raw_target}'")
            continue
        if not resolved.exists():
            fail(f"{label}: broken relative link target '{raw_target}' -> {resolved}")
        else:
            linked_docs.add(resolved)

    docs_dir = root_dir / "docs"
    if docs_dir.is_dir():
        for doc_file in sorted(docs_dir.glob("*.md")):
            if doc_file.resolve() not in linked_docs:
                fail(f"{label}: docs index missing link to 'docs/{doc_file.name}'")


check_readme("README.md", readme_en_path, readme_en, is_zh=False)
check_readme("README.zh-CN.md", readme_zh_path, readme_zh, is_zh=True)

# 9. Cross-language structural alignment check (matching H2 section count)
en_h2 = re.findall(r"^##\s+.+$", readme_en, flags=re.M)
zh_h2 = re.findall(r"^##\s+.+$", readme_zh, flags=re.M)
if len(en_h2) != len(zh_h2):
    fail(f"Section alignment mismatch: README.md has {len(en_h2)} H2 sections, README.zh-CN.md has {len(zh_h2)}")

# Cross-links between both READMEs
if "./README.zh-CN.md" not in readme_en:
    fail("README.md: missing link to ./README.zh-CN.md")
if "./README.md" not in readme_zh:
    fail("README.zh-CN.md: missing link to ./README.md")

if errors:
    print("FAIL: Documentation consistency checks failed:", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print(
    "PASS: README.md and README.zh-CN.md match Swift source registries "
    f"({tool_count} first-class harnesses, {preset_count} host presets / "
    f"{preset_bundle_count} preset bundle IDs, {candidate_count} candidate bundle IDs, "
    f"{trusted_count} trusted bundle IDs total, {len(en_h2)} aligned sections)."
)
PY
