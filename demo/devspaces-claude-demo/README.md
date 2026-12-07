# Dev Spaces + Claude Code (and opencode) on RHOAI

> **Demo only.** Anthropic does not support Claude Code with non-Claude models, and Red Hat does not support
> this setup. Claude Code is proprietary software: it is built **on the cluster** from the npm registry at a
> pinned version and integrity (`../lib/coding-agents/versions.conf`). It is never vendored in this
> repository and must never be pushed to an external registry. Pin versions and retest after every bump.
> For a Red Hat-supplied Developer Preview Claude Code starter see
> `red-hat-data-services/agentic-starter-kits`, `agents/claude-code/`.

Gives each Dev Spaces user a workspace where `claude` (and optionally `opencode`) talks to a vLLM model
served by RHOAI over the Anthropic messages API (`/v1/messages`), authenticated with a per-user token.

## Architecture

```
Dev Spaces workspace (UDI + claude)  --Bearer cc-<user> token-->  KServe InferenceService qwen3-8b-coding
  env from Secret ai-coding-model-env                              (vLLM, RawDeployment, enable-auth, FP8)
  (RHOAI_MODEL_URL/ID/CONTEXT/TOKEN)                                namespace ai-coding-demo
```

- **Dev Spaces**: operator `devspaces` (redhat-operators, global OperatorGroup in `openshift-operators`) and a
  `CheCluster` in `openshift-devspaces`. If a `devspaces` Subscription or any CheCluster already exists it is
  reused and nothing is patched (the CheCluster namespace is discovered with `oc get checluster -A`).
- **Model**: dedicated InferenceService `qwen3-8b-coding` in `ai-coding-demo`, runtime from the RHOAI template
  `vllm-cuda-runtime-template` (no hard-coded image). Or reuse one with `--model-isvc/--model-namespace`
  (must have `security.opendatahub.io/enable-auth=true` and `--enable-auto-tool-choice`).
- **Image**: Binary BuildConfig `claude-code-workspace` building `image/Containerfile` from
  `registry.redhat.io/devspaces/udi-rhel9:<installed Dev Spaces major.minor>`. Both npm tarballs are verified
  against pinned sha512 integrity values; the native binary is extracted without running npm scripts.
  `bin/claude-wrapper.sh` maps the env contract to `ANTHROPIC_*`.
- **Token**: per-user ServiceAccount `cc-<user>` in the model namespace with a legacy
  `kubernetes.io/service-account-token` Secret. One Role allows `get` on that one InferenceService only; one
  RoleBinding per user. The token is copied into Secret `ai-coding-model-env` in the user's Dev Spaces
  namespace (labels `controller.devfile.io/mount-to-devworkspace`, `watch-secret`; annotation
  `mount-as: env`), so it reaches the workspace as environment variables.
- **Devfile**: static `devfile.yaml`, opened by raw Git URL (derived from `git remote get-url origin` and the
  current branch, or `--devfile-url`). The script prints the factory URL
  `https://<devspaces-host>/#<devfile-url>`.

## Prerequisites

- RHOAI 3.5 or later (gated with `is_rhoai_35_or_higher`).
- Dev Spaces 3.30 or later. 3.30 support ends 2027-01-30; upgrade one minor at a time with workspaces stopped,
  then re-run with `--rebuild-image` (the UDI tag follows the installed version).
- For the dedicated model: a GPU node with compute capability >= 8.0 (FP8 weights), for example
  `./scripts/create-gpu-machineset.sh --instance-type g6e.xlarge --apply --replicas 1`.
- Cluster-admin login (`oc login`). `--help` and `--render` work logged out.

## Usage

```bash
# Everything, one user
./deploy.sh --users alice --install-devspaces --deploy-model
# Reuse an existing model, two users, opencode in the image too
./deploy.sh --users alice,bob --model-isvc my-qwen --model-namespace my-models --with-opencode
# Offline render of every manifest
./deploy.sh --render /tmp/out --users alice
```

| Flag | Meaning |
|---|---|
| `-n, --namespace NS` | Build/model namespace (default `ai-coding-demo`) |
| `--users u1,u2` | Users to provision |
| `--install-devspaces` | Install Dev Spaces if none exists |
| `--deploy-model` / `--model-isvc N --model-namespace NS` | Dedicated model, or reuse |
| `--model-uri`, `--max-model-len` | Modelcar URI (default Qwen3-8B FP8 1.5), context (default 32768) |
| `--tool-call-parser`, `--reasoning-parser` | Override parsers (`none` disables reasoning parser) |
| `--endpoint route\|internal` | External route (default) or `https://<isvc>-predictor.<ns>.svc.cluster.local:8443/v1` |
| `--with-opencode` | Also bake in opencode (sha256-verified download) |
| `--devfile-url`, `--no-samples-tile` | Devfile URL override; skip the sample tile ConfigMap |
| `--terminal-editor` | Also register a **Claude Code Terminal** Dev Spaces editor (browser terminal via `ttyd`, no VS Code) and print a factory URL with `?che-editor=rhoai-toolkit/claude-terminal/latest`, so the workspace opens straight into a shell with a Claude Code hint. The editor also appears under Create Workspace > Choose an Editor. |
| `--rebuild-image` | Rebuild the image |
| `--enable-thinking` | Keep Qwen3 thinking on (default: model started with `--default-chat-template-kwargs={"enable_thinking": false}`, TRK-028) |
| `--rotate-tokens`, `--revoke-user U` | Token lifecycle |
| `--render DIR`, `--status` | Offline render, state |
| `--delete`, `--delete-model`, `--purge`, `--uninstall-devspaces` | Teardown (below) |

## vLLM parsers by model family

| Model family | Tool-call parser | Reasoning parser |
|---|---|---|
| Original Qwen3 (for example Qwen3-8B) | `hermes` | `qwen3` |
| Qwen3.5 / 3.6 / 3.8 | `qwen3_coder` | `qwen3` |
| Qwen3-Coder | `qwen3_coder` | none |
| Other | `hermes` (warning) | none |

Auto-detected from the model URI; override with the flags. Whether reasoning output renders as thinking
blocks through `/v1/messages` is unverified.

## Token rotation and revocation

The token is a legacy ServiceAccount token: it does not expire, is scoped to `get` on one InferenceService, and
the user can read it inside their workspace. `--rotate-tokens --users alice` deletes and recreates the token
Secret and recopies it; running workspaces keep the old, now invalid, token until restarted. `--revoke-user alice`
removes the ServiceAccount, token, RoleBinding, automount Secret and image pull access.

Update (verified 2026-12-03): `--rotate-tokens` now recreates the per-user ServiceAccount, because recreating only
the legacy token Secret yields an identical token. The model's auth proxy caches results, so the old token keeps
working for about 1-2 minutes. Restart running workspaces to get the new token.

## Install-plan approval (Dev Spaces operator)

The toolkit pins `servicemeshoperator3` to Manual approval in `openshift-operators`, and OLM shares InstallPlans
per namespace, so the Dev Spaces InstallPlan needs manual approval too. It also bundled DevWorkspace 1.1.1 and a
pending Service Mesh 3.5.0 to 3.5.1 upgrade. `install_devspaces_operator` (`lib/functions/operators.sh`) detects an
unapproved plan, prints the bundled CSVs and stops. Review the CSV list, then approve:

```bash
oc patch installplan <name> -n openshift-operators --type merge -p '{"spec":{"approved":true}}'
```

or re-run with `DEVSPACES_APPROVE_INSTALLPLAN=true`. See TRK-026.

## Model notes

- `networking.kserve.io/visibility: exposed` must be a **label** on the InferenceService. An annotation creates no
  Route and workspaces fall back to the internal URL.
- The model uses `deploymentStrategy: Recreate` (TRK-027): with one GPU, the default RollingUpdate leaves a Pending
  surge pod while the old pod serves the old config. For other ISVCs patch
  `{"spec":{"predictor":{"deploymentStrategy":{"type":"Recreate"}}}}`.
- Thinking is off by default (TRK-028): after tool results the answer contained raw `<think>` text even with
  `--reasoning-parser=qwen3`. Use `--enable-thinking` to keep it on.

## CA trust

Dev Spaces users reach the external route. If the ingress certificate is not publicly trusted the script
copies `openshift-config-managed/default-ingress-cert` (`ca-bundle.crt`) into ConfigMap `ai-coding-ingress-ca`
in the CheCluster namespace (labels `app.kubernetes.io/part-of=che.eclipse.org`,
`app.kubernetes.io/component=ca-bundle`) and sets `NODE_EXTRA_CA_CERTS` in the automount Secret to
`/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem` (override with `DEVSPACES_CA_PATH`; **verify live**: the
alternative is `/public-certs`). The wrapper unsets `NODE_EXTRA_CA_CERTS` if the file is missing and TLS
verification is never disabled. With `--endpoint internal` the service CA is used instead. Restart running
workspaces after the CA ConfigMap changes.

## Teardown

Everything is labelled `app.kubernetes.io/part-of=ai-coding-demo`, `app.kubernetes.io/component=devspaces|model`.

- `--delete`: per-user automount Secrets, token Secrets, ServiceAccounts, RoleBindings, workspace
  BuildConfig/ImageStream, sample tile and CA ConfigMaps. Never user namespaces, the CheCluster or the Subscription.
- `--delete-model`: InferenceService, ServingRuntime, Role (only if labelled).
- `--purge`: both of the above, then the namespace only if nothing else labelled remains (for example the
  workbench-image demo's resources) and the toolkit created it.
- `--uninstall-devspaces`: only resources carrying `rhoai-toolkit.io/created-by=devspaces-claude-demo`.

## Risks and unverified items

- Anthropic does not support non-Claude models; licensing: build on-cluster, never push externally.
- Native binary via per-platform npm package: pinned and verified (main + linux-x64).
- Dev Spaces 3.30 to 3.31: UDI tag follows the CSV, use `--rebuild-image`; stop workspaces before upgrading.
- HAProxy 30s timeout on a long prefill through the route: use `--endpoint internal`; RHOAI NetworkPolicies may
  block the internal endpoint.
- Image pull: `system:image-puller` is granted per user namespace group `system:serviceaccounts:<user-ns>`.
- Unverified: sample-tile labels and format; raw-devfile factory URL; pre-provisioned user-namespace labels;
  Dev Spaces CA mount path; udi-rhel9 default UID (10001 assumed); whether ISVC auth rejects `x-api-key`.
- No MaaS path for Claude Code (MaaS does not meter the messages format; RHAI-138241, RHAISTRAT-3884).

## Verified live (2026-12-07, Dev Spaces 3.31): branding and terminal editor

- The sample tile shows the Claude logo (`assets/claude-logo.png`, used with permission), which also
  confirms the getting-started-samples labels work.
- `--terminal-editor` lists **Claude Code Terminal** (Claude logo) under Choose an Editor. Editor icons
  must be raw SVG (`iconMediatype: image/svg+xml`): the dashboard base64-encodes `iconData` itself, so a
  base64 PNG rendered broken; the PNG is embedded in a small SVG instead.
- The factory URL with `?che-editor=rhoai-toolkit/claude-terminal/latest` opened a workspace straight
  into the browser terminal with the Claude Code hint. The editor runs `ttyd` through the UDI
  `/entrypoint.sh` (otherwise bash prints `id: cannot find name for user ID`). `ttyd` 1.7.7 is pinned and
  sha256-verified against the release's SHA256SUMS.
- Approach adapted from a field cluster that registered a custom ttyd "Terminal" editor; this version
  pins and verifies the binary and embeds the logo instead of hotlinking it.

## Verified live (2026-12-03, OCP 4.22.22, RHOAI 3.5.4, Dev Spaces 3.31)

- Dev Spaces 3.31 workspace from the demo devfile got `RHOAI_MODEL_*` env from the automount Secret.
- Claude Code 2.1.326 completed Write+Bash round trips in the workspace (about 4-15 s).
- Route probe returns 200 with the scoped token and 401 without.
- CA path: not needed when the ingress certificate is publicly trusted (it was).
- Related workbench-image checks (internal endpoint, RHOAI CA bundle, image pull, Claude variant) are in
  `../codeserver-opencode-workbench/README.md`.
- Still unverified: sample-tile labels (getting-started samples tile); raw-devfile factory URL (needs the branch pushed).

## Live-test checklist

1. Verified: model Ready; route probe 200 with the token and 401 without; `claude -p` completes a tool round trip (Write+Bash).
2. Partly verified: workspace from the demo devfile starts and env comes from the automount Secret; CA path not needed (publicly trusted ingress cert). Pending: workspace from the raw-devfile factory URL (branch must be pushed); sample-tile labels.
3. Verified: `--rotate-tokens` recreates the ServiceAccount; the old token works for about 1-2 minutes (auth proxy cache); restart workspaces to pick up the new token.
4. Pending: `--delete` and `--delete-model` leave Dev Spaces, the CheCluster, user namespaces and other demos intact.

## Attribution

Portions adapted from https://github.com/cbtham/RHAI-Workbench with the author's permission; modified. See
`NOTICE`. Structure follows `demo/dra-gpu-demo`.
