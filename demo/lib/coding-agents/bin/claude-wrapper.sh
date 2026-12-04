#!/bin/sh
# Adapted from https://github.com/cbtham/RHAI-Workbench (experimental/claude-wrapper.sh) with the
# author's permission; modified. See ../NOTICE.
#
# Installed as /usr/local/bin/claude. Maps the shared model environment contract to Claude Code's
# variables, then runs the real binary.
#
#   CLAUDE_MODEL_URL / RHOAI_MODEL_URL    https://<host>/.../v1 -> ANTHROPIC_BASE_URL without the trailing /v1
#                                          (Claude Code adds /v1/messages itself)
#   CLAUDE_MODEL_TOKEN / RHOAI_MODEL_TOKEN -> ANTHROPIC_AUTH_TOKEN ("Authorization: Bearer <token>");
#                                          placeholder "none" when no token is set
#   CLAUDE_MODEL_ID / RHOAI_MODEL_ID      -> ANTHROPIC_MODEL, every model alias and the subagent model
#   RHOAI_MODEL_CONTEXT                   -> CLAUDE_CODE_MAX_CONTEXT_TOKENS (32768 if unset or not a number)
#
# The CLAUDE_MODEL_* variables take precedence (Claude-only overrides, e.g. a direct vLLM endpoint while
# opencode uses MaaS). This wrapper never sets NODE_TLS_REJECT_UNAUTHORIZED and injects no --effort flag.
# The fixed settings (telemetry, permissions, ...) are in /etc/claude-code/managed-settings.json.
REAL=${CLAUDE_REAL_BIN:-/usr/local/libexec/claude-code/claude}

URL=${CLAUDE_MODEL_URL:-${RHOAI_MODEL_URL:-}}
ID=${CLAUDE_MODEL_ID:-${RHOAI_MODEL_ID:-}}
TOKEN=${CLAUDE_MODEL_TOKEN:-${RHOAI_MODEL_TOKEN:-}}

if [ -n "$URL" ]; then
  url=${URL%/}
  ANTHROPIC_BASE_URL=${url%/v1}
  ANTHROPIC_AUTH_TOKEN=${TOKEN:-none}
  export ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN
  case "$URL" in
    *maas*)
      echo "claude-wrapper: warning: $URL looks like a MaaS endpoint; MaaS does not serve the Anthropic /v1/messages format. Use a direct model endpoint (CLAUDE_MODEL_URL)." >&2
      ;;
  esac
fi

if [ -n "$ID" ]; then
  ANTHROPIC_MODEL=$ID
  ANTHROPIC_DEFAULT_OPUS_MODEL=$ID
  ANTHROPIC_DEFAULT_SONNET_MODEL=$ID
  ANTHROPIC_DEFAULT_HAIKU_MODEL=$ID
  ANTHROPIC_SMALL_FAST_MODEL=$ID
  CLAUDE_CODE_SUBAGENT_MODEL=$ID
  export ANTHROPIC_MODEL ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL \
    ANTHROPIC_DEFAULT_HAIKU_MODEL ANTHROPIC_SMALL_FAST_MODEL CLAUDE_CODE_SUBAGENT_MODEL
fi

case "${RHOAI_MODEL_CONTEXT:-}" in
  '' | *[!0-9]*) CLAUDE_CODE_MAX_CONTEXT_TOKENS=32768 ;;
  *) CLAUDE_CODE_MAX_CONTEXT_TOKENS=$RHOAI_MODEL_CONTEXT ;;
esac
export CLAUDE_CODE_MAX_CONTEXT_TOKENS

# A CA bundle path that does not exist makes the runtime fail; fall back to the system trust store.
if [ -n "${NODE_EXTRA_CA_CERTS:-}" ] && [ ! -f "$NODE_EXTRA_CA_CERTS" ]; then
  unset NODE_EXTRA_CA_CERTS
fi

# Skip the first-run onboarding (login) screen: seed ~/.claude.json only if absent.
if [ -n "${HOME:-}" ] && [ -d "$HOME" ] && [ -w "$HOME" ] && [ ! -e "$HOME/.claude.json" ]; then
  printf '%s\n' '{"hasCompletedOnboarding":true}' > "$HOME/.claude.json" 2>/dev/null || true
fi

exec "$REAL" "$@"
