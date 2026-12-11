#!/bin/sh
# Supervisor and CLI for Rex Caffeinate.
#
# Usage:
#   ~/.config/rex/caffeinate-daemon.sh [run [ARGS...]]  # Run supervisor loop (used by launchd)
#   ~/.config/rex/caffeinate-daemon.sh status           # Print live daemon, watcher, and pmset status
#   ~/.config/rex/caffeinate-daemon.sh log [TAIL_ARGS]  # Tail daemon logs (default: tail -f)
#   ~/.config/rex/caffeinate-daemon.sh start            # Load the launchd LaunchAgent
#   ~/.config/rex/caffeinate-daemon.sh stop             # Unload the launchd LaunchAgent
#   ~/.config/rex/caffeinate-daemon.sh restart          # Reload the launchd LaunchAgent

set -eu

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

LABEL="local.rex-caffeinate"
PLIST_PATH="${REX_CAFFEINATE_PLIST:-$HOME/Library/LaunchAgents/$LABEL.plist}"
LOG_FILE="${REX_CAFFEINATE_LOG_FILE:-$HOME/Library/Logs/rex-caffeinate.log}"
REX_BIN="${REX_BIN:-$(command -v rex || true)}"
SOCK="${REX_SOCKET_PATH:-$HOME/Library/Application Support/rex/server.sock}"
SCRIPT="${REX_CAFFEINATE_SCRIPT:-$HOME/.config/rex/caffeinate.lua}"
STATUS_FILE="${REX_CAFFEINATE_STATUS_FILE:-$HOME/Library/Caches/rex-caffeinate/status.json}"
POLL_SECONDS="${REX_CAFFEINATE_POLL_SECONDS:-5}"
child_pid=""

print_usage() {
  cat <<'EOF'
Usage: caffeinate-daemon.sh <command>

Commands:
  status            Print LaunchAgent, watcher, pmset, and working Rex blocks
  log [tail-args]   Follow daemon logs (default: tail -f; e.g. log -n 50)
  start             Load and start the launchd LaunchAgent
  stop              Stop and unload the launchd LaunchAgent
  restart           Reload the launchd LaunchAgent
  run [lua-args]    Run the foreground supervisor loop (used by launchd)
  help              Show this help
EOF
}

service_loaded() {
  launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1
}

show_log() {
  if [ ! -f "$LOG_FILE" ]; then
    printf 'No log file found at %s\n' "$LOG_FILE" >&2
    return 1
  fi
  if [ "$#" -eq 0 ]; then
    exec tail -f "$LOG_FILE"
  else
    exec tail "$@" "$LOG_FILE"
  fi
}

start_service() {
  if service_loaded; then
    printf '%s is already loaded\n' "$LABEL"
    return 0
  fi
  if [ ! -f "$PLIST_PATH" ]; then
    printf 'LaunchAgent plist not found: %s (run setup.sh first)\n' "$PLIST_PATH" >&2
    return 1
  fi
  launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
  printf 'Started %s\n' "$LABEL"
}

stop_service() {
  if ! service_loaded; then
    printf '%s is not loaded\n' "$LABEL"
    return 0
  fi
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  attempts=0
  while service_loaded && [ "$attempts" -lt 20 ]; do
    sleep 0.1
    attempts=$((attempts + 1))
  done
  printf 'Stopped %s\n' "$LABEL"
}

restart_service() {
  if service_loaded; then
    stop_service
  fi
  start_service
}

rex_server_running() {
  [ -n "$REX_BIN" ] && [ -S "$SOCK" ] && "$REX_BIN" server status --autostart=false >/dev/null 2>&1
}

write_disconnected_status() {
  status_dir=$(dirname "$STATUS_FILE")
  mkdir -p "$status_dir" 2>/dev/null || return 0
  now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  tmp_file="${STATUS_FILE}.tmp"
  printf '{\n  "state": "disconnected",\n  "caffeinate_active": false,\n  "working_count": 0,\n  "working_blocks": [],\n  "updated_at": "%s"\n}\n' "$now" > "$tmp_file" 2>/dev/null || return 0
  mv -f "$tmp_file" "$STATUS_FILE" 2>/dev/null || true
}

print_status() {
  uid=$(id -u)

  # LaunchAgent status
  if launchctl_out=$(launchctl print "gui/$uid/$LABEL" 2>/dev/null); then
    la_state=$(printf '%s\n' "$launchctl_out" | awk -F'= ' '/^[[:space:]]*state = / { print $2; exit }')
    la_pid=$(printf '%s\n' "$launchctl_out" | awk -F'= ' '/^[[:space:]]*pid = / { print $2; exit }')
    if [ -n "${la_pid:-}" ]; then
      printf 'LaunchAgent : %s (%s, pid %s)\n' "$LABEL" "${la_state:-loaded}" "$la_pid"
    else
      printf 'LaunchAgent : %s (%s)\n' "$LABEL" "${la_state:-loaded}"
    fi
  else
    printf 'LaunchAgent : %s (not loaded)\n' "$LABEL"
  fi

  # Rex server status
  if rex_server_running; then
    printf 'Rex server  : running\n'
  else
    printf 'Rex server  : not running\n'
  fi

  # Watcher status file
  if [ ! -f "$STATUS_FILE" ]; then
    printf 'Watcher     : no status file (%s)\n' "$STATUS_FILE"
    return 0
  fi

  if command -v jq >/dev/null 2>&1; then
    state=$(jq -r '.state // "unknown"' "$STATUS_FILE")
    caff_active=$(jq -r '.caffeinate_active // false' "$STATUS_FILE")
    caff_pid=$(jq -r '.caffeinate_pid // empty' "$STATUS_FILE")
    grace_until=$(jq -r '.grace_until // empty' "$STATUS_FILE")
    updated_at=$(jq -r '.updated_at // "unknown"' "$STATUS_FILE")
    working_count=$(jq -r '.working_count // 0' "$STATUS_FILE")

    if [ "$state" = "grace" ] && [ -n "$grace_until" ]; then
      now_epoch=$(date +%s)
      remaining=$((grace_until - now_epoch))
      [ "$remaining" -lt 0 ] && remaining=0
      printf 'State       : grace (%ss remaining, updated %s)\n' "$remaining" "$updated_at"
    else
      printf 'State       : %s (updated %s)\n' "$state" "$updated_at"
    fi

    if [ "$caff_active" = "true" ] && [ -n "$caff_pid" ]; then
      if kill -0 "$caff_pid" 2>/dev/null; then
        printf 'Caffeinate  : active (pid %s, verified alive)\n' "$caff_pid"
      else
        printf 'Caffeinate  : stale (pid %s not running)\n' "$caff_pid"
      fi
    else
      printf 'Caffeinate  : inactive\n'
    fi

    # Cross-check live macOS power assertions for caffeinate
    pmset_line=$(pmset -g assertions 2>/dev/null | grep -E 'pid [0-9]+\(caffeinate\):' || true)
    if [ -n "$pmset_line" ]; then
      printf 'pmset       :\n%s\n' "$pmset_line"
    else
      printf 'pmset       : no caffeinate assertions\n'
    fi

    printf 'Working (%s) :\n' "$working_count"
    if [ "$working_count" -gt 0 ]; then
      jq -r '
        (.working_blocks | if type == "array" then . else [] end)[]
        | "  - session=\(.session) app=\(.app) reason=\(.reason) block=\(.block_id) since=\(.since)"
      ' "$STATUS_FILE"
    else
      printf '  (none)\n'
    fi
  else
    cat "$STATUS_FILE"
  fi
}

cleanup() {
  if [ -n "$child_pid" ]; then
    kill "$child_pid" 2>/dev/null || true
    wait "$child_pid" 2>/dev/null || true
  fi
  write_disconnected_status
  exit 0
}

run_daemon() {
  trap cleanup INT TERM HUP

  while :; do
    if rex_server_running; then
      "$REX_BIN" "do" --autostart=false --all "$SCRIPT" "$@" &
      child_pid=$!
      wait "$child_pid" || true
      child_pid=""
      write_disconnected_status
    else
      write_disconnected_status
    fi
    sleep "$POLL_SECONDS"
  done
}

case "${1:-run}" in
  status)
    print_status
    ;;
  log)
    shift
    show_log "$@"
    ;;
  start)
    start_service
    ;;
  stop)
    stop_service
    ;;
  restart)
    restart_service
    ;;
  help|-h|--help)
    print_usage
    ;;
  run)
    [ "${1:-}" = "run" ] && shift
    run_daemon "$@"
    ;;
  *)
    printf 'Unknown command: %s\n\n' "$1" >&2
    print_usage >&2
    exit 2
    ;;
esac
