#!/usr/bin/env zsh
set -euo pipefail
setopt null_glob no_bg_nice extended_glob

SCRIPT_DIR="${0:A:h}"
ENV_FILE="${MEGA_ENV_FILE:-$SCRIPT_DIR/.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  source "$ENV_FILE"
  set +a
fi

# --- Configuration (set in .env or override via environment variables) ---
DL_DIR="${MEGA_DL_DIR:-$HOME/Downloads}"
VIDEOS_DIR="${MEGA_VIDEOS_DIR:-$HOME/Downloads/Videos}"
EXTRACT_SCRIPT="${MEGA_EXTRACT_SCRIPT:-$SCRIPT_DIR/MegaExtract.sh}"

WINPC_MAC="${WINPC_MAC:-}"
SMB_HOST="${WINPC_HOST:-}"
SMB_SHARE="${WINPC_SHARE:-Videos}"
SMB_USER="${WINPC_USER:-}"
MOUNT_POINT="/Volumes/$SMB_SHARE"
MIN_FREE_MB="${MIN_FREE_MB:-512}"
WOL_TIMEOUT_SEC="${WOL_TIMEOUT_SEC:-90}"

# --- CLI Options ---
CLOSE_TABS=1
SORT_SMALLEST=1
STOP_ON_QUOTA=1
MOVE_ONLY=0
NO_MOVE=0
NO_EXTRACT=0
DRY_RUN=0
RESET_PASSWORD=0
DEST_OVERRIDE=""
EXPLICIT_URLS=()

usage() {
  cat <<'EOF'
Usage: MegaDownload.sh [options] [mega-url ...]

Extracts mega.nz file URLs from open Chrome tabs (sorted smallest-first by
default to maximize files completed within MEGA's 5h quota), downloads them
sequentially with mega-get, stops immediately on quota exceeded (printing when
to re-run) while still extracting and moving everything already downloaded,
stops MEGAcmd via mega-quit, runs MegaExtract.sh on archives, wakes the target
PC via Wake-on-LAN, mounts the SMB share using macOS Login Keychain, and moves
media files that fit into Shows/, Movies/, or the share root.

Options:
  --tab-order        Keep Chrome tab order instead of sorting smallest-first
  --wait-quota       Wait out MEGA's 5h quota instead of stopping on quota hit
  --keep-tabs        Do not close Chrome tabs after successful downloads
  --move-only        Skip Chrome/mega-get/extract; only wake, mount, and move
  --no-move          Download and extract locally without waking/moving
  --no-extract       Skip running MegaExtract.sh
  --dest <path>      Override destination directory on share (disables heuristics)
  --reset-password   Re-prompt and update SMB password in macOS Login Keychain
  --dry-run          Preview tabs, files, destinations, and space check only
  -h, --help         Show this help
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --tab-order)      SORT_SMALLEST=0 ;;
    --wait-quota)     STOP_ON_QUOTA=0 ;;
    --keep-tabs)      CLOSE_TABS=0 ;;
    --move-only)      MOVE_ONLY=1 ;;
    --no-move)        NO_MOVE=1 ;;
    --no-extract)     NO_EXTRACT=1 ;;
    --reset-password) RESET_PASSWORD=1 ;;
    --dry-run)        DRY_RUN=1 ;;
    --dest)
      shift
      [[ $# -gt 0 ]] || { echo "Missing value for --dest" >&2; exit 2; }
      DEST_OVERRIDE="$1"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    https://mega.nz/*|http://mega.nz/*)
      EXPLICIT_URLS+=("$1")
      ;;
    *)
      echo "Unknown option or invalid URL: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

# --- State & Cleanup ---
MEGA_STARTED=0
QUOTA_HIT=0
QUOTA_RESUME_AT=""
QUOTA_REMAINING=0

section() {
  printf "\n=== %s ===\n" "$1"
}

cleanup_mega() {
  if (( MEGA_STARTED )); then
    echo "Stopping MEGAcmd server..."
    mega-quit >/dev/null 2>&1 || true
    MEGA_STARTED=0
  fi
}
trap cleanup_mega EXIT
trap 'cleanup_mega; exit 130' INT TERM

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Missing required command: $cmd" >&2
    exit 1
  }
}

human_kb() {
  awk -v kb="$1" 'BEGIN {
    if (kb >= 1048576) printf "%.2f GB", kb / 1048576
    else if (kb >= 1024) printf "%.1f MB", kb / 1024
    else printf "%d KB", kb
  }'
}

parse_quota_resume_time() {
  local log="$1"
  local flat="$(tr '\r\n' '  ' < "$log")"
  local num="" unit=""
  if [[ "$flat" =~ 'wait for ([0-9]+)[[:space:]]+(hour|hours|minute|minutes)' ]]; then
    num="${match[1]}"
    unit="${match[2]}"
  fi
  if [[ "$unit" == hour* ]]; then
    /bin/date -v+"${num}"H '+%H:%M (%a %Y-%m-%d)'
  elif [[ "$unit" == minute* ]]; then
    /bin/date -v+"${num}"M '+%H:%M (%a %Y-%m-%d)'
  else
    /bin/date -v+5H '+%H:%M (%a %Y-%m-%d)'
  fi
}

# Runs mega-get inside a PTY (script -q -F) so live progress renders normally
# while monitoring for "Transfer quota exceeded". Returns 75 on quota hit.
run_mega_get() {
  local url="$1"
  local dest="$2"

  if (( ! STOP_ON_QUOTA )); then
    mega-get "$url" "$dest"
    return $?
  fi

  local log_file
  log_file="$(mktemp /tmp/mega-get.XXXXXX)"
  local script_pid=""

  script -q -F "$log_file" mega-get "$url" "$dest" &
  script_pid=$!

  while kill -0 "$script_pid" 2>/dev/null; do
    if grep -qi 'Transfer quota exceeded' "$log_file" 2>/dev/null; then
      sleep 1
      QUOTA_HIT=1
      QUOTA_RESUME_AT="$(parse_quota_resume_time "$log_file")"
      pkill -TERM -P "$script_pid" 2>/dev/null || true
      kill -TERM "$script_pid" 2>/dev/null || true
      sleep 0.5
      pkill -KILL -P "$script_pid" 2>/dev/null || true
      kill -KILL "$script_pid" 2>/dev/null || true
      wait "$script_pid" 2>/dev/null || true
      rm -f "$log_file"
      return 75
    fi
    sleep 1
  done

  local rc=0
  wait "$script_pid" || rc=$?
  if (( rc == 17 )) || grep -qi 'Transfer quota exceeded' "$log_file" 2>/dev/null; then
    QUOTA_HIT=1
    QUOTA_RESUME_AT="$(parse_quota_resume_time "$log_file")"
    rm -f "$log_file"
    return 75
  fi
  rm -f "$log_file"
  return "$rc"
}

# Resume any persisted MEGAcmd transfers (e.g. partial downloads saved across a quota wait).
typeset -A RESUMED_FILES=()

resume_pending_transfers() {
  local out rows
  out="$(mega-transfers --path-display-size=1000 --col-separator='|' 2>/dev/null || true)"
  rows="$(print -r -- "$out" | awk -F'|' 'NR > 1 && NF >= 4 { print }')"
  [[ -n "$rows" ]] || return 0

  MEGA_STARTED=1
  echo "Found persisted MEGAcmd transfer(s); resuming..."
  mega-transfers -r -a >/dev/null 2>&1 || true

  typeset -a tracked_paths=()
  local dest progress state
  while IFS='|' read -r _ _ _ dest progress state; do
    dest="${dest##[[:space:]]##}"
    dest="${dest%%[[:space:]]##}"
    [[ -n "$dest" ]] && tracked_paths+=("$dest")
  done <<< "$rows"

  local prev_sig="" stale_sec=0
  while true; do
    out="$(mega-transfers --path-display-size=1000 --col-separator='|' 2>/dev/null || true)"
    rows="$(print -r -- "$out" | awk -F'|' 'NR > 1 && NF >= 4 { print }')"
    if [[ -z "$rows" ]]; then
      echo ""
      echo "Resumed transfer(s) finished."
      break
    fi

    local all_retrying=1 sig=""
    while IFS='|' read -r _ _ _ dest progress state; do
      dest="${dest##[[:space:]]##}"
      dest="${dest%%[[:space:]]##}"
      progress="${progress##[[:space:]]##}"
      progress="${progress%%[[:space:]]##}"
      state="${state##[[:space:]]##}"
      state="${state%%[[:space:]]##}"
      sig+="${dest}:${progress}:${state};"
      [[ "${state:u}" == "RETRYING" ]] || all_retrying=0
      printf "\r  [resume] %s | %s (%s)   " "${dest:t}" "$progress" "$state"
    done <<< "$rows"

    if (( STOP_ON_QUOTA )) && (( all_retrying )) && [[ "$sig" == "$prev_sig" ]]; then
      (( stale_sec += 2 ))
      if (( stale_sec >= 20 )); then
        echo ""
        QUOTA_HIT=1
        QUOTA_RESUME_AT="$(/bin/date -v+5H '+%H:%M (%a %Y-%m-%d)')"
        echo "Resumed transfer(s) still waiting on MEGA quota (RETRYING); keeping queued for next run."
        return 75
      fi
    else
      stale_sec=0
      prev_sig="$sig"
    fi

    sleep 2
  done

  local p
  for p in "${tracked_paths[@]}"; do
    [[ -f "$p" ]] && RESUMED_FILES[${p:t}]=1
  done
  return 0
}

is_mounted() {
  mount | grep -qE " on ${MOUNT_POINT} \(smbfs,"
}

ensure_keychain_password() {
  local force="${1:-0}"
  [[ -n "$SMB_USER" ]] || return 0
  if (( ! force )) && security find-internet-password -s "$SMB_HOST" -a "$SMB_USER" -r "smb " >/dev/null 2>&1; then
    return 0
  fi

  echo "Enter SMB password for ${SMB_USER}@${SMB_HOST} (saved to macOS Login Keychain):"
  security add-internet-password \
    -U \
    -a "$SMB_USER" \
    -s "$SMB_HOST" \
    -r "smb " \
    -D "Network Password" \
    -T /System/Library/CoreServices/NetAuthAgent.app/Contents/MacOS/NetAuthSysAgent \
    -T /sbin/mount_smbfs \
    -w
}

wake_winpc() {
  if nc -z -G 2 "$SMB_HOST" 445 >/dev/null 2>&1; then
    echo "$SMB_HOST is already awake."
    return 0
  fi

  if [[ -z "$WINPC_MAC" ]]; then
    echo "$SMB_HOST is unreachable and WINPC_MAC is not configured in $ENV_FILE." >&2
    return 1
  fi

  require_cmd wakeonlan
  printf "Waking %s (%s)... " "$SMB_HOST" "$WINPC_MAC"
  wakeonlan "$WINPC_MAC" >/dev/null
  sleep 2
  wakeonlan "$WINPC_MAC" >/dev/null

  local elapsed=0
  while (( elapsed < WOL_TIMEOUT_SEC )); do
    if nc -z -G 2 "$SMB_HOST" 445 >/dev/null 2>&1; then
      echo "reachable (${elapsed}s)."
      return 0
    fi
    sleep 2
    (( elapsed += 2 ))
  done

  echo "timed out after ${WOL_TIMEOUT_SEC}s." >&2
  return 1
}

mount_videos_share() {
  if is_mounted; then
    echo "$MOUNT_POINT is already mounted."
    return 0
  fi

  ensure_keychain_password "$RESET_PASSWORD"

  printf "Mounting smb://%s/%s -> %s... " "$SMB_HOST" "$SMB_SHARE" "$MOUNT_POINT"
  if ! osascript -e "mount volume \"smb://${SMB_HOST}/${SMB_SHARE}\"" >/dev/null; then
    echo "failed." >&2
    echo "If the SMB password changed, re-run with --reset-password." >&2
    return 1
  fi

  for _ in {1..15}; do
    if is_mounted; then
      echo "mounted."
      return 0
    fi
    sleep 1
  done

  echo "timed out." >&2
  return 1
}

# Route into Shows/, Movies/, or root share based on filename & size heuristics.
classify_dest() {
  local item="$1"
  local size_kb="$2"
  local name="${item:t}"

  if [[ -n "$DEST_OVERRIDE" ]]; then
    print -r -- "$DEST_OVERRIDE"
    return 0
  fi

  # 1. TV Shows: S01E02, S01E01E02, 1x05, Season 1, S02, Episode 3, Ep04
  if print -r -- "$name" | grep -qiE '(^|[._ (-])(S[0-9]{1,2}E[0-9]{1,3}([._ -]?E[0-9]{1,3})?|[0-9]{1,2}x[0-9]{2}|Season[._ -]?[0-9]{1,2}|S[0-9]{2}|(Episode|Ep)[._ -]?[0-9]{1,3})([._ )-]|$)'; then
    if [[ -d "$MOUNT_POINT/Shows" ]] || (( DRY_RUN )); then
      print -r -- "$MOUNT_POINT/Shows"
      return 0
    fi
  fi

  # 2. Movies: 4-digit year (19xx/20xx) + (quality/release tag with >=300 MB, OR >=700 MB)
  if print -r -- "$name" | grep -qE '(^|[._ (-])(19|20)[0-9]{2}([._ )-]|$)'; then
    if (( size_kb >= 716800 )) || ( (( size_kb >= 307200 )) && print -r -- "$name" | grep -qiE '(^|[._ -])(720p|1080p|2160p|4K|WEB[-.]?DL|WEBRip|BluRay|BDRip|BRRip|HDRip|DVDRip|REMUX|x264|x265|H\.?264|H\.?265|HEVC|YIFY|RARBG|NeoNoir)([._ -]|$)' ); then
      if [[ -d "$MOUNT_POINT/Movies" ]] || (( DRY_RUN )); then
        print -r -- "$MOUNT_POINT/Movies"
        return 0
      fi
    fi
  fi

  # 3. Fallback: root share folder
  print -r -- "$MOUNT_POINT"
}

is_excluded_video_entry() {
  local name="$1"
  case "${name:l}" in
    .*|mega*.sh|*.jar|*.rar|*.7z|*.part|*.mega) return 0 ;;
    *) return 1 ;;
  esac
}

# --- Step 0: Standalone password reset ---
if (( RESET_PASSWORD )) && (( DRY_RUN )); then
  [[ -n "$SMB_HOST" ]] || { echo "WINPC_HOST is not set. Configure $ENV_FILE first." >&2; exit 1; }
  ensure_keychain_password 1
  exit 0
fi

# --- Step 1 & 2: Collect MEGA URLs and download with mega-get ---
if (( ! MOVE_ONLY )); then
  typeset -a TAB_IDS=()
  typeset -a TAB_TITLES=()
  typeset -a TAB_URLS=()

  if (( ${#EXPLICIT_URLS[@]} > 0 )); then
    for u in "${EXPLICIT_URLS[@]}"; do
      TAB_IDS+=("")
      TAB_TITLES+=("$u")
      TAB_URLS+=("$u")
    done
  else
    require_cmd chrome-cli
    require_cmd jq

    jq_filter='
      def parse_size:
        (capture("^(?:[^·]*·[ \u00a0]*)?(?<num>[0-9]+(?:\\.[0-9]+)?)[ \u00a0]*(?<unit>TB|GB|MB|KB|B)(?:[ \u00a0]|-|$)"; "i")?
          | (.num | tonumber) * ({b:1, kb:1024, mb:1048576, gb:1073741824, tb:1099511627776}[.unit | ascii_downcase]))
        // 1e18;

      .tabs
      | map(select(.url | test("^https?://mega\\.nz/(file/|#!)")))
      | reduce .[] as $t ({seen: {}, out: []};
          if .seen[$t.url] then .
          else .seen[$t.url] = true | .out += [$t]
          end
        )
      | .out
      | to_entries
      | map(.value + { _idx: .key, _size: (.value.title | parse_size) })
      | (if $sort_smallest == 1 then sort_by([._size, ._idx]) else . end)
      | .[]
      | [.id, .title, .url] | @tsv
    '

    while IFS=$'\t' read -r tid title url; do
      [[ -n "$url" ]] || continue
      TAB_IDS+=("$tid")
      TAB_TITLES+=("$title")
      TAB_URLS+=("$url")
    done < <(
      OUTPUT_FORMAT=json chrome-cli list tabs | jq -r --argjson sort_smallest "$SORT_SMALLEST" "$jq_filter"
    )
  fi

  partial_files=("$VIDEOS_DIR"/.getxfer.*.mega(N))

  if (( ${#TAB_URLS[@]} == 0 )) && (( ${#partial_files[@]} == 0 )); then
    echo "No mega.nz file URLs found."
  else
    section "MEGA Downloads"
    if (( ${#TAB_URLS[@]} > 0 )); then
      order_label="tab order"
      (( SORT_SMALLEST )) && (( ${#EXPLICIT_URLS[@]} == 0 )) && order_label="smallest first"
      echo "Found ${#TAB_URLS[@]} mega.nz file link(s) ($order_label):"
      for (( i = 1; i <= ${#TAB_URLS[@]}; i++ )); do
        printf "  %2d. %s\n" "$i" "${TAB_TITLES[$i]}"
        if (( DRY_RUN )) || [[ "${TAB_TITLES[$i]}" == "Download - MEGA" ]]; then
          printf "      %s\n" "${TAB_URLS[$i]}"
        fi
      done
    fi

    if (( ! DRY_RUN )); then
      require_cmd mega-get
      require_cmd mega-quit
      require_cmd mega-transfers
      mkdir -p "$VIDEOS_DIR"

      local_ok=0
      local_fail=0
      MEGA_STARTED=1

      resume_rc=0
      resume_pending_transfers || resume_rc=$?
      if (( ${#RESUMED_FILES[@]} > 0 )); then
        (( local_ok += ${#RESUMED_FILES[@]} ))
      fi

      if (( resume_rc == 75 )); then
        QUOTA_REMAINING=${#TAB_URLS[@]}
      else
        for (( i = 1; i <= ${#TAB_URLS[@]}; i++ )); do
          url="${TAB_URLS[$i]}"
          tid="${TAB_IDS[$i]}"
          title="${TAB_TITLES[$i]}"

          # Skip tabs whose file just completed via resumed MEGAcmd transfer
          already_resumed=0
          for rname in "${(@k)RESUMED_FILES}"; do
            if [[ "$title" == *"$rname"* ]]; then
              already_resumed=1
              break
            fi
          done
          if (( already_resumed )); then
            echo ""
            echo "[$i/${#TAB_URLS[@]}] Already completed via resume: $title"
            if (( CLOSE_TABS )) && [[ -n "$tid" ]]; then
              chrome-cli close -t "$tid" >/dev/null 2>&1 || true
            fi
            continue
          fi

          echo ""
          echo "[$i/${#TAB_URLS[@]}] Downloading: $title"
          rc=0
          run_mega_get "$url" "$VIDEOS_DIR" || rc=$?
          if (( rc == 0 )); then
            (( ++local_ok ))
            if (( CLOSE_TABS )) && [[ -n "$tid" ]]; then
              chrome-cli close -t "$tid" >/dev/null 2>&1 || true
            fi
          elif (( rc == 75 )); then
            QUOTA_REMAINING=$(( ${#TAB_URLS[@]} - i + 1 ))
            echo ""
            echo "Quota exceeded — stopping downloads ($QUOTA_REMAINING file(s) remaining; tabs kept open)."
            echo "Quota should lift around: $QUOTA_RESUME_AT"
            break
          else
            echo "  Download failed (exit $rc): $url" >&2
            (( ++local_fail ))
          fi
        done
      fi

      echo ""
      cleanup_mega
      echo "Downloads: $local_ok succeeded, $local_fail failed${QUOTA_REMAINING:+, $QUOTA_REMAINING deferred (quota)}."
    fi
  fi

  # --- Step 3: Extract archives with MegaExtract.sh ---
  archives=("$DL_DIR"/*.(rar|7z)(N) "$VIDEOS_DIR"/*.(rar|7z)(N))
  if (( ! NO_EXTRACT )) && (( ${#archives[@]} > 0 )); then
    section "Extract Archives"
    if (( DRY_RUN )); then
      echo "[dry-run] Would run $EXTRACT_SCRIPT on ${#archives[@]} archive(s)."
    elif [[ -x "$EXTRACT_SCRIPT" ]]; then
      echo "Running $EXTRACT_SCRIPT on ${#archives[@]} archive(s)..."
      if [[ -d "$VIDEOS_DIR/.MegaExtract" ]]; then
        echo "$VIDEOS_DIR/.MegaExtract already exists; skipping extraction." >&2
        exit 1
      fi
      "$EXTRACT_SCRIPT"
    else
      echo "Warning: $EXTRACT_SCRIPT not executable; skipping extraction." >&2
    fi
  fi
fi

# --- Step 4 & 5: Wake PC, mount share, check space, move files ---
if (( ! NO_MOVE )); then
  typeset -a CANDIDATES=()
  for entry in "$VIDEOS_DIR"/*(N); do
    is_excluded_video_entry "${entry:t}" && continue
    CANDIDATES+=("$entry")
  done

  if (( ${#CANDIDATES[@]} == 0 )); then
    echo ""
    echo "No media files in $VIDEOS_DIR to move."
  else
    if [[ -z "$SMB_HOST" ]]; then
      echo "WINPC_HOST is not set. Copy $SCRIPT_DIR/.env.example to $SCRIPT_DIR/.env and configure it." >&2
      exit 1
    fi

    section "Move to $SMB_HOST ($MOUNT_POINT)"

    total_kb=0
    typeset -a CANDIDATE_KBS=()
    for item in "${CANDIDATES[@]}"; do
      ikb="$(du -sk "$item" | awk '{print $1}')"
      CANDIDATE_KBS+=("$ikb")
      (( total_kb += ikb ))
    done

    if (( DRY_RUN )); then
      if is_mounted; then
        avail_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
        echo "Free space before move: $(human_kb "$avail_kb") (reserve: ${MIN_FREE_MB} MB)"
      else
        echo "[dry-run] $MOUNT_POINT not mounted (would wake $SMB_HOST and mount via Keychain)."
      fi
      echo "Queued to move: ${#CANDIDATES[@]} item(s) ($(human_kb "$total_kb") total)"
      echo ""
      for (( i = 1; i <= ${#CANDIDATES[@]}; i++ )); do
        item="${CANDIDATES[$i]}"
        item_kb="${CANDIDATE_KBS[$i]}"
        dest="$(classify_dest "$item" "$item_kb")"
        printf "  - %-60s %10s -> %s\n" "${item:t}" "$(human_kb "$item_kb")" "$dest"
      done
    else
      if ! is_mounted; then
        wake_winpc
        mount_videos_share
      fi

      RSYNC_BIN="$(command -v rsync)"
      if "$RSYNC_BIN" --help 2>&1 | grep -q -- '--info='; then
        RSYNC_PROGRESS_FLAG="--info=progress2"
      else
        RSYNC_PROGRESS_FLAG="--progress"
      fi

      avail_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
      echo ""
      echo "Free space before move: $(human_kb "$avail_kb") (reserve: ${MIN_FREE_MB} MB)"
      echo "Queued to move: ${#CANDIDATES[@]} item(s) ($(human_kb "$total_kb") total)"

      reserve_kb=$(( MIN_FREE_MB * 1024 ))
      moved=0
      skipped=0

      for (( i = 1; i <= ${#CANDIDATES[@]}; i++ )); do
        item="${CANDIDATES[$i]}"
        item_kb="${CANDIDATE_KBS[$i]}"
        avail_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
        dest="$(classify_dest "$item" "$item_kb")"
        rel_dest="${dest#$MOUNT_POINT}"
        rel_dest="${rel_dest#/}"
        [[ -n "$rel_dest" ]] && rel_dest="$rel_dest/" || rel_dest="(root)"

        echo ""
        if (( avail_kb - item_kb < reserve_kb )); then
          echo "[$i/${#CANDIDATES[@]}] SKIP (not enough space): ${item:t} ($(human_kb "$item_kb") needed, $(human_kb "$avail_kb") free)"
          (( ++skipped ))
          continue
        fi

        echo "[$i/${#CANDIDATES[@]}] ${item:t} ($(human_kb "$item_kb")) -> $rel_dest"
        if "$RSYNC_BIN" -ah "$RSYNC_PROGRESS_FLAG" --partial --remove-source-files "$item" "$dest/"; then
          if [[ -d "$item" ]]; then
            find "$item" -depth -type d -empty -delete 2>/dev/null || true
          fi
          (( ++moved ))
        else
          echo "  Failed to move ${item:t}; kept locally." >&2
          (( ++skipped ))
        fi
      done

      echo ""
      echo "Move complete: $moved moved, $skipped skipped."
      if is_mounted; then
        final_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
        echo "Free space after move:  $(human_kb "$final_kb")"
      fi
    fi
  fi
fi

# --- Final Quota Reminder ---
if (( QUOTA_HIT )); then
  section "Quota Reminder"
  echo "$QUOTA_REMAINING mega.nz tab(s) still open in Chrome."
  echo "Quota should lift around: $QUOTA_RESUME_AT"
  echo "Re-run: ${0:t}"
fi
