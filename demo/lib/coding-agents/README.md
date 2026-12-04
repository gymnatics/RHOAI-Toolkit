# Shared assets for the AI coding assistant demos

Used by `demo/devspaces-claude-demo/` (Dev Spaces + Claude Code + opencode) and
`demo/codeserver-opencode-workbench/` (RHOAI code-server workbench image with opencode, optional Claude Code).

## Support statement

These are demos, not supported products. Anthropic does not support Claude Code against non-Claude models.
Claude Code is proprietary software: it is built on-cluster from the npm registry at a pinned version and
digest (`versions.conf`), never vendored in this repository and never pushed to an external registry.
Red Hat does not support these custom images. opencode and its VS Code extension are third-party.

For a Red Hat-supplied Claude Code starter (Developer Preview) see
`red-hat-data-services/agentic-starter-kits`, `agents/claude-code/`.

## Environment contract

| Variable | Used by | Meaning |
|---|---|---|
| `RHOAI_MODEL_URL` | opencode, Claude Code | OpenAI-compatible base URL, must end in `/v1` |
| `RHOAI_MODEL_ID` | opencode, Claude Code | Model id sent in requests (vLLM served model name) |
| `RHOAI_MODEL_CONTEXT` | opencode, Claude Code | Context length in tokens (default 32768; must not exceed `--max-model-len`) |
| `RHOAI_MODEL_TOKEN` | opencode, Claude Code | Bearer token for the model endpoint |
| `CLAUDE_MODEL_URL` / `CLAUDE_MODEL_ID` / `CLAUDE_MODEL_TOKEN` | Claude Code only | Overrides of the three variables above (Claude needs a direct vLLM endpoint serving `/v1/messages`; MaaS does not) |
| `NODE_EXTRA_CA_CERTS` | both (Bun/Node binaries) | CA bundle path; the wrapper unsets it if the file is missing |

`bin/claude-wrapper.sh` maps these to `ANTHROPIC_BASE_URL` (trailing `/v1` stripped), `ANTHROPIC_AUTH_TOKEN`,
`ANTHROPIC_MODEL`, the `ANTHROPIC_DEFAULT_*_MODEL` aliases, `CLAUDE_CODE_SUBAGENT_MODEL` and
`CLAUDE_CODE_MAX_CONTEXT_TOKENS`. `/etc/opencode/opencode.json` reads `{env:RHOAI_MODEL_*}` directly.
`config/claude-managed-settings.json` deliberately contains no `ANTHROPIC_*` keys.

## Contents

- `versions.conf`: pinned versions and digests (Claude Code npm integrity, opencode sha256, extension sha256).
  Claude Code 2.1.326 is a native binary delivered through per-platform optional npm dependencies.
- `config/`: managed Claude Code settings and CLAUDE.md, opencode configuration.
- `bin/claude-wrapper.sh`: environment mapping wrapper.
- `manifests/`: templates (envsubst with explicit variable lists).
- `coding-agents.sh`: shared bash helpers (model deploy, GPU gate, token SA, build helpers).

Attribution: see `NOTICE`.
