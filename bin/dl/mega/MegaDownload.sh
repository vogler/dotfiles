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
QUEUE_FILE="${MEGA_QUEUE_FILE:-$VIDEOS_DIR/.mega_queue.tsv}"
MEGA_SERVER_LOG="${MEGA_SERVER_LOG:-$HOME/.megaCmd/megacmdserver.log}"

WINPC_MAC="${WINPC_MAC:-}"
SMB_HOST="${WINPC_HOST:-}"
SMB_SHARE="${WINPC_SHARE:-Videos}"
SMB_USER="${WINPC_USER:-}"
MOUNT_POINT="/Volumes/$SMB_SHARE"
MIN_FREE_MB="${MIN_FREE_MB:-512}"
WOL_TIMEOUT_SEC="${WOL_TIMEOUT_SEC:-90}"
DEFAULT_QUOTA_WAIT_SEC="${MEGA_DEFAULT_QUOTA_WAIT_SEC:-18000}"
QUOTA_POLL_SEC="${MEGA_QUOTA_POLL_SEC:-30}"

# --- CLI Options ---
CLOSE_TABS=1
SORT_SMALLEST=1
WAIT_ON_QUOTA=1
KEEP_AWAKE=0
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
default to maximize files completed within MEGA's 5h quota), queues them as
MEGAcmd transfers so Chrome tabs can be closed right away, monitors live
download progress, extracts completed archives with MegaExtract.sh, wakes the
target PC via Wake-on-LAN, mounts the SMB share using macOS Login Keychain,
and moves media files that fit into Shows/, Movies/, or the share root.

If MEGA's transfer quota is hit, the script shows exact progress for every
remaining transfer, extracts and moves everything downloaded so far, then
waits for the quota timeout to lift and runs another iteration until all
queued transfers finish. By default macOS is allowed to sleep normally and
the script resumes automatically on wake; pass --keep-awake to prevent idle
system sleep (display still turns off).

Options:
  --tab-order        Keep Chrome tab order instead of sorting smallest-first
  --no-wait          Exit after extract/move on quota hit instead of waiting
  --wait-quota       Wait out MEGA's quota and continue iterating (default)
  --keep-awake       Prevent macOS idle sleep via caffeinate -i (display sleeps)
  --keep-tabs        Do not close Chrome tabs after queueing transfers
  --move-only        Skip Chrome/MEGAcmd/extract; only wake, mount, and move
  --no-move          Download and extract locally without waking/moving
  --no-extract       Skip running MegaExtract.sh
  --dest <path>      Override destination directory on share (disables heuristics)
  --reset-password   Re-prompt and update SMB password in macOS Login Keychain
  --dry-run          Preview tabs, queued items, destinations, and space check
  -h, --help         Show this help
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --tab-order)      SORT_SMALLEST=0 ;;
    --no-wait)        WAIT_ON_QUOTA=0 ;;
    --wait-quota)     WAIT_ON_QUOTA=1 ;;
    --keep-awake)     KEEP_AWAKE=1 ;;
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
CAFFEINATE_PID=""
QUOTA_HIT=0
QUOTA_WAIT_SEC="$DEFAULT_QUOTA_WAIT_SEC"
QUOTA_TARGET_EPOCH=0
QUOTA_RESUME_AT=""
QUOTA_REMAINING=0
QUOTA_SNAPSHOT=""
ITER_OK=0
ITER_FAIL=0
TOTAL_OK=0
TOTAL_FAIL=0

section() {
  printf "\n=== %s ===\n" "$1"
}

stop_caffeinate() {
  if [[ -n "$CAFFEINATE_PID" ]]; then
    kill "$CAFFEINATE_PID" >/dev/null 2>&1 || true
    CAFFEINATE_PID=""
  fi
}

cleanup_mega() {
  if (( MEGA_STARTED )); then
    echo "Stopping MEGAcmd server..."
    mega-quit >/dev/null 2>&1 || true
    MEGA_STARTED=0
  fi
}

cleanup_all() {
  stop_caffeinate
  cleanup_mega
}
trap cleanup_all EXIT
trap 'echo ""; cleanup_all; exit 130' INT TERM

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Missing required command: $cmd" >&2
    exit 1
  }
}

human_kb() {
  LC_ALL=C awk -v kb="$1" 'BEGIN {
    if (kb >= 1048576) printf "%.2f GB", kb / 1048576
    else if (kb >= 1024) printf "%.1f MB", kb / 1024
    else printf "%d KB", kb
  }'
}

format_hms() {
  local sec="$1"
  (( sec < 0 )) && sec=0
  printf "%02d:%02d:%02d" $(( sec / 3600 )) $(( (sec % 3600) / 60 )) $(( sec % 60 ))
}

term_cols() {
  local cols="${COLUMNS:-}"
  if [[ -z "$cols" || ! "$cols" =~ '^[0-9]+$' ]]; then
    cols="$(tput cols 2>/dev/null || echo 80)"
  fi
  (( cols < 40 )) && cols=40
  print -r -- "$cols"
}

truncate_text() {
  local text="$1"
  local max_len="$2"
  if (( max_len <= 3 )); then
    print -r -- "${text[1,$max_len]}"
    return 0
  fi
  if (( ${#text} > max_len )); then
    print -r -- "${text[1,$(( max_len - 3 ))]}..."
  else
    print -r -- "$text"
  fi
}

render_progress_bar() {
  local progress="$1"
  local width="${2:-22}"
  local pct=""
  if [[ "$progress" =~ '([0-9]+(\.[0-9]+)?)%' ]]; then
    pct="${match[1]}"
  else
    return 1
  fi
  LC_ALL=C awk -v pct="$pct" -v w="$width" 'BEGIN {
    if (pct < 0) pct = 0
    if (pct > 100) pct = 100
    filled = int((pct * w / 100) + 0.5)
    if (filled > w) filled = w
    printf "["
    for (i = 0; i < filled; i++) printf "#"
    for (i = filled; i < w; i++) printf "."
    printf "]"
  }'
}

print_live_line() {
  local line="$1"
  local cols
  cols="$(term_cols)"
  local max_len=$(( cols - 1 ))
  line="$(truncate_text "$line" "$max_len")"
  printf "\r\033[K%s" "$line"
}

clear_live_line() {
  printf "\r\033[K"
}

# --- Queue Backup File (.mega_queue.tsv: url<TAB>filename<TAB>title) ---
# Keeps a local backup of queued URLs so Chrome tabs can be closed immediately
# without risking lost links if MEGAcmd drops queued items across restarts.

extract_title_filename() {
  local title="$1"
  [[ -z "$title" || "$title" == "Download - MEGA" ]] && return 0
  local cleaned="$title"
  cleaned="${cleaned% - MEGA}"
  if [[ "$cleaned" =~ '^[0-9]+(\.[0-9]+)?[[:space:]]*(TB|GB|MB|KB|B)[[:space:]]*-[[:space:]]*(.+)$' ]]; then
    print -r -- "${match[3]}"
  else
    print -r -- "$cleaned"
  fi
}

queue_file_upsert() {
  local url="$1"
  local fname="${2:-}"
  local title="${3:-}"
  fname="${fname//$'\t'/ }"
  title="${title//$'\t'/ }"
  [[ -n "$fname" ]] || fname="-"
  [[ -n "$title" ]] || title="$url"
  mkdir -p "${QUEUE_FILE:h}"
  local tmp
  tmp="$(mktemp "${QUEUE_FILE}.XXXXXX")"
  local updated=0
  if [[ -f "$QUEUE_FILE" ]]; then
    local q_url q_fname q_title
    while IFS=$'\t' read -r q_url q_fname q_title; do
      [[ -n "$q_url" ]] || continue
      if [[ "$q_url" == "$url" ]]; then
        [[ "$fname" != "-" ]] && q_fname="$fname"
        [[ -n "$title" ]] && q_title="$title"
        updated=1
      fi
      [[ -n "$q_fname" ]] || q_fname="-"
      [[ -n "$q_title" ]] || q_title="$q_url"
      printf "%s\t%s\t%s\n" "$q_url" "$q_fname" "$q_title" >> "$tmp"
    done < "$QUEUE_FILE"
  fi
  if (( ! updated )); then
    printf "%s\t%s\t%s\n" "$url" "$fname" "$title" >> "$tmp"
  fi
  mv "$tmp" "$QUEUE_FILE"
}

queue_file_remove_by_name() {
  local target_name="$1"
  [[ -f "$QUEUE_FILE" && -n "$target_name" ]] || return 0
  local tmp
  tmp="$(mktemp "${QUEUE_FILE}.XXXXXX")"
  local kept=0 q_url q_fname q_title eff_fname
  while IFS=$'\t' read -r q_url q_fname q_title; do
    [[ -n "$q_url" ]] || continue
    eff_fname="$q_fname"
    [[ "$eff_fname" == "-" ]] && eff_fname=""
    if [[ "$eff_fname" == "$target_name" ]] || [[ -z "$eff_fname" && "$q_title" == *"$target_name"* ]]; then
      continue
    fi
    printf "%s\t%s\t%s\n" "$q_url" "$q_fname" "$q_title" >> "$tmp"
    (( ++kept ))
  done < "$QUEUE_FILE"
  if (( kept > 0 )); then
    mv "$tmp" "$QUEUE_FILE"
  else
    rm -f "$tmp" "$QUEUE_FILE"
  fi
}

# Removes entries from .mega_queue.tsv whose local file has already finished
# downloading on disk (e.g. completed during queueing or during a quota wait).
prune_completed_queue_entries() {
  [[ -f "$QUEUE_FILE" ]] || return 0
  local -a done_names=()
  local q_url q_fname q_title eff_fname
  while IFS=$'\t' read -r q_url q_fname q_title; do
    [[ -n "$q_url" ]] || continue
    eff_fname="$q_fname"
    [[ "$eff_fname" == "-" ]] && eff_fname=""
    if [[ -n "$eff_fname" && -f "$VIDEOS_DIR/$eff_fname" ]]; then
      done_names+=("$eff_fname")
    fi
  done < "$QUEUE_FILE"

  local dname
  for dname in "${done_names[@]}"; do
    printf "  ✓ %s\n" "$dname"
    queue_file_remove_by_name "$dname"
    (( ++ITER_OK ))
    (( ++TOTAL_OK ))
  done
  queue_file_cleanup_if_empty
}

queue_file_cleanup_if_empty() {
  if [[ -f "$QUEUE_FILE" ]] && [[ ! -s "$QUEUE_FILE" ]]; then
    rm -f "$QUEUE_FILE"
  fi
}

queue_file_count() {
  if [[ -f "$QUEUE_FILE" ]]; then
    awk 'NF > 0 { c++ } END { print c + 0 }' "$QUEUE_FILE"
  else
    echo 0
  fi
}

# --- MEGAcmd Transfer & Quota Helpers ---

ensure_mega_started() {
  if (( ! MEGA_STARTED )); then
    MEGA_STARTED=1
    mega-transfers --only-downloads --limit=1 >/dev/null 2>&1 || true
    # Enable SDK WARNING level so MEGASDK logs exact-second "Bandwidth overquota for <sec>"
    if command -v mega-log >/dev/null 2>&1; then
      local cur_sdk_lvl
      cur_sdk_lvl="$(mega-log -s 2>/dev/null || true)"
      if [[ "$cur_sdk_lvl" == *"FATAL"* || "$cur_sdk_lvl" == *"ERROR"* ]]; then
        mega-log -s WARNING >/dev/null 2>&1 || true
      fi
    fi
  fi
}

mega_log_line_count() {
  if [[ -r "$MEGA_SERVER_LOG" ]]; then
    wc -l < "$MEGA_SERVER_LOG" | tr -d '[:space:]'
  else
    echo 0
  fi
}

# Parses MEGAcmd server log entries written after $1 lines for transfer quota
# messages. Prints wait duration in seconds (or 0 if quota confirmed without
# an explicit duration) and returns 0 when quota exceeded is found; returns 1
# otherwise.
detect_log_quota() {
  local start_line="${1:-0}"
  [[ -r "$MEGA_SERVER_LOG" ]] || return 1

  local cur_lines
  cur_lines="$(mega_log_line_count)"
  if (( cur_lines < start_line )); then
    start_line=0
  fi
  (( cur_lines > start_line )) || return 1

  local chunk
  chunk="$(tail -n +"$(( start_line + 1 ))" "$MEGA_SERVER_LOG" 2>/dev/null || true)"
  [[ -n "$chunk" ]] || return 1

  local flat
  flat="$(print -r -- "$chunk" | tr '\r\n' '  ')"

  if ! print -r -- "$flat" | grep -qiE 'Transfer quota exceeded|Bandwidth overquota for|EOVERQUOTA'; then
    return 1
  fi

  local secs=0
  # Priority 1: MEGASDK exact "Bandwidth overquota for <N> ds" (deciseconds) or "<N>" (seconds)
  local bw_line
  bw_line="$(print -r -- "$flat" | grep -oiE 'Bandwidth overquota for [0-9]+([[:space:]]+ds)?' | tail -n 1 || true)"
  if [[ "$bw_line" =~ 'Bandwidth overquota for ([0-9]+)([[:space:]]+(ds))?' ]]; then
    local bw_num="${match[1]}"
    local bw_unit="${match[3]:-}"
    local bw_sec="$bw_num"
    [[ "${bw_unit:l}" == "ds" ]] && bw_sec=$(( bw_num / 10 ))
    if (( bw_sec >= 60 && bw_sec <= 86400 )); then
      secs="$bw_sec"
    fi
  fi

  # Priority 2: MEGAcmd human-readable "wait for X hours [Y minutes]" or "wait for Y minutes"
  if (( secs <= 0 )); then
    local wait_line
    wait_line="$(print -r -- "$flat" | grep -oiE 'wait for [0-9]+[[:space:]]+(hours?|minutes?|seconds?)([[:space:]]+(and[[:space:]]+)?[0-9]+[[:space:]]+(minutes?|seconds?))?' | tail -n 1 || true)"
    if [[ -n "$wait_line" ]]; then
      local h=0 m=0 s=0
      if [[ "$wait_line" =~ '([0-9]+)[[:space:]]+hour' ]]; then
        h="${match[1]}"
      fi
      if [[ "$wait_line" =~ '([0-9]+)[[:space:]]+minute' ]]; then
        m="${match[1]}"
      fi
      if [[ "$wait_line" =~ '([0-9]+)[[:space:]]+second' ]]; then
        s="${match[1]}"
      fi
      secs=$(( h * 3600 + m * 60 + s ))
    fi
  fi

  print -r -- "$secs"
  return 0
}

# Outputs normalized rows: tag|name|dest|progress|state for incomplete downloads.
list_download_transfers() {
  local out
  out="$(mega-transfers --only-downloads --path-display-size=1000 --col-separator='|' 2>/dev/null || true)"
  print -r -- "$out" | awk -F'|' -v vdir="$VIDEOS_DIR" '
    NF >= 6 {
      tag = $2; gsub(/^[ \t]+|[ \t]+$/, "", tag)
      if (tag !~ /^[0-9]+$/) next
      src = $3; gsub(/^[ \t]+|[ \t]+$/, "", src)
      dest = $4; gsub(/^[ \t]+|[ \t]+$/, "", dest)
      prog = $5; gsub(/^[ \t]+|[ \t]+$/, "", prog); gsub(/[ \t]+/, " ", prog)
      state = $6; gsub(/^[ \t]+|[ \t]+$/, "", state)
      name = dest
      sub(/\/$/, "", name)
      sub(/\/$/, "", vdir)
      if (name == "" || name == vdir) {
        name = src
      }
      sub(/^.*\//, "", name)
      print tag "|" name "|" dest "|" prog "|" state
    }
  '
}

extract_total_size_from_progress() {
  local progress="$1"
  if [[ "$progress" =~ 'of[[:space:]]+(.+)$' ]]; then
    print -r -- "${match[1]}"
  else
    print -r -- "$progress"
  fi
}

extract_pct_int_hundredths() {
  local progress="$1"
  if [[ "$progress" =~ '([0-9]+)(\.([0-9]+))?%' ]]; then
    local whole="${match[1]}"
    local frac="${match[3]:-00}"
    frac="${(r:2::0:)frac[1,2]}"
    print -r -- $(( 10#$whole * 100 + 10#$frac ))
  else
    print -r -- 0
  fi
}

extract_pct_label() {
  local progress="$1"
  if [[ "$progress" =~ '([0-9]+(\.[0-9]+)?%)' ]]; then
    print -r -- "${match[1]}"
  else
    print -r -- "$progress"
  fi
}

print_remaining_transfers() {
  local rows="$1"
  local tag name dest prog state
  while IFS='|' read -r tag name dest prog state; do
    [[ -n "$tag" ]] || continue
    printf "  • %s — %s (%s)\n" "$name" "$prog" "$state"
  done <<< "$rows"
}

# Collects open mega.nz file tabs from Chrome (deduplicated, optionally sorted smallest-first).
typeset -a TAB_IDS=()
typeset -a TAB_TITLES=()
typeset -a TAB_URLS=()

collect_chrome_tabs() {
  TAB_IDS=()
  TAB_TITLES=()
  TAB_URLS=()

  require_cmd chrome-cli
  require_cmd jq

  local jq_filter='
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

  local tid title url
  while IFS=$'\t' read -r tid title url; do
    [[ -n "$url" ]] || continue
    TAB_IDS+=("$tid")
    TAB_TITLES+=("$title")
    TAB_URLS+=("$url")
  done < <(
    OUTPUT_FORMAT=json chrome-cli list tabs | jq -r --argjson sort_smallest "$SORT_SMALLEST" "$jq_filter"
  )
}

# Restores any URLs from .mega_queue.tsv that are not already in mega-transfers or on disk.
restore_queue_file_entries() {
  [[ -f "$QUEUE_FILE" ]] || return 0

  local rows
  rows="$(list_download_transfers)"

  typeset -A active_names=()
  local tag name dest prog state
  while IFS='|' read -r tag name dest prog state; do
    [[ -n "$name" ]] && active_names[$name]=1
  done <<< "$rows"

  typeset -a to_remove=()
  local q_url q_fname q_title eff_fname label err_out rc
  while IFS=$'\t' read -r q_url q_fname q_title; do
    [[ -n "$q_url" ]] || continue
    eff_fname="$q_fname"
    [[ "$eff_fname" == "-" ]] && eff_fname=""
    if [[ -n "$eff_fname" && -f "$VIDEOS_DIR/$eff_fname" ]]; then
      to_remove+=("$eff_fname")
      continue
    fi
    if [[ -n "$eff_fname" ]] && (( ${+active_names[$eff_fname]} )); then
      continue
    fi
    label="${q_title:-$q_url}"
    err_out=""
    rc=0
    err_out="$(mega-get -q --ignore-quota-warn "$q_url" "$VIDEOS_DIR" 2>&1)" || rc=$?
    if (( rc == 0 )); then
      echo "  [restore] Re-queued: $label"
    else
      echo "  [restore] Failed to re-queue (exit $rc): $label" >&2
      [[ -n "$err_out" ]] && echo "            $err_out" >&2
      (( ++ITER_FAIL ))
      (( ++TOTAL_FAIL ))
    fi
  done < "$QUEUE_FILE"

  local rm_name
  for rm_name in "${to_remove[@]}"; do
    printf "  ✓ %s\n" "$rm_name"
    queue_file_remove_by_name "$rm_name"
    (( ++ITER_OK ))
    (( ++TOTAL_OK ))
  done
  queue_file_cleanup_if_empty
}

# Queues TAB_URLS into MEGAcmd via mega-get -q and closes tabs right away.
queue_tab_urls() {
  local count=${#TAB_URLS[@]}
  (( count > 0 )) || return 0

  local existing_rows
  existing_rows="$(list_download_transfers)"

  typeset -A active_names=()
  typeset -A seen_tags=()
  local tag name dest prog state
  while IFS='|' read -r tag name dest prog state; do
    [[ -n "$tag" ]] || continue
    seen_tags[$tag]=1
    [[ -n "$name" ]] && active_names[$name]=1
  done <<< "$existing_rows"

  local i url tid title matched_name tab_note aname err_out rc after_rows resolved_name
  for (( i = 1; i <= count; i++ )); do
    url="${TAB_URLS[$i]}"
    tid="${TAB_IDS[$i]}"
    title="${TAB_TITLES[$i]}"
    tab_note=""

    # Check if this tab matches an already-queued/persisted MEGAcmd transfer
    matched_name=""
    for aname in "${(@k)active_names}"; do
      if [[ "$title" == *"$aname"* ]]; then
        matched_name="$aname"
        break
      fi
    done

    if [[ -n "$matched_name" ]]; then
      queue_file_upsert "$url" "$matched_name" "$title"
      if (( CLOSE_TABS )) && [[ -n "$tid" ]]; then
        chrome-cli close -t "$tid" >/dev/null 2>&1 || true
        tab_note=" (closed)"
      elif [[ -n "$tid" ]]; then
        tab_note=" (kept)"
      fi
      printf "  [%d/%d] Already queued: %s%s\n" "$i" "$count" "$title" "$tab_note"
      continue
    fi

    err_out=""
    rc=0
    err_out="$(mega-get -q --ignore-quota-warn "$url" "$VIDEOS_DIR" 2>&1)" || rc=$?
    if (( rc == 0 )); then
      # Identify resolved filename from newly added MEGAcmd transfer tag
      resolved_name=""
      after_rows="$(list_download_transfers)"
      while IFS='|' read -r tag name dest prog state; do
        [[ -n "$tag" ]] || continue
        if (( ! ${+seen_tags[$tag]} )); then
          seen_tags[$tag]=1
          [[ -n "$name" ]] && active_names[$name]=1
          resolved_name="$name"
        fi
      done <<< "$after_rows"

      if [[ -z "$resolved_name" ]]; then
        resolved_name="$(extract_title_filename "$title")"
      fi

      # Only store in backup queue if not already completed immediately on disk
      if [[ -z "$resolved_name" || ! -f "$VIDEOS_DIR/$resolved_name" ]]; then
        queue_file_upsert "$url" "$resolved_name" "$title"
      fi

      if (( CLOSE_TABS )) && [[ -n "$tid" ]]; then
        chrome-cli close -t "$tid" >/dev/null 2>&1 || true
        tab_note=" (closed)"
      elif [[ -n "$tid" ]]; then
        tab_note=" (kept)"
      fi
      printf "  [%d/%d] Queued: %s%s\n" "$i" "$count" "$title" "$tab_note"
    else
      printf "  [%d/%d] Failed to queue (exit %d): %s\n" "$i" "$count" "$rc" "$title" >&2
      [[ -n "$err_out" ]] && printf "        %s\n" "$err_out" >&2
      (( ++ITER_FAIL ))
      (( ++TOTAL_FAIL ))
    fi
  done
}

# Monitors all queued MEGAcmd downloads with live progress bar.
# Returns 0 when queue empties, 75 when quota is exceeded (preserving progress output).
monitor_transfers() {
  local log_start_line="${1:-$(mega_log_line_count)}"

  # Ensure transfers are not left paused
  mega-transfers -r -a >/dev/null 2>&1 || true

  local initial_rows
  initial_rows="$(list_download_transfers)"
  if [[ -z "$initial_rows" ]]; then
    return 0
  fi

  local initial_count
  initial_count="$(print -r -- "$initial_rows" | awk 'NF > 0 { c++ } END { print c + 0 }')"
  section "MEGA Downloads ($initial_count in queue)"

  typeset -A tracked_name=()
  typeset -A tracked_dest=()
  typeset -A tracked_prog=()
  local tag name dest prog state
  while IFS='|' read -r tag name dest prog state; do
    [[ -n "$tag" ]] || continue
    tracked_name[$tag]="$name"
    tracked_dest[$tag]="$dest"
    tracked_prog[$tag]="$prog"
  done <<< "$initial_rows"

  local done_in_batch=0
  local prev_sig=""
  local stale_sec=0
  local has_live_line=0

  typeset -A current_tags=()
  local rows remaining_count active_count retrying_count paused_count sig
  local focus_name focus_prog focus_state fallback_name fallback_prog fallback_state
  local ustate t tname tdest tprog tsize
  local disp_name disp_prog disp_state current_idx total_batch bar bar_width cols prefix suffix name_budget short_name
  local detected_quota parsed_wait

  while true; do
    rows="$(list_download_transfers)"

    current_tags=()
    remaining_count=0
    active_count=0
    retrying_count=0
    paused_count=0
    sig=""

    focus_name="" focus_prog="" focus_state=""
    fallback_name="" fallback_prog="" fallback_state=""

    if [[ -n "$rows" ]]; then
      while IFS='|' read -r tag name dest prog state; do
        [[ -n "$tag" ]] || continue
        current_tags[$tag]=1
        tracked_name[$tag]="$name"
        tracked_dest[$tag]="$dest"
        tracked_prog[$tag]="$prog"

        (( ++remaining_count ))
        sig+="${tag}:${prog}:${state};"

        ustate="${state:u}"
        case "$ustate" in
          ACTIVE|COMPLETING)
            (( ++active_count ))
            if [[ -z "$focus_name" ]]; then
              focus_name="$name"
              focus_prog="$prog"
              focus_state="$state"
            fi
            ;;
          RETRYING)
            (( ++retrying_count ))
            if [[ -z "$focus_name" ]]; then
              focus_name="$name"
              focus_prog="$prog"
              focus_state="$state"
            fi
            ;;
          PAUSED)
            (( ++paused_count ))
            ;;
        esac

        if [[ -z "$fallback_name" ]]; then
          fallback_name="$name"
          fallback_prog="$prog"
          fallback_state="$state"
        fi
      done <<< "$rows"
    fi

    # Detect any tracked transfers that disappeared (completed or failed)
    for t in "${(@k)tracked_name}"; do
      if (( ! ${+current_tags[$t]} )); then
        if (( has_live_line )); then
          clear_live_line
          has_live_line=0
        fi
        tname="${tracked_name[$t]}"
        tdest="${tracked_dest[$t]}"
        tprog="${tracked_prog[$t]}"
        tsize="$(extract_total_size_from_progress "$tprog")"

        if [[ -f "$tdest" ]] || [[ -n "$tname" && -f "$VIDEOS_DIR/$tname" ]]; then
          printf "  ✓ %s (%s)\n" "$tname" "$tsize"
          queue_file_remove_by_name "$tname"
          (( ++done_in_batch ))
          (( ++ITER_OK ))
          (( ++TOTAL_OK ))
        else
          printf "  ✗ %s (ended without local file; last: %s)\n" "$tname" "$tprog" >&2
          queue_file_remove_by_name "$tname"
          (( ++done_in_batch ))
          (( ++ITER_FAIL ))
          (( ++TOTAL_FAIL ))
        fi

        unset "tracked_name[$t]"
        unset "tracked_dest[$t]"
        unset "tracked_prog[$t]"
      fi
    done

    if (( remaining_count == 0 )); then
      if (( has_live_line )); then
        clear_live_line
        has_live_line=0
      fi
      queue_file_cleanup_if_empty
      return 0
    fi

    # If everything is paused (none active/retrying), resume them
    if (( active_count == 0 && retrying_count == 0 && paused_count == remaining_count )); then
      mega-transfers -r -a >/dev/null 2>&1 || true
    fi

    # Render live progress line
    disp_name="${focus_name:-$fallback_name}"
    disp_prog="${focus_prog:-$fallback_prog}"
    disp_state="${focus_state:-$fallback_state}"
    current_idx=$(( done_in_batch + 1 ))
    total_batch=$(( done_in_batch + remaining_count ))

    cols="$(term_cols)"
    bar_width=20
    (( cols < 100 )) && bar_width=12
    bar="$(render_progress_bar "$disp_prog" "$bar_width" || true)"
    prefix="  [${current_idx}/${total_batch}] "
    if [[ -n "$bar" ]]; then
      suffix=" | ${bar} ${disp_prog} (${disp_state})"
    else
      suffix=" | ${disp_prog} (${disp_state})"
    fi
    name_budget=$(( cols - ${#prefix} - ${#suffix} - 2 ))
    (( name_budget < 8 )) && name_budget=8
    short_name="$(truncate_text "$disp_name" "$name_budget")"
    print_live_line "${prefix}${short_name}${suffix}"
    has_live_line=1

    # Quota detection: no active transfers + at least one RETRYING with stalled progress
    if (( active_count == 0 && retrying_count > 0 )); then
      if [[ "$sig" == "$prev_sig" ]]; then
        (( stale_sec += 2 ))
      else
        stale_sec=0
        prev_sig="$sig"
      fi

      detected_quota=0
      parsed_wait=0
      if (( stale_sec >= 4 )); then
        if parsed_wait="$(detect_log_quota "$log_start_line")"; then
          detected_quota=1
        elif (( stale_sec >= 20 )); then
          detected_quota=1
          parsed_wait=0
        fi
      fi

      if (( detected_quota )); then
        if (( has_live_line )); then
          clear_live_line
          has_live_line=0
        fi

        if (( parsed_wait >= 60 )); then
          QUOTA_WAIT_SEC="$parsed_wait"
        else
          QUOTA_WAIT_SEC="$DEFAULT_QUOTA_WAIT_SEC"
        fi
        QUOTA_TARGET_EPOCH=$(( $(/bin/date +%s) + QUOTA_WAIT_SEC ))
        QUOTA_RESUME_AT="$(/bin/date -v+"${QUOTA_WAIT_SEC}"S '+%H:%M (%a %Y-%m-%d)')"
        QUOTA_HIT=1
        QUOTA_REMAINING="$remaining_count"
        QUOTA_SNAPSHOT="$rows"

        echo "Quota exceeded — ${QUOTA_REMAINING} remaining (resumes ~${QUOTA_RESUME_AT}, ~$(format_hms "$QUOTA_WAIT_SEC")):"
        print_remaining_transfers "$rows"

        # Pause transfers during extract & move so nothing touches VIDEOS_DIR mid-operation
        mega-transfers -p -a >/dev/null 2>&1 || true
        return 75
      fi
    else
      stale_sec=0
      prev_sig="$sig"
    fi

    sleep 2
  done
}

# Waits for MEGA's quota timeout to lift while polling mega-transfers so an
# early rolling-window lift (or IP/VPN switch) resumes downloads right away.
wait_for_quota_lift() {
  section "Waiting for MEGA Quota"

  local base_rows
  base_rows="$(list_download_transfers)"
  if [[ -z "$base_rows" ]]; then
    echo "No remaining transfers in queue."
    return 0
  fi

  local base_count
  base_count="$(print -r -- "$base_rows" | awk 'NF > 0 { c++ } END { print c + 0 }')"
  local cur_count="$base_count"
  typeset -A base_pct=()
  typeset -A base_name=()
  typeset -A base_dest=()
  local tag name dest prog state
  local first_name="" first_prog="" first_state=""
  while IFS='|' read -r tag name dest prog state; do
    [[ -n "$tag" ]] || continue
    base_pct[$tag]="$(extract_pct_int_hundredths "$prog")"
    base_name[$tag]="$name"
    base_dest[$tag]="$dest"
    if [[ -z "$first_name" ]]; then
      first_name="$name"
      first_prog="$prog"
      first_state="$state"
    fi
  done <<< "$base_rows"

  echo "Polling local queue every ${QUOTA_POLL_SEC}s (auto-resumes if quota opens early; Ctrl+C to stop)."

  local log_start_line
  log_start_line="$(mega_log_line_count)"

  # Resume transfers so MEGAcmd can auto-retry and detect the exact moment quota lifts
  mega-transfers -r -a >/dev/null 2>&1 || true

  local poll_counter="$QUOTA_POLL_SEC"
  local probe_cooldown=0
  local prev_now
  prev_now="$(/bin/date +%s)"

  typeset -A seen_cur=()
  local now rem woke_from_sleep cur_rows t bname bdest lifted ustate cur_pct prev_pct probe_rows new_wait
  local cols prefix suffix pct_label name_budget short_name

  while true; do
    now="$(/bin/date +%s)"
    rem=$(( QUOTA_TARGET_EPOCH - now ))
    woke_from_sleep=0

    # Detect macOS sleep/wake via wall-clock jump (>5s for a 1s sleep)
    if (( now - prev_now > 5 )); then
      woke_from_sleep=1
      print_live_line "  Woke from sleep — waiting for network and checking transfers..."
      sleep 5
      now="$(/bin/date +%s)"
      rem=$(( QUOTA_TARGET_EPOCH - now ))
      poll_counter="$QUOTA_POLL_SEC"
      probe_cooldown=0
    fi
    prev_now="$now"

    if (( poll_counter >= QUOTA_POLL_SEC || rem <= 0 || woke_from_sleep )); then
      poll_counter=0
      cur_rows="$(list_download_transfers)"

      if [[ -z "$cur_rows" ]]; then
        clear_live_line
        for t in "${(@k)base_name}"; do
          bname="${base_name[$t]}"
          bdest="${base_dest[$t]}"
          if [[ -f "$bdest" ]] || [[ -n "$bname" && -f "$VIDEOS_DIR/$bname" ]]; then
            printf "  ✓ Completed during wait: %s\n" "$bname"
            queue_file_remove_by_name "$bname"
            (( ++TOTAL_OK ))
          fi
        done
        queue_file_cleanup_if_empty
        echo "Remaining transfer(s) finished during wait!"
        return 0
      fi

      seen_cur=()
      cur_count=0
      lifted=0
      first_name=""
      first_prog=""
      first_state=""

      while IFS='|' read -r tag name dest prog state; do
        [[ -n "$tag" ]] || continue
        seen_cur[$tag]=1
        (( ++cur_count ))
        if [[ -z "$first_name" ]]; then
          first_name="$name"
          first_prog="$prog"
          first_state="$state"
        fi
        ustate="${state:u}"
        if [[ "$ustate" == "ACTIVE" || "$ustate" == "COMPLETING" ]]; then
          lifted=1
        fi
        cur_pct="$(extract_pct_int_hundredths "$prog")"
        prev_pct="${base_pct[$tag]:-0}"
        if (( cur_pct > prev_pct )); then
          lifted=1
        fi
      done <<< "$cur_rows"

      if (( cur_count < base_count )); then
        lifted=1
      fi

      if (( lifted )); then
        clear_live_line
        for t in "${(@k)base_name}"; do
          if (( ! ${+seen_cur[$t]} )); then
            bname="${base_name[$t]}"
            bdest="${base_dest[$t]}"
            if [[ -f "$bdest" ]] || [[ -n "$bname" && -f "$VIDEOS_DIR/$bname" ]]; then
              printf "  ✓ Completed during wait: %s\n" "$bname"
              queue_file_remove_by_name "$bname"
              (( ++TOTAL_OK ))
            fi
          fi
        done
        echo "Quota lifted! Continuing downloads..."
        return 0
      fi

      # Countdown reached 0 OR woke from sleep while still RETRYING: kick MEGAcmd to probe immediately
      if (( rem <= 0 || woke_from_sleep )); then
        if (( probe_cooldown == 0 )); then
          if (( woke_from_sleep )); then
            print_live_line "  Woke from sleep — probing MEGAcmd transfers..."
          else
            print_live_line "  Quota timer reached — probing MEGAcmd transfers..."
          fi
          log_start_line="$(mega_log_line_count)"
          mega-transfers -p -a >/dev/null 2>&1 || true
          sleep 2
          mega-transfers -r -a >/dev/null 2>&1 || true
          sleep 8

          probe_rows="$(list_download_transfers)"
          if [[ -z "$probe_rows" ]] || print -r -- "$probe_rows" | awk -F'|' 'toupper($5) ~ /^(ACTIVE|COMPLETING)$/ { found=1 } END { exit !found }'; then
            clear_live_line
            echo "Quota lifted! Continuing downloads..."
            return 0
          fi

          # Still over quota: refresh timer if MEGAcmd reported an updated wait duration
          new_wait=0
          if new_wait="$(detect_log_quota "$log_start_line")" && (( new_wait >= 60 )); then
            QUOTA_WAIT_SEC="$new_wait"
            QUOTA_TARGET_EPOCH=$(( $(/bin/date +%s) + QUOTA_WAIT_SEC ))
            QUOTA_RESUME_AT="$(/bin/date -v+"${QUOTA_WAIT_SEC}"S '+%H:%M (%a %Y-%m-%d)')"
          elif (( rem <= 0 )); then
            QUOTA_WAIT_SEC=300
            QUOTA_TARGET_EPOCH=$(( $(/bin/date +%s) + QUOTA_WAIT_SEC ))
            QUOTA_RESUME_AT="$(/bin/date -v+"${QUOTA_WAIT_SEC}"S '+%H:%M (%a %Y-%m-%d)')"
          fi
          rem=$(( QUOTA_TARGET_EPOCH - $(/bin/date +%s) ))
          probe_cooldown=30
        fi
      fi
    fi

    (( probe_cooldown > 0 )) && (( probe_cooldown -= 1 ))

    cols="$(term_cols)"
    pct_label="$(extract_pct_label "$first_prog")"
    prefix="  Waiting $(format_hms "$rem") (~${QUOTA_RESUME_AT%% *}) | ${cur_count} left | "
    suffix=" | ${pct_label} (${first_state})"
    name_budget=$(( cols - ${#prefix} - ${#suffix} - 2 ))
    (( name_budget < 8 )) && name_budget=8
    short_name="$(truncate_text "$first_name" "$name_budget")"
    print_live_line "${prefix}${short_name}${suffix}"

    sleep 1
    (( ++poll_counter ))
  done
}

# --- Extract & Move Helpers ---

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
    if ls "$MOUNT_POINT" >/dev/null 2>&1; then
      echo "$MOUNT_POINT is already mounted."
      return 0
    fi
    echo "Stale mount detected at $MOUNT_POINT; remounting..."
    diskutil unmount force "$MOUNT_POINT" >/dev/null 2>&1 || true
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

run_extract_step() {
  (( ! NO_EXTRACT )) || return 0
  local -a archives=("$DL_DIR"/*.(rar|7z)(N) "$VIDEOS_DIR"/*.(rar|7z)(N))
  (( ${#archives[@]} > 0 )) || return 0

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
}

run_move_step() {
  (( ! NO_MOVE )) || return 0

  local -a candidates=()
  local entry
  for entry in "$VIDEOS_DIR"/*(N); do
    is_excluded_video_entry "${entry:t}" && continue
    candidates+=("$entry")
  done

  if (( ${#candidates[@]} == 0 )); then
    if (( MOVE_ONLY || DRY_RUN || ! QUOTA_HIT )); then
      echo ""
      echo "No media files in $VIDEOS_DIR to move."
    fi
    return 0
  fi

  if [[ -z "$SMB_HOST" ]]; then
    echo "WINPC_HOST is not set. Copy $SCRIPT_DIR/.env.example to $SCRIPT_DIR/.env and configure it." >&2
    exit 1
  fi

  section "Move to $SMB_HOST ($MOUNT_POINT)"

  local total_kb=0
  local -a candidate_kbs=()
  local item ikb
  for item in "${candidates[@]}"; do
    ikb="$(du -sk "$item" | awk '{print $1}')"
    candidate_kbs+=("$ikb")
    (( total_kb += ikb ))
  done

  if (( DRY_RUN )); then
    if is_mounted; then
      local avail_kb
      avail_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
      echo "Free space before move: $(human_kb "$avail_kb") (reserve: ${MIN_FREE_MB} MB)"
    else
      echo "[dry-run] $MOUNT_POINT not mounted (would wake $SMB_HOST and mount via Keychain)."
    fi
    echo "Queued to move: ${#candidates[@]} item(s) ($(human_kb "$total_kb") total)"
    echo ""
    local i item_kb dest
    for (( i = 1; i <= ${#candidates[@]}; i++ )); do
      item="${candidates[$i]}"
      item_kb="${candidate_kbs[$i]}"
      dest="$(classify_dest "$item" "$item_kb")"
      printf "  - %-60s %10s -> %s\n" "${item:t}" "$(human_kb "$item_kb")" "$dest"
    done
    return 0
  fi

  # Ensure host is awake (important across multi-hour quota waits) and share is mounted
  if ! nc -z -G 2 "$SMB_HOST" 445 >/dev/null 2>&1; then
    wake_winpc
  fi
  mount_videos_share

  local rsync_bin rsync_progress_flag
  rsync_bin="$(command -v rsync)"
  if "$rsync_bin" --help 2>&1 | grep -q -- '--info='; then
    rsync_progress_flag="--info=progress2"
  else
    rsync_progress_flag="--progress"
  fi

  local avail_kb
  avail_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
  echo ""
  echo "Free space before move: $(human_kb "$avail_kb") (reserve: ${MIN_FREE_MB} MB)"
  echo "Queued to move: ${#candidates[@]} item(s) ($(human_kb "$total_kb") total)"

  local reserve_kb=$(( MIN_FREE_MB * 1024 ))
  local moved=0 skipped=0
  local i item_kb dest rel_dest

  for (( i = 1; i <= ${#candidates[@]}; i++ )); do
    item="${candidates[$i]}"
    item_kb="${candidate_kbs[$i]}"
    avail_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
    dest="$(classify_dest "$item" "$item_kb")"
    rel_dest="${dest#$MOUNT_POINT}"
    rel_dest="${rel_dest#/}"
    [[ -n "$rel_dest" ]] && rel_dest="$rel_dest/" || rel_dest="(root)"

    echo ""
    if (( avail_kb - item_kb < reserve_kb )); then
      echo "[$i/${#candidates[@]}] SKIP (not enough space): ${item:t} ($(human_kb "$item_kb") needed, $(human_kb "$avail_kb") free)"
      (( ++skipped ))
      continue
    fi

    echo "[$i/${#candidates[@]}] ${item:t} ($(human_kb "$item_kb")) -> $rel_dest"
    if "$rsync_bin" -ah "$rsync_progress_flag" --partial --remove-source-files "$item" "$dest/"; then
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
    local final_kb
    final_kb="$(df -k "$MOUNT_POINT" | awk 'NR==2 {print $4}')"
    echo "Free space after move:  $(human_kb "$final_kb")"
  fi
}

# --- Main Flow ---

# Step 0: Standalone password reset
if (( RESET_PASSWORD )) && (( DRY_RUN )); then
  [[ -n "$SMB_HOST" ]] || { echo "WINPC_HOST is not set. Configure $ENV_FILE first." >&2; exit 1; }
  ensure_keychain_password 1
  exit 0
fi

# Move-only shortcut
if (( MOVE_ONLY )); then
  run_move_step
  exit 0
fi

# Prevent macOS idle sleep only when explicitly requested via --keep-awake
if (( KEEP_AWAKE && ! DRY_RUN )) && command -v caffeinate >/dev/null 2>&1; then
  caffeinate -i -w $$ >/dev/null 2>&1 &
  CAFFEINATE_PID=$!
fi

iteration=0
while true; do
  (( ++iteration ))
  QUOTA_HIT=0
  QUOTA_REMAINING=0
  QUOTA_SNAPSHOT=""
  ITER_OK=0
  ITER_FAIL=0

  # Collect URLs for this iteration
  TAB_IDS=()
  TAB_TITLES=()
  TAB_URLS=()

  if (( ${#EXPLICIT_URLS[@]} > 0 )); then
    if (( iteration == 1 )); then
      for u in "${EXPLICIT_URLS[@]}"; do
        TAB_IDS+=("")
        TAB_TITLES+=("$u")
        TAB_URLS+=("$u")
      done
    fi
  else
    collect_chrome_tabs
  fi

  partial_files=("$VIDEOS_DIR"/.getxfer.*.mega(N))
  saved_queue_count="$(queue_file_count)"

  if (( DRY_RUN )); then
    if (( ${#TAB_URLS[@]} == 0 && ${#partial_files[@]} == 0 && saved_queue_count == 0 )); then
      echo "No mega.nz file URLs or queued transfers found."
    else
      section "MEGA Downloads (dry-run)"
      if (( saved_queue_count > 0 )); then
        echo "Saved backup queue ($QUEUE_FILE): $saved_queue_count item(s)"
        while IFS=$'\t' read -r q_url q_fname q_title; do
          [[ -n "$q_url" ]] || continue
          printf "  • %s\n" "${q_title:-$q_url}"
        done < "$QUEUE_FILE"
      fi
      if (( ${#partial_files[@]} > 0 )); then
        echo "Persisted partial transfer file(s): ${#partial_files[@]}"
      fi
      if (( ${#TAB_URLS[@]} > 0 )); then
        order_label="tab order"
        (( SORT_SMALLEST )) && (( ${#EXPLICIT_URLS[@]} == 0 )) && order_label="smallest first"
        echo "Found ${#TAB_URLS[@]} mega.nz file link(s) ($order_label):"
        for (( i = 1; i <= ${#TAB_URLS[@]}; i++ )); do
          printf "  %2d. %s\n" "$i" "${TAB_TITLES[$i]}"
          printf "      %s\n" "${TAB_URLS[$i]}"
        done
        if (( CLOSE_TABS )) && (( ${#EXPLICIT_URLS[@]} == 0 )); then
          echo "[dry-run] Would queue all tabs via mega-get -q and close Chrome tabs immediately."
        fi
      fi
    fi

    run_extract_step
    run_move_step
    break
  fi

  # Real execution
  if (( ${#TAB_URLS[@]} > 0 || ${#partial_files[@]} > 0 || saved_queue_count > 0 || iteration > 1 )); then
    require_cmd mega-get
    require_cmd mega-quit
    require_cmd mega-transfers
    mkdir -p "$VIDEOS_DIR"
    iter_log_start_line="$(mega_log_line_count)"
    ensure_mega_started

    prune_completed_queue_entries
    restore_queue_file_entries

    if (( ${#TAB_URLS[@]} > 0 )); then
      order_label="tab order"
      (( SORT_SMALLEST )) && (( ${#EXPLICIT_URLS[@]} == 0 )) && order_label="smallest first"
      if (( iteration == 1 )); then
        section "Queueing MEGA Transfers"
      else
        section "Iteration $iteration: Queueing New Tabs"
      fi
      echo "Found ${#TAB_URLS[@]} mega.nz file link(s) ($order_label):"
      queue_tab_urls
    fi

    prune_completed_queue_entries

    mon_rc=0
    monitor_transfers "$iter_log_start_line" || mon_rc=$?
    prune_completed_queue_entries
    if (( mon_rc == 0 || mon_rc == 75 )); then
      if (( ITER_OK > 0 || ITER_FAIL > 0 )); then
        rem_msg=""
        (( QUOTA_REMAINING > 0 )) && rem_msg=", $QUOTA_REMAINING remaining (quota)"
        echo ""
        echo "Downloads (iteration $iteration): $ITER_OK succeeded, $ITER_FAIL failed${rem_msg}."
      fi
    fi
  else
    echo "No mega.nz file URLs or queued transfers found."
  fi

  # Extract & move whatever completed so far
  run_extract_step
  run_move_step

  # If quota was hit, either wait and iterate or stop with a reminder
  if (( QUOTA_HIT )); then
    if (( WAIT_ON_QUOTA )); then
      wait_for_quota_lift
      continue
    else
      echo ""
      cleanup_mega
      section "Quota Reminder"
      if (( CLOSE_TABS )) && (( ${#EXPLICIT_URLS[@]} == 0 )); then
        echo "$QUOTA_REMAINING transfer(s) remain queued in MEGAcmd (Chrome tabs already closed)."
      else
        echo "$QUOTA_REMAINING transfer(s) remain queued in MEGAcmd."
      fi
      [[ -n "$QUOTA_SNAPSHOT" ]] && print_remaining_transfers "$QUOTA_SNAPSHOT"
      echo "Quota should lift around: $QUOTA_RESUME_AT"
      echo "Re-run: ${0:t}"
      break
    fi
  fi

  # All queued transfers finished — stop MEGAcmd and exit
  if (( MEGA_STARTED )); then
    echo ""
    cleanup_mega
  fi
  if (( iteration > 1 )); then
    section "All Done"
    echo "Total downloads: $TOTAL_OK succeeded, $TOTAL_FAIL failed across $iteration iteration(s)."
  fi
  break
done
