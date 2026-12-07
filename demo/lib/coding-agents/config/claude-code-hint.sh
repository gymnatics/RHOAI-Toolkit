# Login hint for interactive shells in the Claude Code workspace image (installed as
# /etc/profile.d/zz-claude-code-hint.sh). Shown in the "Claude Code Terminal" editor and VS Code terminals.
case "$-" in
    *i*)
        _cc_ver=$(claude --version 2>/dev/null | cut -d' ' -f1)
        printf '\n  Claude Code %s  ->  model: %s\n' "${_cc_ver:-?}" "${RHOAI_MODEL_ID:-<not configured>}"
        printf '  Start:  claude          One-shot:  claude -p "explain this repo"\n'
        printf '  Demo only: Claude Code with a non-Claude model is not supported by Anthropic.\n\n'
        unset _cc_ver
        ;;
esac
