#!/usr/bin/env bash
set -euo pipefail

# Release & dev packaging pipeline for AI Pet Stage (OrcaPetStage.app).
# - Strictly separates offline ad-hoc dev bundles (--mode dev) from formal distributable
#   Developer ID + hardened runtime + notarized + stapled releases (--mode release).
# - Display name: "AI Pet Stage"; keeps OrcaPetStage.app and existing data path compatibility.
# - Stages optional approved assets/model-pets/<asset-id>/ -> Contents/Resources/model-pets/
#   (zero fixed 7-pack requirement; rejects private, unreviewed, retracted, or unmanifested assets).
# - Reports preinstalled asset and signing/notarization authorization gaps honestly in release-report.json.
# - Never falls back to ad-hoc signing in --mode release.
# - Supports --isolated --tools-dir <mock> strictly for offline pipeline verification (always marks
#   mockedTools=true and releaseReady=false).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DISPLAY_NAME="AI Pet Stage"
APP_BUNDLE_NAME="OrcaPetStage.app"
DEFAULT_BUNDLE_ID="com.local.orca-pet-stage"
DEFAULT_VERSION="0.5.0"
DEFAULT_BUILD_NUMBER="5"

MODE="dev"
ARCH="universal"
OUTPUT_DIR=""
VERSION="${ORCA_PET_STAGE_VERSION:-${DEFAULT_VERSION}}"
BUILD_NUMBER="${ORCA_PET_STAGE_BUILD_NUMBER:-${DEFAULT_BUILD_NUMBER}}"
BUNDLE_ID="${ORCA_PET_STAGE_BUNDLE_ID:-${DEFAULT_BUNDLE_ID}}"
SIGN_IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
NOTARY_PROFILE="${NOTARYTOOL_KEYCHAIN_PROFILE:-}"
MODEL_PETS_DIR="${ORCA_PET_STAGE_MODEL_PETS_DIR:-${ROOT_DIR}/assets/model-pets}"
REQUIRE_MODEL_PETS=0
ENTITLEMENTS_PATH=""
ISOLATED="${ORCA_PET_STAGE_ISOLATED:-0}"
TOOLS_DIR=""
PREBUILT_ARM64_DIR=""
PREBUILT_X86_64_DIR=""
PREBUILT_UNIVERSAL_DIR=""
SKIP_NOTARIZE=0
NO_ARCHIVE=0
DRY_RUN_CHECK_ONLY=0

usage() {
  cat <<'EOF'
Usage: package-release.sh [options]

Options:
  --mode <dev|release>         dev = offline ad-hoc build (default, NOT distributable);
                               release = formal universal Developer ID + notarized + stapled build
  --arch <universal|native|arm64|x86_64>
                               Target architecture (default: universal; release requires universal)
  --output-dir <dir>           Output directory for .app, archive, .sha256, and release-report.json
  --version <ver>              CFBundleShortVersionString (default: 0.5.0)
  --build-number <num>         CFBundleVersion (default: 5)
  --bundle-id <id>             CFBundleIdentifier (default: com.local.orca-pet-stage)
  --sign-identity <identity>   Developer ID Application identity (or env DEVELOPER_ID_APPLICATION)
  --notary-profile <profile>   notarytool keychain profile (or env NOTARYTOOL_KEYCHAIN_PROFILE)
  --entitlements <plist>       Optional entitlements plist for hardened runtime signing
  --model-pets-dir <dir>       Optional assets/model-pets directory
  --require-model-pets         Fail if 0 approved model-pets packs are staged
  --prebuilt-arm64-dir <dir>   Prebuilt arm64 dir containing OrcaPetStage and StageHelper
  --prebuilt-x86_64-dir <dir>  Prebuilt x86_64 dir containing OrcaPetStage and StageHelper
  --prebuilt-universal-dir <dir>
                               Prebuilt universal dir containing OrcaPetStage and StageHelper
  --isolated                   Enable isolated test mode (required for --tools-dir mocks)
  --tools-dir <dir>            Mock signing/notary tools dir (only allowed with --isolated;
                               forces releaseReady=false and mockedTools=true)
  --no-archive                 Build and sign .app without creating zip archive
  --skip-notarize              Only allowed in --mode dev (rejected in --mode release)
  --check-gaps-only            Evaluate and emit release-report.json gap check without building
  -h, --help                   Show this help message

Notarization credentials (release mode, preferred order, never echoed):
  1. --notary-profile / NOTARYTOOL_KEYCHAIN_PROFILE
  2. ASC_KEY_PATH + ASC_KEY_ID + ASC_ISSUER_ID
  3. APPLE_ID + APPLE_TEAM_ID + APPLE_APP_SPECIFIC_PASSWORD
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --build-number) BUILD_NUMBER="$2"; shift 2 ;;
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    --sign-identity) SIGN_IDENTITY="$2"; shift 2 ;;
    --notary-profile) NOTARY_PROFILE="$2"; shift 2 ;;
    --entitlements) ENTITLEMENTS_PATH="$2"; shift 2 ;;
    --model-pets-dir) MODEL_PETS_DIR="$2"; shift 2 ;;
    --require-model-pets) REQUIRE_MODEL_PETS=1; shift ;;
    --prebuilt-arm64-dir) PREBUILT_ARM64_DIR="$2"; shift 2 ;;
    --prebuilt-x86_64-dir) PREBUILT_X86_64_DIR="$2"; shift 2 ;;
    --prebuilt-universal-dir) PREBUILT_UNIVERSAL_DIR="$2"; shift 2 ;;
    --isolated) ISOLATED=1; shift ;;
    --tools-dir) TOOLS_DIR="$2"; shift 2 ;;
    --no-archive) NO_ARCHIVE=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    --check-gaps-only) DRY_RUN_CHECK_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "${MODE}" == "adhoc" ]] && MODE="dev"
if [[ "${MODE}" != "dev" && "${MODE}" != "release" ]]; then
  echo "ERROR: Invalid --mode '${MODE}' (expected dev or release)." >&2
  exit 2
fi
case "${ARCH}" in
  universal|native|arm64|x86_64) ;;
  *)
    echo "ERROR: Invalid --arch '${ARCH}' (expected universal, native, arm64, or x86_64)." >&2
    exit 2
    ;;
esac
if [[ -z "${OUTPUT_DIR}" ]]; then
  echo "ERROR: --output-dir is required." >&2
  exit 2
fi
if [[ -n "${TOOLS_DIR}" && "${ISOLATED}" != "1" ]]; then
  echo "ERROR: --tools-dir is strictly restricted to --isolated test mode." >&2
  exit 2
fi
if ! [[ "${BUNDLE_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\.[A-Za-z0-9][A-Za-z0-9-]*)+$ ]]; then
  echo "ERROR: Invalid reverse-DNS bundle ID '${BUNDLE_ID}'." >&2
  exit 2
fi
if ! [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]]; then
  echo "ERROR: Invalid version '${VERSION}'." >&2
  exit 2
fi
if ! [[ "${BUILD_NUMBER}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Invalid build number '${BUILD_NUMBER}'." >&2
  exit 2
fi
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

OUTPUT_DIR="$(normalize_path "${OUTPUT_DIR}")"
MODEL_PETS_DIR="$(normalize_path "${MODEL_PETS_DIR}")"
ENTITLEMENTS_PATH="$(normalize_path "${ENTITLEMENTS_PATH}")"
TOOLS_DIR="$(normalize_path "${TOOLS_DIR}")"
PREBUILT_ARM64_DIR="$(normalize_path "${PREBUILT_ARM64_DIR}")"
PREBUILT_X86_64_DIR="$(normalize_path "${PREBUILT_X86_64_DIR}")"
PREBUILT_UNIVERSAL_DIR="$(normalize_path "${PREBUILT_UNIVERSAL_DIR}")"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: Packaging requires macOS 13+." >&2
  exit 1
fi
if [[ -n "${ENTITLEMENTS_PATH}" ]]; then
  [[ -f "${ENTITLEMENTS_PATH}" && ! -L "${ENTITLEMENTS_PATH}" ]] || {
    echo "ERROR: Invalid entitlements plist: ${ENTITLEMENTS_PATH}" >&2
    exit 1
  }
fi

MOCKED_TOOLS=0
if [[ -n "${TOOLS_DIR}" ]]; then
  MOCKED_TOOLS=1
  [[ -d "${TOOLS_DIR}" && ! -L "${TOOLS_DIR}" ]] || {
    echo "ERROR: Invalid --tools-dir: ${TOOLS_DIR}" >&2
    exit 1
  }
fi

# Resolve toolchain binaries (real tools by default; mock tools only in --isolated --tools-dir).
resolve_tool() {
  local name="$1"
  local fallback="$2"
  if [[ -n "${TOOLS_DIR}" && -x "${TOOLS_DIR}/${name}" ]]; then
    printf '%s' "${TOOLS_DIR}/${name}"
    return 0
  fi
  if command -v "${name}" >/dev/null 2>&1; then
    command -v "${name}"
    return 0
  fi
  if [[ -n "${fallback}" && -x "${fallback}" ]]; then
    printf '%s' "${fallback}"
    return 0
  fi
  if command -v xcrun >/dev/null 2>&1; then
    local found
    found="$(xcrun --find "${name}" 2>/dev/null || true)"
    if [[ -n "${found}" && -x "${found}" ]]; then
      printf '%s' "${found}"
      return 0
    fi
  fi
  return 1
}

CODESIGN_BIN="$(resolve_tool codesign /usr/bin/codesign || true)"
LIPO_BIN="$(resolve_tool lipo /usr/bin/lipo || true)"
NOTARYTOOL_BIN="$(resolve_tool notarytool "" || true)"
STAPLER_BIN="$(resolve_tool stapler /usr/bin/stapler || true)"
SPCTL_BIN="$(resolve_tool spctl /usr/sbin/spctl || true)"
SECURITY_BIN="$(resolve_tool security /usr/bin/security || true)"

command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 is required for packaging validation." >&2; exit 1; }
command -v ditto >/dev/null 2>&1 || { echo "ERROR: ditto is required." >&2; exit 1; }
command -v plutil >/dev/null 2>&1 || { echo "ERROR: plutil is required." >&2; exit 1; }
command -v shasum >/dev/null 2>&1 || { echo "ERROR: shasum is required." >&2; exit 1; }

if [[ -L "${OUTPUT_DIR}" ]]; then
  echo "ERROR: Refusing symlinked --output-dir: ${OUTPUT_DIR}" >&2
  exit 1
fi
mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(normalize_path "$(cd "${OUTPUT_DIR}" && pwd)")"

TMP_BASE="$(normalize_path "${TMPDIR:-/tmp}")"
[[ -n "${TMP_BASE}" ]] || TMP_BASE="/tmp"
WORK_DIR="$(mktemp -d "${TMP_BASE}/ai-pet-stage-pkg.XXXXXX")"
chmod 700 "${WORK_DIR}"
cleanup() {
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

REPORT_PATH="${OUTPUT_DIR}/release-report.json"

# Track explicit release readiness & authorization/asset gaps
GAPS=()
add_gap() {
  GAPS+=("$1")
}

if [[ "${ARCH}" != "universal" ]]; then
  add_gap "not_universal_arch:${ARCH}"
fi
if [[ "${BUNDLE_ID}" == com.local.* ]]; then
  add_gap "local_bundle_id"
fi
if [[ "${MOCKED_TOOLS}" -eq 1 ]]; then
  add_gap "mocked_signing_tools"
fi

# Evaluate signing & notarization prerequisites without accessing private keys or echoing secrets
NOTARY_AUTH_MODE="none"
if [[ -n "${NOTARY_PROFILE}" ]]; then
  NOTARY_AUTH_MODE="keychain_profile"
elif [[ -n "${ASC_KEY_PATH:-}" && -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]]; then
  if [[ -f "${ASC_KEY_PATH}" && ! -L "${ASC_KEY_PATH}" ]]; then
    NOTARY_AUTH_MODE="asc_api_key"
  else
    add_gap "missing_asc_key_file"
  fi
elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]; then
  NOTARY_AUTH_MODE="apple_id_env"
fi

HAS_DEV_ID_CERT=0
if [[ "${MODE}" == "release" ]]; then
  if [[ -z "${SIGN_IDENTITY}" ]]; then
    add_gap "missing_developer_id_identity"
  elif [[ "${SIGN_IDENTITY}" == "-" || "${SIGN_IDENTITY}" != Developer\ ID\ Application:* ]]; then
    add_gap "invalid_developer_id_identity"
  else
    if [[ "${MOCKED_TOOLS}" -eq 1 ]]; then
      HAS_DEV_ID_CERT=1
    elif [[ -n "${SECURITY_BIN}" ]]; then
      IDENTITIES_OUT="$("${SECURITY_BIN}" find-identity -v -p codesigning 2>/dev/null || true)"
      if grep -Fq "${SIGN_IDENTITY}" <<< "${IDENTITIES_OUT}"; then
        HAS_DEV_ID_CERT=1
      else
        add_gap "developer_id_identity_not_in_keychain"
      fi
    else
      add_gap "missing_security_cli"
    fi
  fi

  if [[ "${NOTARY_AUTH_MODE}" == "none" ]]; then
    add_gap "missing_notarization_credentials"
  fi
  [[ -n "${CODESIGN_BIN}" ]] || add_gap "missing_codesign"
  [[ -n "${LIPO_BIN}" ]] || add_gap "missing_lipo"
  [[ -n "${NOTARYTOOL_BIN}" ]] || add_gap "missing_notarytool"
  [[ -n "${STAPLER_BIN}" ]] || add_gap "missing_stapler"
  [[ -n "${SPCTL_BIN}" ]] || add_gap "missing_spctl"
else
  add_gap "adhoc_signing_not_for_distribution"
  if [[ "${NOTARY_AUTH_MODE}" == "none" ]]; then
    add_gap "missing_notarization_credentials"
  fi
fi

# Strictly validate optional approved assets/model-pets/<asset-id>/ (never fixed 7 packs!)
STAGE_MODEL_PETS_DIR="${WORK_DIR}/model-pets"
MODEL_PETS_COUNT=0
MODEL_PETS_IDS_JSON="[]"
MODEL_PETS_GAP="missing_model_pets"

if [[ -e "${MODEL_PETS_DIR}" || -L "${MODEL_PETS_DIR}" ]]; then
  [[ ! -L "${MODEL_PETS_DIR}" && -d "${MODEL_PETS_DIR}" ]] || {
    echo "ERROR: Invalid model-pets path (symlink or non-directory): ${MODEL_PETS_DIR}" >&2
    exit 1
  }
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
        raise ValueError(f"Asset {aid} reviewStatus must be 'approved' (got {raw.get('reviewStatus')!r})")
    if raw.get("distribution") != "public":
        raise ValueError(f"Asset {aid} distribution must be 'public' (got {raw.get('distribution')!r})")
    if raw.get("retracted") is not False:
        raise ValueError(f"Asset {aid} must explicitly set retracted=false")
    lic = raw.get("license")
    if not isinstance(lic, str) or not lic.strip():
        raise ValueError(f"Asset {aid} missing license")
    lic_low = lic.lower()
    if any(term in lic_low for term in BAD_LICENSE_TERMS):
        raise ValueError(f"Asset {aid} license disallowed for distribution: {lic!r}")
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
            if sha256_file(actual_files[name]) != expected_hash:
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
)" || {
    echo "ERROR: model-pets validation failed for ${MODEL_PETS_DIR}" >&2
    exit 1
  }
  MODEL_PETS_COUNT="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["count"])' "${META_PETS}")"
  MODEL_PETS_IDS_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["ids"]))' "${META_PETS}")"
fi

if [[ "${MODEL_PETS_COUNT}" -gt 0 ]]; then
  MODEL_PETS_GAP="none"
else
  add_gap "missing_model_pets"
fi

write_report() {
  local status="$1"
  local notarized="$2"
  local stapled="$3"
  local gatekeeper="$4"
  local archive_name="$5"
  local archive_sha="$6"
  local release_ready="false"
  if [[ "${MODE}" == "release" && "${status}" == "ok" && "${MOCKED_TOOLS}" -eq 0 && "${HAS_DEV_ID_CERT}" -eq 1 && "${notarized}" == "true" && "${stapled}" == "true" && "${gatekeeper}" == "true" && "${ARCH}" == "universal" ]]; then
    release_ready="true"
  fi
  local gaps_json
  gaps_json="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${GAPS[@]+"${GAPS[@]}"}")"
  python3 - "${REPORT_PATH}" "${status}" "${MODE}" "${DISPLAY_NAME}" "${APP_BUNDLE_NAME}" "${BUNDLE_ID}" "${VERSION}" "${BUILD_NUMBER}" "${ARCH}" "${MOCKED_TOOLS}" "${release_ready}" "${notarized}" "${stapled}" "${gatekeeper}" "${NOTARY_AUTH_MODE}" "${MODEL_PETS_COUNT}" "${MODEL_PETS_IDS_JSON}" "${MODEL_PETS_GAP}" "${gaps_json}" "${archive_name}" "${archive_sha}" <<'PY'
import datetime, json, sys

(
    report_path, status, mode, display_name, bundle_name, bundle_id, version, build_number,
    arch, mocked_tools, release_ready, notarized, stapled, gatekeeper, notary_auth,
    pets_count, pets_ids_json, pets_gap, gaps_json, archive_name, archive_sha
) = sys.argv[1:22]

report = {
    "schemaVersion": 1,
    "generatedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "status": status,
    "mode": mode,
    "distributionClass": (
        "mocked-test-only" if mocked_tools == "1"
        else ("formal-release" if release_ready == "true" else "dev-adhoc-not-for-distribution")
    ),
    "releaseReady": release_ready == "true",
    "mockedTools": mocked_tools == "1",
    "displayName": display_name,
    "bundleName": bundle_name,
    "bundleIdentifier": bundle_id,
    "version": version,
    "buildNumber": build_number,
    "arch": arch,
    "signing": {
        "mode": "developer-id" if mode == "release" else "adhoc",
        "hardenedRuntime": True,
        "timestamp": mode == "release",
    },
    "notarization": {
        "authMode": notary_auth,
        "notarized": notarized == "true",
        "stapled": stapled == "true",
        "gatekeeperVerified": gatekeeper == "true",
    },
    "preinstalledModelPets": {
        "count": int(pets_count),
        "ids": json.loads(pets_ids_json),
        "gap": pets_gap,
    },
    "artifact": {
        "archive": archive_name or None,
        "sha256": archive_sha or None,
    },
    "gaps": json.loads(gaps_json),
}

with open(report_path, "w", encoding="utf-8") as fh:
    json.dump(report, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

# Fail-closed authorization/contract checks BEFORE building in --mode release
if [[ "${MODE}" == "release" ]]; then
  if [[ "${SKIP_NOTARIZE}" -eq 1 ]]; then
    write_report "failed_policy" "false" "false" "false" "" ""
    echo "ERROR: --skip-notarize is forbidden in --mode release." >&2
    exit 2
  fi
  if [[ "${ARCH}" != "universal" ]]; then
    write_report "failed_policy" "false" "false" "false" "" ""
    echo "ERROR: --mode release requires --arch universal (got '${ARCH}')." >&2
    exit 2
  fi
  if [[ "${HAS_DEV_ID_CERT}" -ne 1 || "${NOTARY_AUTH_MODE}" == "none" || -z "${CODESIGN_BIN}" || -z "${LIPO_BIN}" || -z "${NOTARYTOOL_BIN}" || -z "${STAPLER_BIN}" || -z "${SPCTL_BIN}" ]]; then
    write_report "failed_missing_prerequisites" "false" "false" "false" "" ""
    echo "ERROR: Formal release prerequisites missing (no ad-hoc fallback). Gaps: ${GAPS[*]}" >&2
    exit 3
  fi
fi

if [[ "${REQUIRE_MODEL_PETS}" -eq 1 && "${MODEL_PETS_COUNT}" -eq 0 ]]; then
  write_report "failed_missing_model_pets" "false" "false" "false" "" ""
  echo "ERROR: --require-model-pets set, but 0 approved model-pet packs were found." >&2
  exit 3
fi

if [[ "${DRY_RUN_CHECK_ONLY}" -eq 1 ]]; then
  write_report "checked" "false" "false" "false" "" ""
  echo "Gap check report written to ${REPORT_PATH}"
  echo "Gaps: ${GAPS[*]:-none}"
  exit 0
fi

# Step 1: Build or gather binaries
APP_OUT_BIN="${WORK_DIR}/bin/OrcaPetStage"
HELPER_OUT_BIN="${WORK_DIR}/bin/StageHelper"
mkdir -p "${WORK_DIR}/bin"

build_triple() {
  local triple="$1"
  local scratch="$2"
  echo "==> Building OrcaPetStage & StageHelper for ${triple}"
  (
    cd "${ROOT_DIR}/stage-app"
    swift build -c release --triple "${triple}" --scratch-path "${scratch}" --product OrcaPetStage
    swift build -c release --triple "${triple}" --scratch-path "${scratch}" --product StageHelper
  )
}

if [[ -n "${PREBUILT_UNIVERSAL_DIR}" ]]; then
  cp "${PREBUILT_UNIVERSAL_DIR}/OrcaPetStage" "${APP_OUT_BIN}"
  cp "${PREBUILT_UNIVERSAL_DIR}/StageHelper" "${HELPER_OUT_BIN}"
elif [[ -n "${PREBUILT_ARM64_DIR}" && -n "${PREBUILT_X86_64_DIR}" ]]; then
  [[ -n "${LIPO_BIN}" ]] || { echo "ERROR: lipo not found." >&2; exit 1; }
  "${LIPO_BIN}" -create "${PREBUILT_ARM64_DIR}/OrcaPetStage" "${PREBUILT_X86_64_DIR}/OrcaPetStage" -output "${APP_OUT_BIN}"
  "${LIPO_BIN}" -create "${PREBUILT_ARM64_DIR}/StageHelper" "${PREBUILT_X86_64_DIR}/StageHelper" -output "${HELPER_OUT_BIN}"
elif [[ "${ARCH}" == "universal" ]]; then
  [[ -n "${LIPO_BIN}" ]] || { echo "ERROR: lipo not found." >&2; exit 1; }
  ARM_SCRATCH="${WORK_DIR}/build-arm64"
  X64_SCRATCH="${WORK_DIR}/build-x86_64"
  build_triple "arm64-apple-macosx" "${ARM_SCRATCH}"
  build_triple "x86_64-apple-macosx" "${X64_SCRATCH}"
  ARM_BIN="$(cd "${ROOT_DIR}/stage-app" && swift build -c release --triple arm64-apple-macosx --scratch-path "${ARM_SCRATCH}" --show-bin-path)"
  X64_BIN="$(cd "${ROOT_DIR}/stage-app" && swift build -c release --triple x86_64-apple-macosx --scratch-path "${X64_SCRATCH}" --show-bin-path)"
  "${LIPO_BIN}" -create "${ARM_BIN}/OrcaPetStage" "${X64_BIN}/OrcaPetStage" -output "${APP_OUT_BIN}"
  "${LIPO_BIN}" -create "${ARM_BIN}/StageHelper" "${X64_BIN}/StageHelper" -output "${HELPER_OUT_BIN}"
elif [[ "${ARCH}" == "native" ]]; then
  NATIVE_SCRATCH="${WORK_DIR}/build-native"
  (
    cd "${ROOT_DIR}/stage-app"
    swift build -c release --scratch-path "${NATIVE_SCRATCH}" --product OrcaPetStage
    swift build -c release --scratch-path "${NATIVE_SCRATCH}" --product StageHelper
  )
  NAT_BIN="$(cd "${ROOT_DIR}/stage-app" && swift build -c release --scratch-path "${NATIVE_SCRATCH}" --show-bin-path)"
  cp "${NAT_BIN}/OrcaPetStage" "${APP_OUT_BIN}"
  cp "${NAT_BIN}/StageHelper" "${HELPER_OUT_BIN}"
else
  TARGET_TRIPLE="${ARCH}-apple-macosx"
  SINGLE_SCRATCH="${WORK_DIR}/build-${ARCH}"
  build_triple "${TARGET_TRIPLE}" "${SINGLE_SCRATCH}"
  SINGLE_BIN="$(cd "${ROOT_DIR}/stage-app" && swift build -c release --triple "${TARGET_TRIPLE}" --scratch-path "${SINGLE_SCRATCH}" --show-bin-path)"
  cp "${SINGLE_BIN}/OrcaPetStage" "${APP_OUT_BIN}"
  cp "${SINGLE_BIN}/StageHelper" "${HELPER_OUT_BIN}"
fi

chmod 755 "${APP_OUT_BIN}" "${HELPER_OUT_BIN}"

if [[ "${ARCH}" == "universal" && -n "${LIPO_BIN}" ]]; then
  for bin in "${APP_OUT_BIN}" "${HELPER_OUT_BIN}"; do
    ARCH_INFO="$("${LIPO_BIN}" -info "${bin}")"
    if [[ "${ARCH_INFO}" != *"arm64"* || "${ARCH_INFO}" != *"x86_64"* ]]; then
      write_report "failed_arch_verification" "false" "false" "false" "" ""
      echo "ERROR: Expected universal (arm64 + x86_64) binary at ${bin}, got: ${ARCH_INFO}" >&2
      exit 1
    fi
  done
fi

# Step 2: Assemble clean .app bundle
APP_BUNDLE="${OUTPUT_DIR}/${APP_BUNDLE_NAME}"
if [[ -e "${APP_BUNDLE}" || -L "${APP_BUNDLE}" ]]; then
  [[ ! -L "${APP_BUNDLE}" ]] || { echo "ERROR: Refusing symlinked app bundle target: ${APP_BUNDLE}" >&2; exit 1; }
  rm -rf "${APP_BUNDLE}"
fi
mkdir -p \
  "${APP_BUNDLE}/Contents/MacOS" \
  "${APP_BUNDLE}/Contents/Helpers" \
  "${APP_BUNDLE}/Contents/Resources/bin"

cp "${APP_OUT_BIN}" "${APP_BUNDLE}/Contents/MacOS/OrcaPetStage"
cp "${HELPER_OUT_BIN}" "${APP_BUNDLE}/Contents/Helpers/StageHelper"
cp "${SCRIPT_DIR}/notify-stage.sh" "${APP_BUNDLE}/Contents/Resources/bin/notify-stage.sh"
chmod 755 \
  "${APP_BUNDLE}/Contents/MacOS/OrcaPetStage" \
  "${APP_BUNDLE}/Contents/Helpers/StageHelper" \
  "${APP_BUNDLE}/Contents/Resources/bin/notify-stage.sh"

if [[ -d "${STAGE_MODEL_PETS_DIR}" && "${MODEL_PETS_COUNT}" -gt 0 ]]; then
  ditto "${STAGE_MODEL_PETS_DIR}" "${APP_BUNDLE}/Contents/Resources/model-pets"
fi

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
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
    <string>${VERSION}</string>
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
plutil -lint "${APP_BUNDLE}/Contents/Info.plist" >/dev/null

# Hygiene scan: reject stray junk, secrets, or local worktree paths inside the bundle
BAD_BUNDLE_ENTRIES="$(find "${APP_BUNDLE}" \( -name '.DS_Store' -o -name '__pycache__' -o -name '*.bak*' -o -name 'auth.token' -o -name 'config.json' -o -name 'state.json' -o -type l \) -print)"
if [[ -n "${BAD_BUNDLE_ENTRIES}" ]]; then
  write_report "failed_bundle_hygiene" "false" "false" "false" "" ""
  echo "ERROR: Forbidden entries detected in app bundle: ${BAD_BUNDLE_ENTRIES}" >&2
  exit 1
fi
if grep -rIl "orca/workspaces" "${APP_BUNDLE}" >/dev/null 2>&1; then
  write_report "failed_bundle_hygiene" "false" "false" "false" "" ""
  echo "ERROR: Temporary worktree path reference detected inside app bundle." >&2
  exit 1
fi

# Step 3: Inside-out signing (NEVER use --deep when signing)
[[ -n "${CODESIGN_BIN}" ]] || { echo "ERROR: codesign not found." >&2; exit 1; }
SIGN_ARGS=(--force --options runtime)
if [[ "${MODE}" == "release" ]]; then
  EFFECTIVE_IDENTITY="${SIGN_IDENTITY}"
  SIGN_ARGS+=(--timestamp)
else
  EFFECTIVE_IDENTITY="-"
fi
if [[ -n "${ENTITLEMENTS_PATH}" ]]; then
  SIGN_ARGS+=(--entitlements "${ENTITLEMENTS_PATH}")
fi

echo "==> Signing inside-out (${MODE} mode)"
# 1) Nested helper executable
"${CODESIGN_BIN}" "${SIGN_ARGS[@]}" --sign "${EFFECTIVE_IDENTITY}" "${APP_BUNDLE}/Contents/Helpers/StageHelper"
# 2) Main app executable
"${CODESIGN_BIN}" "${SIGN_ARGS[@]}" --sign "${EFFECTIVE_IDENTITY}" "${APP_BUNDLE}/Contents/MacOS/OrcaPetStage"
# 3) Outer app bundle
"${CODESIGN_BIN}" "${SIGN_ARGS[@]}" --sign "${EFFECTIVE_IDENTITY}" "${APP_BUNDLE}"

# Verify signatures strictly
"${CODESIGN_BIN}" --verify --strict --verbose=2 "${APP_BUNDLE}/Contents/Helpers/StageHelper"
"${CODESIGN_BIN}" --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

# Step 4: Notarize, staple, verify Gatekeeper (release mode only)
NOTARIZED="false"
STAPLED="false"
GATEKEEPER="false"
ARCHIVE_NAME=""
ARCHIVE_SHA=""

if [[ "${MODE}" == "release" ]]; then
  NOTARY_ZIP="${WORK_DIR}/OrcaPetStage-${VERSION}-notary.zip"
  ditto -c -k --keepParent "${APP_BUNDLE}" "${NOTARY_ZIP}"

  NOTARY_CMD=("${NOTARYTOOL_BIN}" submit "${NOTARY_ZIP}" --wait --output-format json)
  case "${NOTARY_AUTH_MODE}" in
    keychain_profile)
      NOTARY_CMD+=(--keychain-profile "${NOTARY_PROFILE}")
      ;;
    asc_api_key)
      NOTARY_CMD+=(--key "${ASC_KEY_PATH}" --key-id "${ASC_KEY_ID}" --issuer "${ASC_ISSUER_ID}")
      ;;
    apple_id_env)
      # Pass password via env-backed arg without printing command line
      NOTARY_CMD+=(--apple-id "${APPLE_ID}" --team-id "${APPLE_TEAM_ID}" --password "${APPLE_APP_SPECIFIC_PASSWORD}")
      ;;
  esac

  echo "==> Submitting to Apple Notary Service"
  NOTARY_ERR="${WORK_DIR}/notary.err"
  set +e
  NOTARY_JSON="$("${NOTARY_CMD[@]}" 2>"${NOTARY_ERR}")"
  NOTARY_RC=$?
  set -e
  if [[ "${NOTARY_RC}" -ne 0 ]]; then
    write_report "failed_notarization" "false" "false" "false" "" ""
    echo "ERROR: notarytool failed (rc=${NOTARY_RC})." >&2
    exit 1
  fi

  NOTARY_STATUS="$(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
    print(data.get("status", ""))
except Exception:
    print("")
' "${NOTARY_JSON}")"
  if [[ "${NOTARY_STATUS}" != "Accepted" ]]; then
    write_report "failed_notarization" "false" "false" "false" "" ""
    echo "ERROR: Notarization was not accepted (status=${NOTARY_STATUS:-unknown})." >&2
    exit 1
  fi
  NOTARIZED="true"

  echo "==> Stapling and verifying notarization ticket"
  if ! "${STAPLER_BIN}" staple "${APP_BUNDLE}"; then
    write_report "failed_staple" "${NOTARIZED}" "false" "false" "" ""
    echo "ERROR: stapler staple failed." >&2
    exit 1
  fi
  if ! "${STAPLER_BIN}" validate "${APP_BUNDLE}"; then
    write_report "failed_staple_validate" "${NOTARIZED}" "false" "false" "" ""
    echo "ERROR: stapler validate failed." >&2
    exit 1
  fi
  STAPLED="true"

  echo "==> Verifying Gatekeeper acceptance"
  if ! "${SPCTL_BIN}" --assess --type execute --verbose=4 "${APP_BUNDLE}"; then
    write_report "failed_gatekeeper" "${NOTARIZED}" "${STAPLED}" "false" "" ""
    echo "ERROR: Gatekeeper spctl verification failed." >&2
    exit 1
  fi
  GATEKEEPER="true"
fi

if [[ "${NO_ARCHIVE}" -eq 0 ]]; then
  if [[ "${MODE}" == "release" ]]; then
    ARCHIVE_NAME="AI-Pet-Stage-${VERSION}-macos-universal.zip"
  else
    ARCHIVE_NAME="AI-Pet-Stage-${VERSION}-macos-${ARCH}-dev-adhoc.zip"
  fi
  ARCHIVE_PATH="${OUTPUT_DIR}/${ARCHIVE_NAME}"
  rm -f "${ARCHIVE_PATH}" "${ARCHIVE_PATH}.sha256"
  ditto -c -k --keepParent "${APP_BUNDLE}" "${ARCHIVE_PATH}"
  ARCHIVE_SHA="$(shasum -a 256 "${ARCHIVE_PATH}" | awk '{print $1}')"
  printf '%s  %s\n' "${ARCHIVE_SHA}" "${ARCHIVE_NAME}" > "${ARCHIVE_PATH}.sha256"
fi

write_report "ok" "${NOTARIZED}" "${STAPLED}" "${GATEKEEPER}" "${ARCHIVE_NAME}" "${ARCHIVE_SHA}"

echo "Packaging complete: ${APP_BUNDLE}"
echo "  Display name: ${DISPLAY_NAME}"
echo "  Mode:         ${MODE} (arch=${ARCH}, model-pets=${MODEL_PETS_COUNT}, mocked=${MOCKED_TOOLS})"
echo "  Report:       ${REPORT_PATH}"
if [[ -n "${ARCHIVE_NAME}" ]]; then
  echo "  Archive:      ${OUTPUT_DIR}/${ARCHIVE_NAME}"
fi
if [[ "${#GAPS[@]}" -gt 0 ]]; then
  echo "  Gaps:         ${GAPS[*]}"
fi
