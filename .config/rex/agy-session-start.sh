#!/bin/sh
set -eu

# Antigravity CLI SessionStart hook that bridges Rex's built-in session-start context
# (including --feature-session-naming) into agy's strict protojson hook contract.

# Drain stdin JSON payload from agy
cat >/dev/null

if [ -z "${REX_BLOCK:-}" ] || ! command -v rex >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  printf '{}\n'
  exit 0
fi

msg="$(rex __internal session-start --agent agy --feature-session-naming 2>/dev/null || true)"
if [ -z "$msg" ]; then
  printf '{}\n'
  exit 0
fi

msg="${msg}

Note for agy: rex talks to a local Unix socket outside the terminal sandbox; if a sandboxed rex command fails with operation not permitted, retry it with BypassSandbox: true."

jq -n --arg msg "$msg" '{
  injectSteps: [
    {
      systemMessage: {
        systemMessage: $msg
      }
    }
  ]
}'
