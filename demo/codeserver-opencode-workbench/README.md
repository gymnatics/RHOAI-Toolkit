# RHOAI code-server workbench image with opencode (optional Claude Code)

> **Demo only.** Not supported by Red Hat. The optional Claude Code variant is not supported by Anthropic with
> non-Claude models. Claude Code is proprietary: it is built **on the cluster** from the npm registry at a
> pinned version and integrity and never vendored in this repository or pushed to an external registry.

Builds, on the cluster, a workbench image from the exact `code-server-notebook` image of your RHOAI release, adds
the opencode CLI, the `sst-dev.opencode` VS Code extension and an admin-managed opencode configuration, and
registers it in the dashboard so users pick it under Workbench image.

## Architecture

- Base: `oc get is code-server-notebook -n redhat-ods-applications` tag of the installed RHOAI (for example
  `3.5`), resolved to its `registry.redhat.io/...@sha256` reference (`--base-image` / `--rhoai-tag` override).
- Binary BuildConfig `codeserver-opencode` in `ai-coding-demo` (Docker strategy). The script assembles a temp
  context and runs `oc start-build --from-dir --follow --wait`. The staging stage downloads the opencode CLI
  (GitHub release) and the VSIX (Open VSX) and fails closed unless `sha256sum -c` matches `versions.conf`. The final
  stage is COPY and ENV only (no RUN), so nothing else in the Red Hat base changes.
- Dashboard registration: ImageStream `codeserver-opencode` in `redhat-ods-applications` with
  `opendatahub.io/notebook-image: "true"`, `opendatahub.io/dashboard: "true"`, `app.kubernetes.io/created-by: byon`,
  one tag per RHOAI release pinned by the internal-registry digest, `referencePolicy: Source`.
  `system:image-puller` is granted to `system:serviceaccounts` in the build namespace so workbench pods can pull
  (**verify live**; this is a cluster-wide read of that namespace's images).
- Claude variant (`--with-claude`): a second BuildConfig with `dockerStrategy.from` set to the opencode
  ImageStreamTag (OpenShift replaces the last `FROM`, **verify live**). The staging stage (UBI Node.js 22) runs
  `npm pack` for the main and linux-x64 packages, verifies sha512 integrity, and extracts the native binary. The
  image is registered as `codeserver-opencode-claude`, display name suffixed "(demo - not supported by Anthropic)".
- Environment contract (shared with the Dev Spaces demo): `RHOAI_MODEL_URL` (ends in `/v1`), `RHOAI_MODEL_ID`,
  `RHOAI_MODEL_CONTEXT`, `RHOAI_MODEL_TOKEN`; Claude-only overrides `CLAUDE_MODEL_URL/ID/TOKEN`.
  `/etc/opencode/opencode.json` reads `{env:RHOAI_MODEL_*}`.

## Prerequisites

- RHOAI 3.5 or later with the workbench ImageStream `code-server-notebook`; cluster-admin login.
- For `--configure-project`: MaaS enabled (users `/connect` with their own `sk-oai` key).
- For the Claude variant: a dedicated model with `/v1/messages` (deploy it with
  `../devspaces-claude-demo/deploy.sh --deploy-model`, GPU compute >= 8.0, or reuse one).
- Dev Spaces is not needed for this demo.

## Usage

```bash
./deploy.sh                                    # opencode image
./deploy.sh --with-claude                      # plus the Claude Code variant
./deploy.sh --configure-project my-project     # MaaS: RHOAI_MODEL_URL/ID/CONTEXT for opencode
./deploy.sh --claude-token-for my-project      # Claude-only token Secret (direct vLLM endpoint)
./deploy.sh --render /tmp/out --with-claude    # offline render
./deploy.sh --status
./deploy.sh --delete
```

| Flag | Meaning |
|---|---|
| `-n, --namespace NS` | Build namespace (default `ai-coding-demo`) |
| `--with-claude` | Build and register the Claude variant |
| `--base-image REF`, `--rhoai-tag TAG` | Override base image / tag |
| `--extensions-gallery JSON` | `EXTENSIONS_GALLERY` (default `{}`: no marketplace) |
| `--configure-project P [--maas-model ID]` | `inject_notebook_env P RHOAI_MODEL_URL=<MaaS>/v1 RHOAI_MODEL_ID=publishers/<ns>/models/<name> RHOAI_MODEL_CONTEXT=...` (`MAAS_ROUTING=body`) |
| `--claude-token-for P` | ServiceAccount `cc-wb-<project>` + Secret `claude-model` (internal URL, id, token) attached to the project's workbenches; `--model-isvc/--model-namespace` to pick the model |
| `--render DIR`, `--status`, `--delete` | Offline render, state, teardown |

`workbench-model-env.yaml` is a sample ConfigMap to upload per workbench instead of `--configure-project`.

## CA path

Workbenches get the cluster trusted CA bundle at `/etc/pki/tls/custom-certs/ca-bundle.crt`, and the image sets
`NODE_EXTRA_CA_CERTS` to it (opencode and Claude Code are Bun binaries and ignore `SSL_CERT_FILE`). The Claude
wrapper unsets it if the file is missing and never disables TLS verification. The internal model endpoint uses the
service CA. Verified live (2026-12-03): the RHOAI-mounted bundle at `/etc/pki/tls/custom-certs/ca-bundle.crt`
includes the service CA.

## Teardown

`--delete` removes the dashboard ImageStreams, the BuildConfigs/ImageStreams in the build namespace, the image
puller RoleBinding and per-project `claude-model` Secrets and `cc-wb-*` ServiceAccounts (labelled
`app.kubernetes.io/part-of=ai-coding-demo`, `app.kubernetes.io/component=workbench-image`). It warns first if a
Notebook's `notebooks.opendatahub.io/last-image-selection` references the image. It never touches the model, Dev
Spaces or other demos.

## Operations and risks

- Re-run the build after every RHOAI z-stream (the base tag moves to a new digest); rebase after a minor release.
  Existing workbenches pick up a new digest at their next restart.
- Anthropic does not support Claude Code with non-Claude models; retest per version bump.
- MaaS does not serve the Anthropic messages format, so Claude uses a direct vLLM endpoint with a legacy
  ServiceAccount token (no expiry; scoped to `get` on one InferenceService; the user can read it).
- opencode via MaaS needs a **premium-tier** subscription key. The default `qwen3-8b-free` tier (100 tokens/min)
  returns 429 immediately because opencode's first prompt is large.
- Reasoning parser: the toolkit's MaaS qwen3-8b has no reasoning parser, so `<think>` text appears in opencode
  output (TRK-028).
- Verified live (below): workbench pods pulling from the build namespace; service CA in the workbench bundle; no
  NetworkPolicy issue to the internal endpoint.
- `dockerStrategy.from` replacing the final `FROM`: verified. The Claude variant image contains opencode (`opencode --version` works in it), so the build used the opencode image as its final base.

## Verified live (2026-12-03, OCP 4.22.22, RHOAI 3.5.4)

- Workbench images built on-cluster and imported into the dashboard (`codeserver-opencode`,
  `codeserver-opencode-claude`).
- opencode answered via MaaS in a pod.
- The Claude variant in a real RHOAI workbench reached the model's internal endpoint (RHOAI-mounted CA bundle at
  `/etc/pki/tls/custom-certs/ca-bundle.crt` includes the service CA; no NetworkPolicy issue) and completed a
  Write+Bash round trip.

## Live-test checklist

1. Verified: image appears in the dashboard Workbench image list; a workbench using it starts and pulls the image.
2. Verified (opencode answered via MaaS in a pod, premium-tier key): opencode `/connect` with an `sk-oai` key works against `https://<maas-gateway>/v1` with a `publishers/<ns>/models/<name>` id.
3. Verified: Claude variant reaches the internal endpoint and completes a tool round trip.
4. Pending: `--delete` leaves the model, Dev Spaces and other demos intact.

## Attribution

Portions adapted from https://github.com/cbtham/RHAI-Workbench with the author's permission; modified. See `NOTICE`.
