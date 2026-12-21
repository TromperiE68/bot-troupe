#!/usr/bin/env bash
set -euo pipefail

# Thin stateless wrapper around the co-located StageHelper binary.
# All event normalization, host metadata resolution, token checks, and
# loopback Bearer HTTP delivery live in StageHelper (no shell aggregation).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/StageHelper"

# Convenience wrapper: `notify-stage.sh --say '<persona line>' [--bot <id>] [--session <id>] ...`
# maps directly onto the built-in `StageHelper say` entry (bubble_source=agent_say).
if [[ $# -gt 0 && "$1" == "--say" ]]; then
  shift 1
  if [[ $# -lt 1 ]]; then
    echo "ERROR: --say requires a persona text argument" >&2
    exit 2
  fi
  SAY_TEXT="$1"
  shift 1
  if [[ -x "${HELPER}" && ! -d "${HELPER}" ]]; then
    exec "${HELPER}" say --text "${SAY_TEXT}" "$@"
  fi
  echo "ERROR: StageHelper binary not found alongside notify-stage.sh" >&2
  exit 1
fi

if [[ -x "${HELPER}" && ! -d "${HELPER}" ]]; then
  exec "${HELPER}" "$@"
fi

# Fallback when StageHelper is not yet installed alongside this wrapper:
# preserve per-tool fail-open stdout/exit contracts without blocking stdin.
HOOK_MODE=""
HOOK_EVENT=""
BEST_EFFORT=0
SHOW_HELP=0
END_OF_OPTIONS=0

while [[ $# -gt 0 ]]; do
  arg="$1"
  if [[ "${END_OF_OPTIONS}" -eq 0 && "${arg}" == "--" ]]; then
    END_OF_OPTIONS=1
    shift 1
    continue
  fi
  if [[ "${END_OF_OPTIONS}" -eq 0 ]]; then
    case "${arg}" in
      -h|--help)
        SHOW_HELP=1
        shift 1
        continue
        ;;
      --quiet|--best-effort)
        BEST_EFFORT=1
        shift 1
        continue
        ;;
      --antigravity-hook|--gemini-hook|--cursor-hook|--claude-hook|--codex-notify|--dsh-hook|--opencode-hook)
        HOOK_MODE="${arg}"
        BEST_EFFORT=1
        shift 1
        if [[ $# -ge 1 && "$1" != --* ]]; then
          HOOK_EVENT="$1"
          shift 1
        fi
        continue
        ;;
      --bot|--display-name|--source|--state|--activity|--tool|--tool-count|--host-app|--host-bundle|--cwd|--cwd-basename|--connection-id|--parent-session-id|--call-id|--event-id|--occurred-at-ms|--seq|--session-id|--turn-id|--async-ask-ts|--outcome|--summary|--line|--message|--bubble|--duration)
        shift 1
        if [[ $# -ge 1 ]]; then
          shift 1
        fi
        continue
        ;;
      --handoff)
        shift 1
        [[ $# -ge 1 ]] && shift 1
        [[ $# -ge 1 ]] && shift 1
        [[ $# -ge 1 && "$1" != --* ]] && shift 1
        [[ $# -ge 1 && "$1" != --* ]] && shift 1
        continue
        ;;
    esac
  fi
  shift 1
done

if [[ "${SHOW_HELP}" -eq 1 ]]; then
  cat <<'EOF'
Usage: notify-stage.sh <StageHelper arguments...>
ERROR: StageHelper binary is not installed alongside notify-stage.sh.
EOF
  exit 0
fi

case "${HOOK_MODE}" in
  --antigravity-hook|--gemini-hook)
    printf '{}\n'
    exit 0
    ;;
  --cursor-hook)
    norm_ev="$(printf '%s' "${HOOK_EVENT}" | tr '[:upper:]' '[:lower:]' | tr -d '_-')"
    if [[ "${norm_ev}" == "beforesubmitprompt" ]]; then
      printf '{"continue": true}\n'
    else
      printf '{}\n'
    fi
    exit 0
    ;;
  --claude-hook|--codex-notify|--dsh-hook|--opencode-hook)
    exit 0
    ;;
esac

if [[ "${BEST_EFFORT}" -eq 1 ]]; then
  exit 0
fi

echo "ERROR: StageHelper binary not found alongside notify-stage.sh" >&2
exit 1
