#!/usr/bin/env bash
set -euo pipefail

# Standalone installer for AI Pet Stage (OrcaPetStage.app).
# - Works with zero Orca dependency (Orca plugin is explicit opt-in via --with-orca-plugin,
#   and permission fingerprints are NEVER auto-approved).
# - Installs co-located stable helpers into ~/.local/share/orca-pet-stage/bin/{notify-stage.sh,StageHelper}
#   using same-volume atomic replacement with raw backups and rollback on failure.
# - Backs up legacy KeepAlive=true LaunchAgents (0600) and writes KeepAlive=false so quitting never restarts.
# - Supports optional approved assets/model-pets/<asset-id>/ -> Contents/Resources/model-pets/.
# - Supports strict --isolated mode for offline tests (independent paths/port/label, mocked launchctl/orca).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DISPLAY_NAME="AI Pet Stage"
APP_BUNDLE_NAME="OrcaPetStage.app"
DEFAULT_BUNDLE_ID="com.local.orca-pet-stage"
DEFAULT_VERSION="0.5.0"
DEFAULT_BUILD_NUMBER="5"
DEFAULT_LIVE_PORT="19882"
DEFAULT_LIVE_LABEL="com.local.orca-pet-stage"

ISOLATED="${ORCA_PET_STAGE_ISOLATED:-0}"
APP_INSTALL_DIR="${ORCA_PET_STAGE_ROOT:-}"
BIN_DIR="${ORCA_PET_STAGE_BIN_DIR:-}"
CONFIG_PATH="${ORCA_PET_STAGE_CONFIG_PATH:-${ORCA_PET_STAGE_CONFIG:-}}"
STATE_PATH="${ORCA_PET_STAGE_STATE_PATH:-}"
TOKEN_PATH="${ORCA_PET_STAGE_TOKEN_PATH:-}"
PLIST_DIR="${ORCA_PET_STAGE_PLIST_DIR:-}"
PLIST_LABEL="${ORCA_PET_STAGE_PLIST_LABEL:-}"
LOG_PATH="${ORCA_PET_STAGE_LOG_PATH:-}"
STAGE_PORT="${ORCA_PET_STAGE_PORT:-}"
LAUNCHCTL_BIN="${ORCA_PET_STAGE_LAUNCHCTL_BIN:-}"
ORCA_BIN_OVERRIDE="${ORCA_PET_STAGE_ORCA_BIN:-}"
MODEL_PETS_DIR="${ORCA_PET_STAGE_MODEL_PETS_DIR:-${ROOT_DIR}/assets/model-pets}"
BUNDLE_ID="${ORCA_PET_STAGE_BUNDLE_ID:-${DEFAULT_BUNDLE_ID}}"
APP_VERSION="${ORCA_PET_STAGE_VERSION:-${DEFAULT_VERSION}}"
BUILD_NUMBER="${ORCA_PET_STAGE_BUILD_NUMBER:-${DEFAULT_BUILD_NUMBER}}"
PREBUILT_DIR=""
SOURCE_APP_BUNDLE=""
WITH_ORCA_PLUGIN=0
NO_LAUNCH="${ORCA_PET_STAGE_NO_GUI:-0}"
SMAPPSERVICE_HANDOFF=0
RUN_AT_LOAD=0

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Standalone installer for AI Pet Stage (OrcaPetStage.app). Orca is optional and
never required to build, install, or run the desktop stage.

Options:
  --isolated                   Enable strict test isolation (requires explicit paths,
                               non-19882 port, distinct label, and mock launchctl).
  --install-dir <dir>          App install root (default: ~/.local/share/orca-pet-stage)
  --bin-dir <dir>              Stable helper bin dir (default: <install-dir>/bin)
  --config-path <file>         Config JSON path (default: ~/.config/orca-pet-stage/config.json)
  --state-path <file>          State JSON path (default: <install-dir>/state.json)
  --token-path <file>          Auth token path (default: <install-dir>/auth.token)
  --plist-dir <dir>            LaunchAgents dir (default: ~/Library/LaunchAgents)
  --label <label>              LaunchAgent label (default: com.local.orca-pet-stage)
  --log-path <file>            Log file path (default: ~/Library/Logs/orca-pet-stage.log)
  --port <port>                Local HTTP port (default: 19882; must differ in --isolated)
  --bundle-id <id>             CFBundleIdentifier (default: com.local.orca-pet-stage)
  --version <ver>              CFBundleShortVersionString (default: 0.5.0)
  --build-number <num>         CFBundleVersion (default: 5)
  --prebuilt-dir <dir>         Install prebuilt OrcaPetStage and StageHelper binaries
  --app-bundle <path>          Install from an existing OrcaPetStage.app bundle (no CLT needed)
  --model-pets-dir <dir>       Optional approved assets/model-pets directory
  --launchctl-bin <path>       Override launchctl executable (required in --isolated)
  --orca-bin <path>            Override orca CLI executable (required if plugin used in --isolated)
  --with-orca-plugin           Explicitly stage/install optional Orca plugin (NEVER auto-approves)
  --smappservice-handoff       Record SMAppService handoff metadata (keeps RunAtLoad=false)
  --run-at-load                Legacy compatibility: write RunAtLoad=true in LaunchAgent plist
  --no-run-at-load             Write RunAtLoad=false in LaunchAgent plist (default)
  --no-launch                  Install files/plist without starting launchctl or health probe
  -h, --help                   Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --isolated) ISOLATED=1; shift ;;
    --install-dir) APP_INSTALL_DIR="$2"; shift 2 ;;
    --bin-dir) BIN_DIR="$2"; shift 2 ;;
    --config-path) CONFIG_PATH="$2"; shift 2 ;;
    --state-path) STATE_PATH="$2"; shift 2 ;;
    --token-path) TOKEN_PATH="$2"; shift 2 ;;
    --plist-dir) PLIST_DIR="$2"; shift 2 ;;
    --label) PLIST_LABEL="$2"; shift 2 ;;
    --log-path) LOG_PATH="$2"; shift 2 ;;
    --port) STAGE_PORT="$2"; shift 2 ;;
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    --version) APP_VERSION="$2"; shift 2 ;;
    --build-number) BUILD_NUMBER="$2"; shift 2 ;;
    --prebuilt-dir) PREBUILT_DIR="$2"; shift 2 ;;
    --app-bundle) SOURCE_APP_BUNDLE="$2"; shift 2 ;;
    --model-pets-dir) MODEL_PETS_DIR="$2"; shift 2 ;;
    --launchctl-bin) LAUNCHCTL_BIN="$2"; shift 2 ;;
    --orca-bin) ORCA_BIN_OVERRIDE="$2"; shift 2 ;;
    --with-orca-plugin) WITH_ORCA_PLUGIN=1; shift ;;
    --smappservice-handoff) SMAPPSERVICE_HANDOFF=1; RUN_AT_LOAD=0; shift ;;
    --run-at-load) RUN_AT_LOAD=1; shift ;;
    --no-run-at-load) RUN_AT_LOAD=0; shift ;;
    --no-launch) NO_LAUNCH=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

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

HOME_NORM="$(normalize_path "${HOME}")"
APP_INSTALL_DIR="$(normalize_path "${APP_INSTALL_DIR}")"
BIN_DIR="$(normalize_path "${BIN_DIR}")"
CONFIG_PATH="$(normalize_path "${CONFIG_PATH}")"
STATE_PATH="$(normalize_path "${STATE_PATH}")"
TOKEN_PATH="$(normalize_path "${TOKEN_PATH}")"
PLIST_DIR="$(normalize_path "${PLIST_DIR}")"
LOG_PATH="$(normalize_path "${LOG_PATH}")"
LAUNCHCTL_BIN="$(normalize_path "${LAUNCHCTL_BIN}")"
ORCA_BIN_OVERRIDE="$(normalize_path "${ORCA_BIN_OVERRIDE}")"
MODEL_PETS_DIR="$(normalize_path "${MODEL_PETS_DIR}")"
PREBUILT_DIR="$(normalize_path "${PREBUILT_DIR}")"
SOURCE_APP_BUNDLE="$(normalize_path "${SOURCE_APP_BUNDLE}")"

if [[ "$(uname -s)" != "Darwin" ]]; then
  fail "AI Pet Stage requires macOS 13 or newer."
fi

MACOS_MAJOR="$(sw_vers -productVersion | awk -F. '{print $1}')"
if [[ -z "${MACOS_MAJOR}" || "${MACOS_MAJOR}" -lt 13 ]]; then
  fail "macOS 13+ is required (detected $(sw_vers -productVersion))."
fi

if [[ -n "${PREBUILT_DIR}" && -n "${SOURCE_APP_BUNDLE}" ]]; then
  fail "Specify at most one of --prebuilt-dir or --app-bundle."
fi

# Resolve defaults & enforce strict isolation rules
if [[ "${ISOLATED}" == "1" ]]; then
  [[ -n "${APP_INSTALL_DIR}" ]] || fail "--isolated requires --install-dir (or ORCA_PET_STAGE_ROOT)."
  [[ -n "${CONFIG_PATH}" ]] || fail "--isolated requires --config-path (or ORCA_PET_STAGE_CONFIG_PATH)."
  [[ -n "${STATE_PATH}" ]] || fail "--isolated requires --state-path (or ORCA_PET_STAGE_STATE_PATH)."
  [[ -n "${TOKEN_PATH}" ]] || fail "--isolated requires --token-path (or ORCA_PET_STAGE_TOKEN_PATH)."
  [[ -n "${PLIST_DIR}" ]] || fail "--isolated requires --plist-dir (or ORCA_PET_STAGE_PLIST_DIR)."
  [[ -n "${STAGE_PORT}" ]] || fail "--isolated requires --port (or ORCA_PET_STAGE_PORT)."
  [[ "${STAGE_PORT}" != "${DEFAULT_LIVE_PORT}" ]] || fail "--isolated must not use live port ${DEFAULT_LIVE_PORT}."
  if [[ -z "${PLIST_LABEL}" ]]; then
    PLIST_LABEL="com.local.orca-pet-stage.isolated"
  fi
  [[ "${PLIST_LABEL}" != "${DEFAULT_LIVE_LABEL}" ]] || fail "--isolated must not use live LaunchAgent label ${DEFAULT_LIVE_LABEL}."
  LIVE_LAUNCH_AGENTS="$(normalize_path "${HOME_NORM}/Library/LaunchAgents")"
  PLIST_DIR_REAL="$(normalize_path "$(realpath "${PLIST_DIR}" 2>/dev/null || printf '%s' "${PLIST_DIR}")")"
  LIVE_LA_REAL="$(normalize_path "$(realpath "${LIVE_LAUNCH_AGENTS}" 2>/dev/null || printf '%s' "${LIVE_LAUNCH_AGENTS}")")"
  if [[ "${PLIST_DIR}" == "${LIVE_LAUNCH_AGENTS}" || "${PLIST_DIR_REAL}" == "${LIVE_LA_REAL}" ]]; then
    fail "--isolated must not target ~/Library/LaunchAgents."
  fi
  [[ -n "${BIN_DIR}" ]] || BIN_DIR="${APP_INSTALL_DIR}/bin"
  [[ -n "${LOG_PATH}" ]] || LOG_PATH="${APP_INSTALL_DIR}/logs/orca-pet-stage.log"
  if [[ "${NO_LAUNCH}" != "1" ]]; then
    [[ -n "${LAUNCHCTL_BIN}" ]] || fail "--isolated with launch enabled requires --launchctl-bin <mock>."
    REAL_LCTL="$(realpath "${LAUNCHCTL_BIN}" 2>/dev/null || echo "${LAUNCHCTL_BIN}")"
    if [[ "${REAL_LCTL}" == "/bin/launchctl" || "${REAL_LCTL}" == "/usr/bin/launchctl" ]]; then
      fail "--isolated must never invoke system launchctl (${REAL_LCTL})."
    fi
  fi
  if [[ "${WITH_ORCA_PLUGIN}" -eq 1 ]]; then
    [[ -n "${ORCA_BIN_OVERRIDE}" ]] || fail "--isolated --with-orca-plugin requires --orca-bin <mock>."
  fi
else
  [[ -n "${APP_INSTALL_DIR}" ]] || APP_INSTALL_DIR="${HOME_NORM}/.local/share/orca-pet-stage"
  [[ -n "${BIN_DIR}" ]] || BIN_DIR="${APP_INSTALL_DIR}/bin"
  [[ -n "${CONFIG_PATH}" ]] || CONFIG_PATH="${HOME_NORM}/.config/orca-pet-stage/config.json"
  [[ -n "${STATE_PATH}" ]] || STATE_PATH="${APP_INSTALL_DIR}/state.json"
  [[ -n "${TOKEN_PATH}" ]] || TOKEN_PATH="${APP_INSTALL_DIR}/auth.token"
  [[ -n "${PLIST_DIR}" ]] || PLIST_DIR="${HOME_NORM}/Library/LaunchAgents"
  [[ -n "${PLIST_LABEL}" ]] || PLIST_LABEL="${DEFAULT_LIVE_LABEL}"
  [[ -n "${LOG_PATH}" ]] || LOG_PATH="${HOME_NORM}/Library/Logs/orca-pet-stage.log"
  [[ -n "${STAGE_PORT}" ]] || STAGE_PORT="${DEFAULT_LIVE_PORT}"
  [[ -n "${LAUNCHCTL_BIN}" ]] || LAUNCHCTL_BIN="/bin/launchctl"
fi
APP_INSTALL_DIR="$(normalize_path "${APP_INSTALL_DIR}")"
BIN_DIR="$(normalize_path "${BIN_DIR}")"
CONFIG_PATH="$(normalize_path "${CONFIG_PATH}")"
STATE_PATH="$(normalize_path "${STATE_PATH}")"
TOKEN_PATH="$(normalize_path "${TOKEN_PATH}")"
PLIST_DIR="$(normalize_path "${PLIST_DIR}")"
LOG_PATH="$(normalize_path "${LOG_PATH}")"

# Validate port and identifiers
if ! [[ "${STAGE_PORT}" =~ ^[0-9]+$ ]] || [[ "${STAGE_PORT}" -lt 1024 || "${STAGE_PORT}" -gt 65535 ]]; then
  fail "Invalid port '${STAGE_PORT}' (expected 1024..65535)."
fi
if ! [[ "${BUNDLE_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\.[A-Za-z0-9][A-Za-z0-9-]*)+$ ]]; then
  fail "Invalid reverse-DNS bundle ID '${BUNDLE_ID}'."
fi
if ! [[ "${PLIST_LABEL}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{1,127}$ ]]; then
  fail "Invalid LaunchAgent label '${PLIST_LABEL}'."
fi
if ! [[ "${APP_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]; then
  fail "Invalid app version '${APP_VERSION}'."
fi
if ! [[ "${BUILD_NUMBER}" =~ ^[0-9]+$ ]]; then
  fail "Invalid build number '${BUILD_NUMBER}'."
fi

# Reject unsafe target directories/paths (symlinks, writable perms, ownership mismatch)
MY_UID="$(id -u)"
assert_not_symlink() {
  local path
  path="$(normalize_path "$1")"
  if [[ -L "${path}" ]]; then
    fail "Refusing symlink: ${path}"
  fi
}

assert_safe_existing_dir() {
  local dir="$1"
  assert_not_symlink "${dir}"
  if [[ -e "${dir}" ]]; then
    [[ -d "${dir}" ]] || fail "Expected directory: ${dir}"
    local owner mode
    owner="$(stat -f '%u' "${dir}")"
    mode="$(stat -f '%Lp' "${dir}")"
    if [[ "${owner}" != "${MY_UID}" ]]; then
      fail "Directory ownership mismatch at ${dir} (owner=${owner}, expected=${MY_UID})."
    fi
    if (( (8#${mode} & 022) != 0 )); then
      fail "Refusing group/world-writable directory ${dir} (mode ${mode})."
    fi
  fi
}

assert_safe_source_file() {
  local file="$1"
  assert_not_symlink "${file}"
  [[ -f "${file}" ]] || fail "Missing or non-regular source file: ${file}"
  local nlink mode
  nlink="$(stat -f '%l' "${file}")"
  mode="$(stat -f '%Lp' "${file}")"
  [[ "${nlink}" == "1" ]] || fail "Refusing hardlinked source file (${nlink} links): ${file}"
  if (( (8#${mode} & 022) != 0 )); then
    fail "Refusing group/world-writable source file ${file} (mode ${mode})."
  fi
}

assert_safe_existing_target_file() {
  local file="$1"
  assert_not_symlink "${file}"
  if [[ -e "${file}" ]]; then
    [[ -f "${file}" ]] || fail "Target is not a regular file: ${file}"
    local owner nlink mode
    owner="$(stat -f '%u' "${file}")"
    nlink="$(stat -f '%l' "${file}")"
    mode="$(stat -f '%Lp' "${file}")"
    [[ "${owner}" == "${MY_UID}" ]] || fail "Target ownership mismatch at ${file}."
    [[ "${nlink}" == "1" ]] || fail "Refusing hardlinked target file (${nlink} links): ${file}"
    if (( (8#${mode} & 022) != 0 )); then
      fail "Refusing group/world-writable target file ${file} (mode ${mode})."
    fi
  fi
}

assert_no_symlink_components_under() {
  local cur
  cur="$(normalize_path "$1")"
  while [[ "${cur}" != "/" && "${cur}" != "." && -n "${cur}" ]]; do
    # macOS standard root firmlinks
    if [[ "${cur}" == "/var" || "${cur}" == "/tmp" ]]; then
      break
    fi
    assert_not_symlink "${cur}"
    cur="$(normalize_path "$(dirname "${cur}")")"
  done
}

# Validate required CLI tools (binary --app-bundle install requires neither swift nor python3 for core install)
for cmd in shasum plutil ditto; do
  command -v "${cmd}" >/dev/null 2>&1 || fail "Missing required system tool '${cmd}'."
done
if [[ -z "${PREBUILT_DIR}" && -z "${SOURCE_APP_BUNDLE}" ]]; then
  command -v swift >/dev/null 2>&1 || fail "Missing 'swift'. Install Xcode Command Line Tools or use --app-bundle."
fi
if [[ -z "${SOURCE_APP_BUNDLE}" ]]; then
  command -v codesign >/dev/null 2>&1 || fail "Missing required system tool 'codesign'."
fi
if [[ "${NO_LAUNCH}" != "1" && "${ISOLATED}" != "1" ]]; then
  command -v curl >/dev/null 2>&1 || fail "Missing required tool 'curl'."
fi

# Check parent dirs before creating anything
APP_BUNDLE="${APP_INSTALL_DIR}/${APP_BUNDLE_NAME}"
APP_BIN="${APP_BUNDLE}/Contents/MacOS/OrcaPetStage"
STAGED_PLUGIN_DIR="${APP_INSTALL_DIR}/plugin"
PLIST_PATH="${PLIST_DIR}/${PLIST_LABEL}.plist"
META_DIR="${APP_INSTALL_DIR}/state"
META_PATH="${META_DIR}/resource-deployment.json"

assert_no_symlink_components_under "${APP_INSTALL_DIR}"
assert_no_symlink_components_under "${BIN_DIR}"
assert_no_symlink_components_under "${PLIST_DIR}"
assert_safe_existing_dir "${APP_INSTALL_DIR}"
assert_safe_existing_dir "${BIN_DIR}"
assert_safe_existing_dir "${PLIST_DIR}"
assert_safe_existing_dir "${META_DIR}"
assert_safe_existing_target_file "${BIN_DIR}/notify-stage.sh"
assert_safe_existing_target_file "${BIN_DIR}/StageHelper"
assert_safe_existing_target_file "${PLIST_PATH}"
assert_safe_existing_target_file "${LOG_PATH}"
assert_safe_existing_target_file "${META_PATH}"

if [[ -e "${APP_BUNDLE}" || -L "${APP_BUNDLE}" ]]; then
  assert_safe_existing_dir "${APP_BUNDLE}"
fi

# Verify source inputs before mutating destination
RELEASE_APP_BIN=""
RELEASE_HELPER_BIN=""
RELEASE_NOTIFY_SCRIPT="${SCRIPT_DIR}/notify-stage.sh"
TMP_BUILD_DIR=""

cleanup_tmp() {
  if [[ -n "${TMP_BUILD_DIR}" && -d "${TMP_BUILD_DIR}" ]]; then
    rm -rf "${TMP_BUILD_DIR}"
  fi
}

if [[ -n "${SOURCE_APP_BUNDLE}" ]]; then
  assert_safe_existing_dir "${SOURCE_APP_BUNDLE}"
  RELEASE_APP_BIN="${SOURCE_APP_BUNDLE}/Contents/MacOS/OrcaPetStage"
  if [[ -e "${SOURCE_APP_BUNDLE}/Contents/Helpers/StageHelper" || -L "${SOURCE_APP_BUNDLE}/Contents/Helpers/StageHelper" ]]; then
    RELEASE_HELPER_BIN="${SOURCE_APP_BUNDLE}/Contents/Helpers/StageHelper"
  else
    RELEASE_HELPER_BIN="${SOURCE_APP_BUNDLE}/Contents/Resources/bin/StageHelper"
  fi
  if [[ -e "${SOURCE_APP_BUNDLE}/Contents/Resources/bin/notify-stage.sh" || -L "${SOURCE_APP_BUNDLE}/Contents/Resources/bin/notify-stage.sh" ]]; then
    RELEASE_NOTIFY_SCRIPT="${SOURCE_APP_BUNDLE}/Contents/Resources/bin/notify-stage.sh"
  fi
  assert_safe_source_file "${RELEASE_APP_BIN}"
  assert_safe_source_file "${RELEASE_HELPER_BIN}"
  assert_safe_source_file "${RELEASE_NOTIFY_SCRIPT}"
  if [[ -e "${SOURCE_APP_BUNDLE}/Contents/Info.plist" || -L "${SOURCE_APP_BUNDLE}/Contents/Info.plist" ]]; then
    assert_safe_source_file "${SOURCE_APP_BUNDLE}/Contents/Info.plist"
    plutil -lint "${SOURCE_APP_BUNDLE}/Contents/Info.plist" >/dev/null || fail "Invalid Info.plist inside ${SOURCE_APP_BUNDLE}"
    APP_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "${SOURCE_APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || echo "${APP_VERSION}")"
  fi
elif [[ -n "${PREBUILT_DIR}" ]]; then
  assert_safe_existing_dir "${PREBUILT_DIR}"
  RELEASE_APP_BIN="${PREBUILT_DIR}/OrcaPetStage"
  RELEASE_HELPER_BIN="${PREBUILT_DIR}/StageHelper"
  if [[ -e "${PREBUILT_DIR}/notify-stage.sh" || -L "${PREBUILT_DIR}/notify-stage.sh" ]]; then
    RELEASE_NOTIFY_SCRIPT="${PREBUILT_DIR}/notify-stage.sh"
  fi
  assert_safe_source_file "${RELEASE_APP_BIN}"
  assert_safe_source_file "${RELEASE_HELPER_BIN}"
  assert_safe_source_file "${RELEASE_NOTIFY_SCRIPT}"
else
  echo "==> [1/5] Building ${DISPLAY_NAME} (OrcaPetStage + StageHelper, release)"
  (
    cd "${ROOT_DIR}/stage-app"
    swift build -c release --product OrcaPetStage
    swift build -c release --product StageHelper
  )
  BIN_BUILD_PATH="$(cd "${ROOT_DIR}/stage-app" && swift build -c release --show-bin-path)"
  RELEASE_APP_BIN="${BIN_BUILD_PATH}/OrcaPetStage"
  RELEASE_HELPER_BIN="${BIN_BUILD_PATH}/StageHelper"
  assert_safe_source_file "${RELEASE_APP_BIN}"
  assert_safe_source_file "${RELEASE_HELPER_BIN}"
  assert_safe_source_file "${RELEASE_NOTIFY_SCRIPT}"
fi

# Validate optional approved model-pets directory strictly when present
STAGE_MODEL_PETS_DIR=""
MODEL_PETS_COUNT=0
MODEL_PETS_IDS_JSON="[]"
if [[ -e "${MODEL_PETS_DIR}" || -L "${MODEL_PETS_DIR}" ]]; then
  assert_not_symlink "${MODEL_PETS_DIR}"
  [[ -d "${MODEL_PETS_DIR}" ]] || fail "model-pets path is not a directory: ${MODEL_PETS_DIR}"
  command -v python3 >/dev/null 2>&1 || fail "python3 is required to validate ${MODEL_PETS_DIR}."
  TMP_BASE="$(normalize_path "${TMPDIR:-/tmp}")"
  [[ -n "${TMP_BASE}" ]] || TMP_BASE="/tmp"
  TMP_BUILD_DIR="$(mktemp -d "${TMP_BASE}/ai-pet-stage-install.XXXXXX")"
  chmod 700 "${TMP_BUILD_DIR}"
  STAGE_MODEL_PETS_DIR="${TMP_BUILD_DIR}/model-pets"
  META_PETS="$(python3 - "${MODEL_PETS_DIR}" "${STAGE_MODEL_PETS_DIR}" <<'PY'
import hashlib, json, os, pathlib, re, shutil, stat, sys

src_root = pathlib.Path(sys.argv[1])
dst_root = pathlib.Path(sys.argv[2])

ALLOWED_EXTS = {".json", ".webp", ".md", ".txt"}
ALLOWED_EXACT = {"LICENSE", "NOTICE"}
ASSET_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
RESERVED_ASSET_IDS = {
    "claude-code", "claude", "claude_code", "claudecode",
    "codex", "codex-cli", "codex_cli",
    "deepseek-harness", "dsh", "deepseek_harness", "deepseekharness",
    "antigravity",
    "cursor", "cursor-cli", "cursor_cli",
    "gemini-cli", "gemini", "gemini_cli", "geminicli",
    "opencode", "open-code", "open_code",
    "orca", "orca-plugin", "orca_plugin",
    "external",
    "stage-guide",
    "__procedural__", "auto", "none", "null", "undefined", "__none__",
}
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
BAD_LICENSE_TERMS = (
    "cc by-nc", "by-nc", "noncommercial", "non-commercial",
    "private", "proprietary", "internal", "unlicensed", "all rights reserved", "tbd", "none",
)

def no_dup_pairs(pairs):
    seen = {}
    for k, v in pairs:
        if k in seen:
            raise ValueError(f"Duplicate JSON key: {k}")
        seen[k] = v
    return seen

def assert_safe_file(p: pathlib.Path, max_bytes: int):
    st = os.lstat(p)
    if stat.S_ISLNK(st.st_mode):
        raise ValueError(f"Symlink rejected: {p.name}")
    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f"Non-regular file rejected: {p.name}")
    if st.st_nlink != 1:
        raise ValueError(f"Hardlink rejected ({st.st_nlink} links): {p.name}")
    if st.st_uid not in (os.getuid(), 0):
        raise ValueError(f"Owner UID mismatch ({st.st_uid}): {p.name}")
    if (st.st_mode & 0o022) != 0:
        raise ValueError(f"Writable permissions rejected ({oct(st.st_mode & 0o777)}): {p.name}")
    if st.st_size <= 0 or st.st_size > max_bytes:
        raise ValueError(f"Invalid file size ({st.st_size}): {p.name}")

def sha256_file(p: pathlib.Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()

entries = sorted(src_root.iterdir(), key=lambda x: x.name)
if not entries:
    print(json.dumps({"count": 0, "ids": []}))
    sys.exit(0)

manifest_path = src_root / "manifest.json"
if not manifest_path.exists() and not manifest_path.is_symlink():
    raise ValueError("model-pets/manifest.json is required when assets are present")
assert_safe_file(manifest_path, 256 * 1024)
manifest = json.loads(manifest_path.read_text(encoding="utf-8"), object_pairs_hook=no_dup_pairs)
if not isinstance(manifest, dict) or manifest.get("schemaVersion") != 1 or not isinstance(manifest.get("assets"), list):
    raise ValueError("manifest.json must have schemaVersion=1 and assets list")

seen_ids = set()
approved_entries = []
expected_top = {"manifest.json"}
for raw in manifest["assets"]:
    if not isinstance(raw, dict):
        raise ValueError("manifest asset entry must be an object")
    aid = raw.get("id")
    rel = raw.get("path", aid)
    if not isinstance(aid, str) or not ASSET_ID_RE.match(aid):
        raise ValueError(f"Invalid asset id: {aid!r}")
    aid_low = aid.lower()
    if aid_low in RESERVED_ASSET_IDS or aid_low.replace("-", "").replace("_", "") in RESERVED_ASSET_IDS:
        raise ValueError(f"Reserved asset id rejected: {aid!r}")
    if rel != aid:
        raise ValueError(f"Asset path must match id ({aid!r}, got {rel!r})")
    if aid in seen_ids:
        raise ValueError(f"Duplicate asset id: {aid}")
    if raw.get("reviewStatus") != "approved":
        raise ValueError(f"Asset {aid} is not approved (reviewStatus={raw.get('reviewStatus')!r})")
    if raw.get("distribution") != "public":
        raise ValueError(f"Asset {aid} is not public (distribution={raw.get('distribution')!r})")
    if raw.get("retracted") is not False:
        raise ValueError(f"Asset {aid} is retracted or missing retracted=false")
    lic = raw.get("license")
    if not isinstance(lic, str) or not lic.strip():
        raise ValueError(f"Asset {aid} missing license")
    lic_low = lic.lower()
    if any(term in lic_low for term in BAD_LICENSE_TERMS):
        raise ValueError(f"Asset {aid} license not allowed for distribution: {lic!r}")
    hashes = raw.get("sha256")
    if not isinstance(hashes, dict) or not hashes:
        raise ValueError(f"Asset {aid} missing sha256 map")
    seen_ids.add(aid)
    expected_top.add(aid)
    approved_entries.append(raw)

for entry in entries:
    st = os.lstat(entry)
    if stat.S_ISLNK(st.st_mode):
        raise ValueError(f"Symlink rejected in model-pets: {entry.name}")
    if entry.name not in expected_top:
        raise ValueError(f"Unmanifested entry rejected in model-pets: {entry.name}")

if approved_entries:
    dst_root.mkdir(parents=True, exist_ok=True)
    os.chmod(dst_root, 0o755)
    sanitized_assets = []
    for raw in approved_entries:
        aid = raw["id"]
        asset_src = src_root / aid
        if not asset_src.exists():
            raise ValueError(f"Missing approved asset directory: {aid}")
        ast = os.lstat(asset_src)
        if stat.S_ISLNK(ast.st_mode) or not stat.S_ISDIR(ast.st_mode):
            raise ValueError(f"Asset path is not a regular directory: {aid}")
        hashes = raw["sha256"]
        actual_files = {}
        for child in sorted(asset_src.iterdir(), key=lambda x: x.name):
            name = child.name
            if name not in ALLOWED_EXACT and pathlib.Path(name).suffix.lower() not in ALLOWED_EXTS:
                raise ValueError(f"Disallowed file in asset {aid}: {name}")
            max_sz = 16 * 1024 * 1024 if pathlib.Path(name).suffix.lower() == ".webp" else 256 * 1024
            assert_safe_file(child, max_sz)
            actual_files[name] = child
        if set(actual_files.keys()) != set(hashes.keys()):
            raise ValueError(f"Asset {aid} file list does not match manifest sha256 map")
        if "pet.json" not in actual_files:
            raise ValueError(f"Asset {aid} missing pet.json")
        pet_obj = json.loads(actual_files["pet.json"].read_text(encoding="utf-8"), object_pairs_hook=no_dup_pairs)
        if not isinstance(pet_obj, dict) or pet_obj.get("id") != aid:
            raise ValueError(f"Asset {aid} pet.json id mismatch")
        sheet = pet_obj.get("spritesheetPath")
        if sheet != "spritesheet.webp" or "spritesheet.webp" not in actual_files:
            raise ValueError(f"Asset {aid} must use spritesheet.webp as spritesheetPath (got {sheet!r})")
        for name, expected_hash in hashes.items():
            if not isinstance(expected_hash, str) or not HEX64_RE.match(expected_hash):
                raise ValueError(f"Invalid sha256 digest for {aid}/{name}")
            got = sha256_file(actual_files[name])
            if got != expected_hash:
                raise ValueError(f"SHA-256 mismatch for {aid}/{name}")
        asset_dst = dst_root / aid
        asset_dst.mkdir(parents=True, exist_ok=True)
        os.chmod(asset_dst, 0o755)
        for name, src_file in actual_files.items():
            target = asset_dst / name
            shutil.copyfile(src_file, target)
            os.chmod(target, 0o644)
        sanitized_assets.append({
            "id": aid,
            "displayName": str(raw.get("displayName", aid)),
            "path": aid,
            "reviewStatus": "approved",
            "distribution": "public",
            "retracted": False,
            "license": raw["license"],
            "sha256": dict(sorted(hashes.items())),
        })
    out_manifest = dst_root / "manifest.json"
    out_manifest.write_text(json.dumps({"schemaVersion": 1, "assets": sanitized_assets}, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(out_manifest, 0o644)

print(json.dumps({"count": len(approved_entries), "ids": sorted(seen_ids)}))
PY
)" || fail "model-pets validation failed for ${MODEL_PETS_DIR}"
  MODEL_PETS_COUNT="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["count"])' "${META_PETS}")"
  MODEL_PETS_IDS_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["ids"]))' "${META_PETS}")"
  if [[ "${MODEL_PETS_COUNT}" -gt 0 ]]; then
    echo "   Validated ${MODEL_PETS_COUNT} approved model-pet asset pack(s)."
  else
    echo "   model-pets directory present with 0 approved packs (procedural fallback enabled)."
  fi
else
  echo "   Note: No assets/model-pets directory found (expected for dev builds; procedural fallback enabled)."
fi

# Prepare destination directories safely
mkdir -p "${APP_INSTALL_DIR}" "${BIN_DIR}" "${PLIST_DIR}" "${META_DIR}" "$(dirname "${LOG_PATH}")"
chmod 700 "${APP_INSTALL_DIR}" "${BIN_DIR}" "${META_DIR}"
if [[ ! -e "${LOG_PATH}" ]]; then
  touch "${LOG_PATH}"
fi
chmod 600 "${LOG_PATH}"

# Same-volume staging dirs inside destination roots guarantee atomic rename(2)
TS="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_DIR="${APP_INSTALL_DIR}/backups/install-${TS}-$$"
STAGE_APP_DIR="${APP_INSTALL_DIR}/.tmp-app-${TS}-$$"
STAGE_BIN_DIR="${BIN_DIR}/.tmp-bin-${TS}-$$"
STAGE_PLIST="${PLIST_DIR}/.tmp-${PLIST_LABEL}.plist.${TS}-$$"
STAGE_META="${META_DIR}/.tmp-resource-deployment.json.${TS}-$$"

mkdir -p "${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"

check_same_volume() {
  local a="$1"
  local b="$2"
  local da db
  da="$(stat -f '%d' "${a}")"
  db="$(stat -f '%d' "${b}")"
  if [[ "${da}" != "${db}" ]]; then
    fail "Same-volume atomic replacement check failed (${a} dev=${da} != ${b} dev=${db})."
  fi
}

# Rollback tracking
SWAPPED_APP=0
SWAPPED_NOTIFY=0
SWAPPED_HELPER=0
SWAPPED_PLIST=0
SWAPPED_META=0
HAD_OLD_APP=0
HAD_OLD_NOTIFY=0
HAD_OLD_HELPER=0
HAD_OLD_PLIST=0
HAD_OLD_META=0
INSTALL_COMMITTED=0

rollback() {
  local rc=$?
  set +e
  if [[ "${INSTALL_COMMITTED}" -eq 0 ]]; then
    if [[ "${SWAPPED_META}" -eq 1 ]]; then
      if [[ "${HAD_OLD_META}" -eq 1 && -f "${BACKUP_DIR}/resource-deployment.json.bak" ]]; then
        cp -p "${BACKUP_DIR}/resource-deployment.json.bak" "${STAGE_META}" && chmod 600 "${STAGE_META}" && mv -f "${STAGE_META}" "${META_PATH}"
      else
        rm -f "${META_PATH}"
      fi
    fi
    if [[ "${SWAPPED_PLIST}" -eq 1 ]]; then
      if [[ "${HAD_OLD_PLIST}" -eq 1 && -f "${BACKUP_DIR}/legacy-launchagent.plist" ]]; then
        cp -p "${BACKUP_DIR}/legacy-launchagent.plist" "${STAGE_PLIST}" && chmod 600 "${STAGE_PLIST}" && mv -f "${STAGE_PLIST}" "${PLIST_PATH}"
        if [[ "${NO_LAUNCH}" != "1" && -n "${LAUNCHCTL_BIN}" && -x "${LAUNCHCTL_BIN}" ]]; then
          "${LAUNCHCTL_BIN}" bootout "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1 || true
          "${LAUNCHCTL_BIN}" bootstrap "gui/${MY_UID}" "${PLIST_PATH}" >/dev/null 2>&1 || true
        fi
      else
        rm -f "${PLIST_PATH}"
      fi
    fi
    if [[ "${SWAPPED_HELPER}" -eq 1 ]]; then
      if [[ "${HAD_OLD_HELPER}" -eq 1 && -f "${BACKUP_DIR}/StageHelper.bak" ]]; then
        cp -p "${BACKUP_DIR}/StageHelper.bak" "${BIN_DIR}/.rb-helper-$$" && chmod 755 "${BIN_DIR}/.rb-helper-$$" && mv -f "${BIN_DIR}/.rb-helper-$$" "${BIN_DIR}/StageHelper"
      else
        rm -f "${BIN_DIR}/StageHelper"
      fi
    fi
    if [[ "${SWAPPED_NOTIFY}" -eq 1 ]]; then
      if [[ "${HAD_OLD_NOTIFY}" -eq 1 && -f "${BACKUP_DIR}/notify-stage.sh.bak" ]]; then
        cp -p "${BACKUP_DIR}/notify-stage.sh.bak" "${BIN_DIR}/.rb-notify-$$" && chmod 755 "${BIN_DIR}/.rb-notify-$$" && mv -f "${BIN_DIR}/.rb-notify-$$" "${BIN_DIR}/notify-stage.sh"
      else
        rm -f "${BIN_DIR}/notify-stage.sh"
      fi
    fi
    if [[ "${SWAPPED_APP}" -eq 1 ]]; then
      if [[ "${HAD_OLD_APP}" -eq 1 && -d "${BACKUP_DIR}/${APP_BUNDLE_NAME}" ]]; then
        rm -rf "${APP_BUNDLE}"
        mv "${BACKUP_DIR}/${APP_BUNDLE_NAME}" "${APP_BUNDLE}"
      else
        rm -rf "${APP_BUNDLE}"
      fi
    fi
  fi
  rm -rf "${STAGE_APP_DIR}" "${STAGE_BIN_DIR}" "${STAGE_PLIST}" "${STAGE_META}"
  cleanup_tmp
  if [[ "${INSTALL_COMMITTED}" -eq 0 && "${rc}" -ne 0 ]]; then
    echo "ERROR: Installation failed (rc=${rc}); rolled back staged changes. Backups retained at ${BACKUP_DIR}" >&2
  fi
  exit "${rc}"
}
trap rollback EXIT

echo "==> [2/5] Staging ${DISPLAY_NAME} bundle (${APP_BUNDLE_NAME}) & stable helpers"
mkdir -p "${STAGE_APP_DIR}/${APP_BUNDLE_NAME}/Contents/MacOS" \
  "${STAGE_APP_DIR}/${APP_BUNDLE_NAME}/Contents/Helpers" \
  "${STAGE_APP_DIR}/${APP_BUNDLE_NAME}/Contents/Resources/bin" \
  "${STAGE_BIN_DIR}"
chmod 700 "${STAGE_APP_DIR}" "${STAGE_BIN_DIR}"
check_same_volume "${STAGE_APP_DIR}" "${APP_INSTALL_DIR}"
check_same_volume "${STAGE_BIN_DIR}" "${BIN_DIR}"

STAGED_BUNDLE="${STAGE_APP_DIR}/${APP_BUNDLE_NAME}"
if [[ -n "${SOURCE_APP_BUNDLE}" ]]; then
  ditto "${SOURCE_APP_BUNDLE}" "${STAGED_BUNDLE}"
  # Ensure stable helper copies exist in canonical locations even if source used Resources/bin
  if [[ ! -f "${STAGED_BUNDLE}/Contents/Helpers/StageHelper" ]]; then
    cp "${RELEASE_HELPER_BIN}" "${STAGED_BUNDLE}/Contents/Helpers/StageHelper"
    chmod 755 "${STAGED_BUNDLE}/Contents/Helpers/StageHelper"
  fi
  if [[ ! -f "${STAGED_BUNDLE}/Contents/Resources/bin/notify-stage.sh" ]]; then
    cp "${RELEASE_NOTIFY_SCRIPT}" "${STAGED_BUNDLE}/Contents/Resources/bin/notify-stage.sh"
    chmod 755 "${STAGED_BUNDLE}/Contents/Resources/bin/notify-stage.sh"
  fi
else
  cp "${RELEASE_APP_BIN}" "${STAGED_BUNDLE}/Contents/MacOS/OrcaPetStage"
  cp "${RELEASE_HELPER_BIN}" "${STAGED_BUNDLE}/Contents/Helpers/StageHelper"
  cp "${RELEASE_NOTIFY_SCRIPT}" "${STAGED_BUNDLE}/Contents/Resources/bin/notify-stage.sh"
  chmod 755 \
    "${STAGED_BUNDLE}/Contents/MacOS/OrcaPetStage" \
    "${STAGED_BUNDLE}/Contents/Helpers/StageHelper" \
    "${STAGED_BUNDLE}/Contents/Resources/bin/notify-stage.sh"
  cat > "${STAGED_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>OrcaPetStage</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>${BUNDLE_ID}.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>orcapet</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF
  plutil -lint "${STAGED_BUNDLE}/Contents/Info.plist" >/dev/null
fi

if [[ -z "${SOURCE_APP_BUNDLE}" ]]; then
  if [[ -n "${STAGE_MODEL_PETS_DIR}" && -d "${STAGE_MODEL_PETS_DIR}" ]]; then
    rm -rf "${STAGED_BUNDLE}/Contents/Resources/model-pets"
    ditto "${STAGE_MODEL_PETS_DIR}" "${STAGED_BUNDLE}/Contents/Resources/model-pets"
  fi
  echo "   Signing assembled app bundle inside-out (ad-hoc)"
  codesign --force --sign - "${STAGED_BUNDLE}/Contents/Helpers/StageHelper"
  codesign --force --sign - "${STAGED_BUNDLE}/Contents/MacOS/OrcaPetStage"
  codesign --force --sign - "${STAGED_BUNDLE}"
  codesign --verify --deep --strict "${STAGED_BUNDLE}" || fail "App bundle signature verification failed."
fi

# Stage co-located stable helpers in BIN_DIR's own directory (same volume),
# copying StageHelper from the signed bundle so hashes match ResourceInstaller.
cp "${STAGED_BUNDLE}/Contents/Resources/bin/notify-stage.sh" "${STAGE_BIN_DIR}/notify-stage.sh"
cp "${STAGED_BUNDLE}/Contents/Helpers/StageHelper" "${STAGE_BIN_DIR}/StageHelper"
chmod 755 "${STAGE_BIN_DIR}/notify-stage.sh" "${STAGE_BIN_DIR}/StageHelper"

NOTIFY_SHA="$(shasum -a 256 "${STAGE_BIN_DIR}/notify-stage.sh" | awk '{print $1}')"
HELPER_SHA="$(shasum -a 256 "${STAGE_BIN_DIR}/StageHelper" | awk '{print $1}')"

# Back up any existing installation artifacts (0600 files inside 0700 backup dir)
echo "==> [3/5] Backing up existing state (if any) and atomically replacing"
if [[ -d "${APP_BUNDLE}" ]]; then
  HAD_OLD_APP=1
  ditto "${APP_BUNDLE}" "${BACKUP_DIR}/${APP_BUNDLE_NAME}"
fi
if [[ -f "${BIN_DIR}/notify-stage.sh" ]]; then
  HAD_OLD_NOTIFY=1
  cp -p "${BIN_DIR}/notify-stage.sh" "${BACKUP_DIR}/notify-stage.sh.bak"
  chmod 600 "${BACKUP_DIR}/notify-stage.sh.bak"
fi
if [[ -f "${BIN_DIR}/StageHelper" ]]; then
  HAD_OLD_HELPER=1
  cp -p "${BIN_DIR}/StageHelper" "${BACKUP_DIR}/StageHelper.bak"
  chmod 600 "${BACKUP_DIR}/StageHelper.bak"
fi
if [[ -f "${META_PATH}" ]]; then
  HAD_OLD_META=1
  cp -p "${META_PATH}" "${BACKUP_DIR}/resource-deployment.json.bak"
  chmod 600 "${BACKUP_DIR}/resource-deployment.json.bak"
fi

LEGACY_HAD_KEEPALIVE=0
if [[ -f "${PLIST_PATH}" ]]; then
  HAD_OLD_PLIST=1
  plutil -lint "${PLIST_PATH}" >/dev/null || fail "Existing LaunchAgent plist is invalid: ${PLIST_PATH}"
  OLD_LABEL="$(plutil -extract Label raw -o - "${PLIST_PATH}" 2>/dev/null || echo "")"
  [[ "${OLD_LABEL}" == "${PLIST_LABEL}" ]] || fail "Existing plist Label '${OLD_LABEL}' does not match '${PLIST_LABEL}'; refusing to overwrite."
  if KA_XML="$(plutil -extract KeepAlive xml1 -o - "${PLIST_PATH}" 2>/dev/null)"; then
    if grep -q '<true/>' <<< "${KA_XML}"; then
      LEGACY_HAD_KEEPALIVE=1
    elif grep -q '<dict>' <<< "${KA_XML}" && ! grep -q '<dict/>' <<< "${KA_XML}"; then
      LEGACY_HAD_KEEPALIVE=1
    fi
  fi
  cp -p "${PLIST_PATH}" "${BACKUP_DIR}/legacy-launchagent.plist"
  chmod 600 "${BACKUP_DIR}/legacy-launchagent.plist"
  cat > "${BACKUP_DIR}/legacy-launchagent.meta.json" <<EOF
{
  "label": "${PLIST_LABEL}",
  "hadKeepAlive": $([[ "${LEGACY_HAD_KEEPALIVE}" -eq 1 ]] && echo "true" || echo "false"),
  "backedUpAt": "${TS}"
}
EOF
  chmod 600 "${BACKUP_DIR}/legacy-launchagent.meta.json"
  if [[ "${LEGACY_HAD_KEEPALIVE}" -eq 1 ]]; then
    echo "   Backed up legacy KeepAlive=true LaunchAgent plist (0600); switching to KeepAlive=false."
  fi
fi

# Atomic swap: app bundle, then co-located helpers
if [[ "${HAD_OLD_APP}" -eq 1 ]]; then
  OLD_APP_TMP="${APP_INSTALL_DIR}/.old-app-${TS}-$$"
  mv "${APP_BUNDLE}" "${OLD_APP_TMP}"
  if ! mv "${STAGED_BUNDLE}" "${APP_BUNDLE}"; then
    mv "${OLD_APP_TMP}" "${APP_BUNDLE}" || true
    fail "Failed to move staged app bundle into place."
  fi
  SWAPPED_APP=1
  rm -rf "${OLD_APP_TMP}"
else
  mv "${STAGED_BUNDLE}" "${APP_BUNDLE}"
  SWAPPED_APP=1
fi

mv -f "${STAGE_BIN_DIR}/notify-stage.sh" "${BIN_DIR}/notify-stage.sh"
SWAPPED_NOTIFY=1
mv -f "${STAGE_BIN_DIR}/StageHelper" "${BIN_DIR}/StageHelper"
SWAPPED_HELPER=1

# Write LaunchAgent plist with KeepAlive=false and RunAtLoad=false by default
# so quitting NEVER auto-restarts and SMAppService remains the sole login-item source.
RUN_AT_LOAD_XML="<false/>"
if [[ "${RUN_AT_LOAD}" -eq 1 ]]; then
  RUN_AT_LOAD_XML="<true/>"
fi

echo "==> [4/5] Writing LaunchAgent plist ${PLIST_LABEL} (KeepAlive=false)"
cat > "${STAGE_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${PLIST_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_BIN}</string>
    </array>
    <key>RunAtLoad</key>
    ${RUN_AT_LOAD_XML}
    <key>KeepAlive</key>
    <false/>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>ORCA_PET_STAGE_PORT</key>
        <string>${STAGE_PORT}</string>
        <key>ORCA_PET_STAGE_ROOT</key>
        <string>${APP_INSTALL_DIR}</string>
        <key>ORCA_PET_STAGE_BIN_DIR</key>
        <string>${BIN_DIR}</string>
        <key>ORCA_PET_STAGE_CONFIG_PATH</key>
        <string>${CONFIG_PATH}</string>
        <key>ORCA_PET_STAGE_STATE_PATH</key>
        <string>${STATE_PATH}</string>
        <key>ORCA_PET_STAGE_TOKEN_PATH</key>
        <string>${TOKEN_PATH}</string>
        <key>ORCA_PET_STAGE_LAUNCH_AGENT_RUN_AT_LOAD</key>
        <string>${RUN_AT_LOAD}</string>
    </dict>
</dict>
</plist>
EOF
plutil -lint "${STAGE_PLIST}" >/dev/null
chmod 600 "${STAGE_PLIST}"
mv -f "${STAGE_PLIST}" "${PLIST_PATH}"
SWAPPED_PLIST=1

if [[ "${NO_LAUNCH}" != "1" ]]; then
  [[ -x "${LAUNCHCTL_BIN}" ]] || fail "launchctl executable not found: ${LAUNCHCTL_BIN}"
  if "${LAUNCHCTL_BIN}" print "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1; then
    "${LAUNCHCTL_BIN}" bootout "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      if ! "${LAUNCHCTL_BIN}" print "gui/${MY_UID}/${PLIST_LABEL}" >/dev/null 2>&1; then
        break
      fi
      sleep 0.1
    done
  fi
  "${LAUNCHCTL_BIN}" bootstrap "gui/${MY_UID}" "${PLIST_PATH}"
  "${LAUNCHCTL_BIN}" kickstart -k "gui/${MY_UID}/${PLIST_LABEL}"

  if [[ "${ISOLATED}" != "1" ]]; then
    echo "==> Waiting for http://127.0.0.1:${STAGE_PORT}/health ..."
    HEALTH_JSON=""
    for _ in $(seq 1 25); do
      if HEALTH_JSON="$(curl -fsS "http://127.0.0.1:${STAGE_PORT}/health" 2>/dev/null)"; then
        break
      fi
      sleep 0.25
    done
    if [[ -z "${HEALTH_JSON}" ]]; then
      tail -n 30 "${LOG_PATH}" 2>/dev/null || true
      fail "AI Pet Stage did not respond on http://127.0.0.1:${STAGE_PORT}/health"
    fi
    if command -v python3 >/dev/null 2>&1; then
      python3 -c '
import json, sys
data = json.loads(sys.argv[1])
assert data.get("ok") is True and data.get("status") == "ok", f"bad health: {data}"
print(f"   Health OK: v{data.get(\"version\", \"?\")}")
' "${HEALTH_JSON}"
    fi
  fi
else
  echo "   Skipped launchctl bootstrap/health probe (--no-launch)."
fi

# Write deployment metadata (0600)
DEPLOYED_MS="$(date +%s)000"
cat > "${STAGE_META}" <<EOF
{
  "schemaVersion": 1,
  "appVersion": "${APP_VERSION}",
  "bundleIdentifier": "${BUNDLE_ID}",
  "displayName": "${DISPLAY_NAME}",
  "notifyScriptSHA256": "${NOTIFY_SHA}",
  "stageHelperSHA256": "${HELPER_SHA}",
  "deployedAtMs": ${DEPLOYED_MS},
  "modelPetsCount": ${MODEL_PETS_COUNT},
  "modelPetsIds": ${MODEL_PETS_IDS_JSON},
  "legacyKeepAliveMigrated": $([[ "${LEGACY_HAD_KEEPALIVE}" -eq 1 ]] && echo "true" || echo "false"),
  "smAppServiceHandoff": $([[ "${SMAPPSERVICE_HANDOFF}" -eq 1 || "${RUN_AT_LOAD}" -eq 0 ]] && echo "true" || echo "false")
}
EOF
chmod 600 "${STAGE_META}"
mv -f "${STAGE_META}" "${META_PATH}"
SWAPPED_META=1

# Commit core installation before optional Orca plugin step so plugin approval wait doesn't roll back the app
INSTALL_COMMITTED=1

# Step 5: Optional Orca plugin (explicit opt-in ONLY, NEVER auto-approves!)
echo "==> [5/5] Optional Orca bridge plugin"
ORCA_BIN="${ORCA_BIN_OVERRIDE}"
if [[ -z "${ORCA_BIN}" && "${ISOLATED}" != "1" ]]; then
  ORCA_BIN="$(command -v orca || true)"
  if [[ -z "${ORCA_BIN}" && -x "/Applications/Orca.app/Contents/Resources/bin/orca" ]]; then
    ORCA_BIN="/Applications/Orca.app/Contents/Resources/bin/orca"
  fi
fi

if [[ "${WITH_ORCA_PLUGIN}" -eq 1 ]]; then
  [[ -n "${ORCA_BIN}" && -x "${ORCA_BIN}" ]] || fail "--with-orca-plugin requested, but Orca CLI was not found."
  assert_safe_existing_dir "${STAGED_PLUGIN_DIR}"
  TMP_PLUGIN_STAGE="${APP_INSTALL_DIR}/.tmp-plugin-${TS}-$$"
  mkdir -p "${TMP_PLUGIN_STAGE}"
  cp -f "${ROOT_DIR}/plugin/orca-plugin.json" "${TMP_PLUGIN_STAGE}/orca-plugin.json"
  cp -f "${ROOT_DIR}/plugin/tsconfig.json" "${TMP_PLUGIN_STAGE}/tsconfig.json"
  ditto "${ROOT_DIR}/plugin/src" "${TMP_PLUGIN_STAGE}/src"
  if [[ -d "${STAGED_PLUGIN_DIR}" ]]; then
    rm -rf "${STAGED_PLUGIN_DIR}"
  fi
  mv "${TMP_PLUGIN_STAGE}" "${STAGED_PLUGIN_DIR}"

  "${ORCA_BIN}" plugin validate "${STAGED_PLUGIN_DIR}"

  # Attempt install/update WITHOUT --approve. If exit code 3 indicates approval is required,
  # print manual instructions and NEVER auto-approve permission fingerprints.
  set +e
  PLUGIN_OUT="$("${ORCA_BIN}" plugin install "${STAGED_PLUGIN_DIR}" --json 2>&1)"
  PLUGIN_RC=$?
  set -e

  if [[ "${PLUGIN_RC}" -eq 0 ]]; then
    echo "   Plugin installed (awaiting manual enable/verification inside Orca if required)."
  elif [[ "${PLUGIN_RC}" -eq 3 ]]; then
    echo "   PLUGIN_APPROVAL_REQUIRED: Orca plugin staged at ${STAGED_PLUGIN_DIR}, NOT auto-approved."
    echo "   Review requested permissions in Orca and approve manually before enabling."
  else
    echo "WARNING: orca plugin install exited with code ${PLUGIN_RC}: ${PLUGIN_OUT}" >&2
    echo "   App installation remains complete; retry plugin install manually after resolving the error." >&2
  fi
elif [[ -n "${ORCA_BIN}" ]]; then
  echo "   Skipped (Orca detected). Re-run with --with-orca-plugin to stage the optional bridge plugin (manual approval required)."
else
  echo "   Skipped (standalone mode; Orca not installed)."
fi

cat <<EOF

Installation complete: ${DISPLAY_NAME} (${APP_BUNDLE_NAME} v${APP_VERSION})
  Helpers: ${BIN_DIR}/notify-stage.sh and ${BIN_DIR}/StageHelper
  Backup:  ${BACKUP_DIR}
  KeepAlive disabled: quitting the app will not auto-restart it.
  Next: open ${DISPLAY_NAME}, connect tools from Settings (or run integrate-tools.py install <tool>).
EOF
if [[ "${SMAPPSERVICE_HANDOFF}" -eq 1 ]]; then
  echo "  Login item: RunAtLoad disabled for SMAppService handoff; enable Launch at Login in Settings."
fi
