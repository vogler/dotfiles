#!/usr/bin/env zsh

SCRIPT_DIR="${0:A:h}"
ENV_FILE="${MEGA_ENV_FILE:-$SCRIPT_DIR/.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  source "$ENV_FILE"
  set +a
fi

# pattern of files to keep
KEEP="${MEGA_EXTRACT_KEEP:-mkv|mp4}"
DL_DIR="${MEGA_DL_DIR:-$HOME/Downloads}"
DST="${MEGA_VIDEOS_DIR:-$HOME/Downloads/Videos}"
TMP="$DST/.MegaExtract"

if [ -d "$TMP" ]; then
  echo "$TMP still exists... Exit."
  exit 1
fi
mkdir -p "$TMP"
cleanup() { rmdir "$TMP" 2>/dev/null || true }
trap cleanup EXIT

for f in "$DL_DIR"/*.(rar|7z)(N) "$DST"/*.(rar|7z)(N); do
  echo "$f"
  if lsar "$f" | grep -qE "\.($KEEP)$"; then
    echo "  Extracting..."
    7z x -o"$TMP" -y "$f" >> /tmp/MegaExtract.log
    trash "$f"
  else
    echo "  Nothing found..."
  fi
done

extracted=("$TMP"/*(N))
if (( ${#extracted[@]} > 0 )); then
  eza -l "$TMP"
  mv "${extracted[@]}" "$DST"
fi

junk=("$DST"/*.url(N))
if [[ -n "${EXTRACT_JUNK_GLOBS:-}" ]]; then
  for pat in ${=EXTRACT_JUNK_GLOBS}; do
    junk+=("$DST"/${~pat}(N))
  done
fi
(( ${#junk[@]} > 0 )) && trash "${junk[@]}" || true
