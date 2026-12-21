#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  bootstrap-project.sh <project-name> <source-dir> [options]

Options:
  --mode <tab|split|session>   How to open the new agy session in Rex (default: tab)
  --target-dir <path>          Destination repo directory (default: ~/dev/c/<project-name>)
  --prompt <text>              Initial interactive prompt for agy -i
  --dry-run                    Print planned actions without executing them
EOF
}

if [[ $# -lt 2 ]]; then
  usage >&2
  exit 1
fi

PROJECT_NAME="$1"
SOURCE_DIR="$2"
shift 2

MODE="tab"
TARGET_DIR="${HOME}/dev/c/${PROJECT_NAME}"
PROMPT="Read PLAN.md and naming.md and begin implementing Phase 1. Keep code and personal data strictly separated, and verify with type checks and tests."
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="$2"
      shift 2
      ;;
    --target-dir)
      TARGET_DIR="$2"
      shift 2
      ;;
    --prompt)
      PROMPT="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$MODE" in
  split|tab|session) ;;
  *)
    echo "Invalid --mode '$MODE'. Expected split, tab, or session." >&2
    exit 1
    ;;
esac

if [[ ! -f "${SOURCE_DIR}/PLAN.md" || ! -f "${SOURCE_DIR}/naming.md" ]]; then
  echo "Source dir '${SOURCE_DIR}' must contain both PLAN.md and naming.md." >&2
  exit 1
fi

run_step() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

# 1. Initialize target directory & git repo non-destructively
run_step mkdir -p "$TARGET_DIR"

if [[ ! -d "${TARGET_DIR}/.git" ]]; then
  run_step git -C "$TARGET_DIR" init
fi

for doc in PLAN.md naming.md; do
  if [[ -e "${TARGET_DIR}/${doc}" ]]; then
    echo "Refusing to overwrite existing ${TARGET_DIR}/${doc}." >&2
    exit 1
  fi
  run_step cp "${SOURCE_DIR}/${doc}" "${TARGET_DIR}/${doc}"
done

run_step git -C "$TARGET_DIR" add PLAN.md naming.md
run_step git -C "$TARGET_DIR" commit -m "init: add PLAN.md and naming.md from inception"

# 2. Launch interactive agy session in Rex inside the new repo
if ! command -v rex >/dev/null 2>&1; then
  echo "Rex CLI not found in PATH. Start agy manually:" >&2
  printf '  cd %q && agy -i %q\n' "$TARGET_DIR" "$PROMPT" >&2
  exit 0
fi

case "$MODE" in
  split)
    if [[ -n "${REX_BLOCK:-}" ]]; then
      run_step rex split -b "$REX_BLOCK" --split=right -c "$TARGET_DIR" --label "$PROJECT_NAME" --json -- agy -i "$PROMPT"
    else
      run_step rex window new "$PROJECT_NAME" -c "$TARGET_DIR" --json -- agy -i "$PROMPT"
    fi
    ;;
  tab)
    run_step rex window new "$PROJECT_NAME" -c "$TARGET_DIR" --json -- agy -i "$PROMPT"
    ;;
  session)
    run_step rex new "$PROJECT_NAME" -c "$TARGET_DIR" --window "$PROJECT_NAME" --json -- agy -i "$PROMPT"
    ;;
esac
