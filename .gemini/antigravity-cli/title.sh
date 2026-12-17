#!/bin/sh
set -eu

# Dynamic terminal window/tab title script for Antigravity CLI (agy).
# Outputs "<conversation_title>" when the Rex session label already matches <workspace>,
# otherwise "<workspace>: <conversation_title>" (or "<workspace>" before a title exists).
# Kept free of emojis/state text and redundant "(agy)" because Rex shows the app icon
# and native OSC 7501 status indicators on tabs.

data="$(cat)"
if ! command -v jq >/dev/null 2>&1; then
  printf 'agy\n'
  exit 0
fi

workspace="$(printf '%s' "$data" | jq -r '(.workspace.current_dir // .cwd // "") | split("/") | map(select(length > 0)) | last // ""' 2>/dev/null || true)"
conv_title="$(printf '%s' "$data" | jq -r '.conversation_title // ""' 2>/dev/null || true)"

if [ -n "$workspace" ] && [ -n "$conv_title" ]; then
  session_label=""
  if [ -n "${REX_BLOCK:-}" ] && command -v rex >/dev/null 2>&1; then
    session_label="$(rex session inspect --autostart=false --timeout=1s --json 2>/dev/null | jq -r '.label // ""' 2>/dev/null || true)"
  fi
  if [ "$session_label" = "$workspace" ]; then
    printf '%s\n' "$conv_title"
  else
    printf '%s: %s\n' "$workspace" "$conv_title"
  fi
elif [ -n "$conv_title" ]; then
  printf '%s\n' "$conv_title"
elif [ -n "$workspace" ]; then
  printf '%s\n' "$workspace"
else
  printf 'agy\n'
fi
