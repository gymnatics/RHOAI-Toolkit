# Scripts Reference — Categorized Catalog

Every script in `scripts/`, categorized by function. For each: filename, one-line purpose, key CLI flags.

---

## 1. Installation

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `install-rhoai-36.sh` | Full RHOAI 3.6 install (recommended; DataScienceCluster v3, RHCL 1.5.x, default channel `stable-3.6`). Waits for the DSC CRD to serve v3. The GPU MachineSet it creates uses a `GPU_VOLUME_SIZE` root volume (env var, default 250 GB; same in the 3.5 installer). Dashboard patches stack: base always, `--enable-tp-features` adds the TP patch, `--enable-observability` adds the observability patch. Refuses to run over an existing 3.5.x install unless `--upgrade-ack` (runs the upgrade preflight first). Make target `setup-rhoai-36`; CLI `./rhoai-toolkit.sh install rhoai-36` | Same as `install-rhoai-35.sh`, plus `--upgrade-ack`, `--skip-admin-user`, `--setup-pipelines`, `--pipeline-namespace <ns>`, `--setup-users`, `--num-users <N>`, `--admin-group`, `--user-group`, `--user-password`; `--channel <ch>` (e.g. `stable-3.6`, `stable-3.x`) |
| `preflight-rhoai-36-upgrade.sh` | Read-only 3.5 → 3.6 upgrade preflight (`preflight_rhoai_36_upgrade` in `lib/functions/rhoai-upgrade-preflight.sh`): CSV >= 3.5.3; DSC `trainingoperator` and `kserve.wva` not Managed; no v1 in the DSC CRD `storedVersions` (otherwise prints `rhai-cli migrate run --migration dsc.storage-version.migrate`); `kserve.modelsAsService` not Managed; records dashboard / feast / modelregistry states. Exits non-zero on blockers. `--print-workaround` prints the RHAI-12854 workaround (`lib/manifests/rhoai/upgrade-36-workaround.txt`); it is never executed automatically | `--json`, `--print-workaround`, `-h` |
| `install-rhoai-35.sh` | Full RHOAI 3.5 install (EUS; OGX, MCP Lifecycle Op, RHCL 1.4.1+, aigateway.modelsAsAService) | `--skip-prerequisites`, `--skip-rhcl`, `--skip-maas`, `--skip-node-scaling`, `--skip-maas-db`, `--no-llmd`, `--channel <ch>`, `--enable-vllm-maas`, `--enable-observability`, `--enable-tp-features`, `--enable-usage-logging`, `--deploy-grafana`, `--postgres-connection <url>`, `--domain <domain>`, `--timeout <s>` |
| `legacy/scripts/install-rhoai-34.sh` | **EOL (2026-11-16), moved out of `scripts/`.** Full RHOAI 3.4 install; requires `--i-know-eol`. RHOAI 3.3 (EOL 2026-10-05) installer was removed. See [`legacy/README.md`](../legacy/README.md) | `--i-know-eol`, plus the 3.4 install flags |
| `install-rhoai-minimal.sh` | Minimal RHOAI install — choose operators interactively (no MaaS/llm-d). Does not support 3.6 (prints a message; use `install-rhoai-36.sh`) | `--minimal`, `--full`, `--with-kueue`, `--with-llmd` |
| `openshift-installer-master.sh` | All-in-one OpenShift cluster installation on AWS (VPC, install-config, bootstrap) | *(interactive — prompts for cluster name, domain, region, instance types, VPC, SSH key, pull secret)* |

## 2. MaaS Infrastructure

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `setup-maas.sh` | Phased MaaS platform setup: RHCL → Gateway → PostgreSQL → DSC (version-branched 3.4 vs 3.5 vs 3.6). `--rhoai-version 3.6` uses `lib/manifests/rhcl/rhcl-operator-36.yaml` (RHCL 1.5.x; warns on OCP < 4.20). On 3.5+ runs `ensure_kuadrant_not_fail_open` after `maas-default-gateway` is Programmed | `--from-phase <N>`, `--diagnose`, `--enable-redis`, `--enable-observability`, `--rhoai-version <3.4\|3.5\|3.6>` |
| `diagnose-maas.sh` | Check the BU guide's 11 post-upgrade issues; optionally auto-fix the safe ones. Check 2 PASSes migrated legacy ExternalModels (never delete one without `--cascade=orphan`, RHAI-135116) and adds record `external-provider-secret-label` (FAIL Medium when an ExternalProvider secret lacks `inference.llm-d.ai/ipp-managed`; MaaSModelRef can still show Ready; `--fix` applies the label). On 3.6, absent payload-processing (IPP) is INFO (Praxis replaces IPP on fresh 3.6); new check `kuadrant-missing-dependency` (FAIL with a remedy hint when the Kuadrant Ready reason is MissingDependency) | `--fix`, `--json` |
| `verify-maas.sh` | 6-phase E2E verification (infra health → simulator deploy → API → auth → rate limit → cleanup) | `--no-cleanup`, `--cleanup-only` |
| `cleanup-maas.sh` | Reverse-order MaaS teardown (models → external models → OIDC → platform → gateway → operators). Removes generated external models by label `rhoai-toolkit.io/external-model` / `rhoai-toolkit.io/external-provider` | `--dry-run`, `--yes`, `--keep-operators`, `--from-phase <N>` |
| `setup-maas-oidc.sh` | Deploy demo Keycloak + configure external OIDC on MaaS tenant (or BYO IdP) | `--configure-only`, `--client-id <id>`, `--issuer-url <url>`, `--ttl <s>`, `--cleanup`, `--test` |
| `fix-kuadrant-istio.sh` | Fix Kuadrant "MissingDependency" for Istio (approve Service Mesh InstallPlans, create Istio/IstioCNI, restart) | *(no flags — fully automatic)* |
| `setup-llmd.sh` | Set up llm-d prerequisites: GatewayClass, Gateway, LeaderWorkerSetOperator | *(no flags)* |
| `enable-dashboard-features.sh` | Enable Model Registry, GenAI Studio, Model Catalog, MaaS, LMEval dashboard flags | *(no flags — applies a manifest)* |

## 3. Model Deployment

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `deploy-maas-model.sh` | Deploy a model from `lib/manifests/maas/models/{model}/` via Kustomize with GPU auto-detection (`--model auto` picks the model from the GPU VRAM on cluster nodes) | `--model <name\|auto>`, `-n <namespace>`, `--delete`, `--disconnected-registry <host>`; env: `RHOAI_VLLM_IMAGE` / `RHOAI_VLLM_IMAGE_CUDA` (pin the GPU image), `RHOAI_VLLM_IMAGE_CPU` (CPU model). GPU models (qwen3-8b, gemma, granite-tiny-gpu, gpt-oss-20b) pin no image and follow RHOAI's LLMInferenceServiceConfig, so an RHOAI upgrade rolls them; setting the override adds the `lib/manifests/maas/components/vllm-image` kustomize Component. The CPU model qwen3-06b always gets the resolved CPU image; simulator models are untouched |
| `deploy-external-model.sh` | Dynamic external model through the MaaS gateway (RHOAI 3.5, TP; also `--rhoai-version 3.6`): renders ExternalProvider, ExternalModel, MaaSModelRef, MaaSSubscription and MaaSAuthPolicy from flags or interactive prompts using `lib/manifests/maas/external-models/generic/*.yaml.tmpl`; presets in `lib/manifests/maas/external-models/presets/{openai,gemini,bedrock,anthropic,openrouter}.conf`. Legacy `--provider openai\|gemini\|bedrock` still works (parity with the static manifests enforced by `tests/test-external-model-render.sh`). Only port 443/TLS. Warnings: non-`openai-chat` formats are not metered by MaaS token limits; `--api-format messages` enables `x-api-key` cluster-wide. The OpenRouter preset path `/api/v1/chat/completions` was verified live through MaaS on RHOAI 3.5.4 (2026-12-03); `/v1/chat/completions` returns 404. On 3.6: `--auth-type oauth2\|sigv4` (Bedrock, Vertex presets) is blocked on exactly RHOAI 3.6.0 unless `--force` (RHAI-153741; only `apikey`/bearer work on 3.6.0), a warning is printed when the patch version is unknown, and the output notes that the dashboard `externalModels` flag is frozen (RHAI-151180) instead of suggesting to enable it. | `--provider\|--preset <name>`, `--name`, `--provider-type`, `--endpoint <host>`, `--path`, `--api-format <openai-chat\|messages\|openai-responses\|vertex-messages>`, `--target-model`, `--token-limit <N/W>` (repeatable; window `s\|m\|h`, 1-9999, e.g. `24h` not `1d`), `--group/--user`, `--auth-group/--auth-user`, `--priority`, `--skip-governance`, `--api-key-file <file>` (or env `EXTERNAL_MODEL_API_KEY`, or hidden prompt; `--api-key` deprecated, visible in process list), `--auth-type <apikey\|simple\|sigv4\|oauth2>` (non-apikey: bring your own `--secret-name`), `--dry-run [--output-dir <dir>]`, `--rhoai-version`, `--list-providers`, `--delete [--keep-provider]`, `--yes`, `--force`. Make target: `make deploy-external-model ARGS='...'` |
| `deploy-llmd-model.sh` | Interactive model deployment — auto-detects runtimes, catalogs models, configures resources | *(interactive — no CLI flags)* |
| `serve-model.sh` | Deploy model from S3/PVC/OCI with vLLM or vLLM-Omni runtime | `<mode> <name> <model_path> [extra_vllm_args]`; env: `NAMESPACE`, `RUNTIME=vllm\|omni`, `MAAS_PUBLISH=true` |
| `download-model.sh` | Download HuggingFace model(s) to S3 (MinIO/SeaweedFS) or PVC | `<s3\|pvc> <model1> [model2…]`; env: `HF_TOKEN`, `NAMESPACE`, `MINIO_NAMESPACE`, `BUCKET_NAME` |
| `add-model-to-playground.sh` | Add a deployed model endpoint to the GenAI Playground (LlamaStack or OGX) | `-n <namespace>`, `-m <model>`, `-t <max-tokens>`, `--tls-verify`, `--api-token <token>`, `--skip-config` |
| `add-serving-runtime.sh` | Add/manage custom serving runtimes (vLLM community, vLLM-Omni, Red Hat vLLM). `vllm-redhat` without `--version` renders the RHOAI-bundled image (resolver in `lib/functions/vllm-image.sh`); `--version X` renders `registry.redhat.io/rhaii/vllm-cuda-rhel9:X`. `vllm-omni` without `--version` uses the RHOAI-bundled omni image when RHOAI ships one, else community `vllm/vllm-omni:v0.18.0`; `--version X` uses `vllm/vllm-omni:X`. Runtimes carry the template labels/annotations copied from the matching RHOAI Template. Apply mode deletes and recreates an existing runtime; to update in place use `--export file.yaml` then `oc apply -f file.yaml` | `--preset <omni\|vllm-community\|vllm-redhat>`, `--print`, `--list`, `--export-all <dir>`, `--export <file>`, `-n <ns>`, `--version <tag>` |
| `deploy-qwen3-4b-with-tools.sh` | Deploy Qwen3-4B with tool calling enabled via YAML (hermes parser) | `<namespace>` (positional) |
| `deploy-simulator-model.sh` | **Deprecated** wrapper → forwards to `deploy-maas-model.sh --model simulator` | `-n <namespace>`, `--delete` |
| `deploy-nim.sh` | Full NVIDIA NIM platform setup + model deployment (NGC creds, dashboard, monitoring) | `-n <namespace>`, `--ngc-key <key>`, `--model <preset>`, `--gpu-count <N>`, `--skip-platform`, `--deploy-grafana`, `--delete` |
| `deploy-nemo-guardrails.sh` | Thin wrapper → `demo/nemo-guardrails-demo/deploy.sh` | `[namespace]`, `--selfcheck`, `--model-url`, `--model-name`, `--delete`, `--eval` (labelled evaluation on CR `nemo-eval`), `--config ID[,ID]`, `--fail-closed`, `--eval-target NAME`, `--eval-out DIR`, `--no-llm` |
| `deploy-guardrails.sh` | Deploy TrustyAI Guardrails Orchestrator (PII detection, safety filters). Exits on RHOAI 3.6 (FMS Guardrails removed); use `deploy-nemo-guardrails.sh` | `[namespace]` (positional, interactive) |
| `deploy-university-safeguard-demo.sh` | Thin wrapper → `demo/university-safeguard-demo/deploy.sh` | `-n <namespace>`, `--delete` |
| `manage-model-catalog.sh` | Add/remove/list/rename entries in the RHOAI Model Catalog | `list`, `add`, `remove`, `rename`, `add-from-registry`, `apply` (or interactive menu) |

Hardware profiles: `deploy-maas-model.sh` ensures the model's profile exists before apply (`default-profile` for CPU models, `gpu-profile` for GPU models, created from `lib/manifests/rhoai/hardware-profile-{default,gpu}.yaml`) and sets the `opendatahub.io/hardware-profile-resource-version` annotation after, so the dashboard doesn't show "No hardware profile". `serve-model.sh` ensures `gpu-profile` exists (its templates previously named a nonexistent `nvidia-gpu`, which admission rejected). Helpers: `lib/functions/hardware-profile.sh` (`ensure_hardware_profile`, `hardware_profile_rv`, `resolve_model_hardware_profile <cpu\|gpu> <ns>`).

## 4. GPU & Hardware

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `create-gpu-machineset.sh` | Create a GPU MachineSet on AWS (g6e, p5, spot instances) | `--instance-type <type>`, `--spot`, `--spot-max-price <price>`, `--az <zone>`, `--replicas <N>`, `--volume-size <GB>`, `--dra` (dedicated DRA GPU node: MachineSet `*-gpu-dra-*`, label + taint `rhoai-toolkit.io/gpu-stack=dra`, skips ClusterPolicy auto-create; name lacks "gpu-worker" so the node-scheduler CronJob skips it and billing continues until scaled down; see `demo/dra-gpu-demo`), `--apply` |
| `manage-gpu-nodes.sh` | AWS EC2 stop/start GPU instances directly (preserves node identity, EBS, drivers) | `status\|stop\|start`, `--machineset <name>`, `--no-wait`, `--timeout <s>` |
| `create-hardware-profile.sh` | Create GPU HardwareProfile in a namespace (interactive — Kueue or Node scheduling) | `[namespace]` (positional, interactive) |
| `create-hardware-profile-in-namespace.sh` | Create GPU hardware profile from template in a specified namespace | `[namespace]` (positional) |
| `create-hardware-profile-quick.sh` | Quick pre-configured GPU profiles (small/medium/large) | `[namespace]`, `--all` |
| `create-project-hardware-profiles.sh` | Create all 3 hardware profile sizes (gpu, small-gpu, large-gpu) in a project namespace | `[namespace]` (positional) |
| `fix-hardware-profile.sh` | Fix hardware profile visibility in RHOAI dashboard (old API versions, missing labels) | *(interactive — no flags)* |
| `fix-dcgm-exporter-metrics.sh` | Pin every ClusterPolicy's dcgm-exporter to `4.6.1-4.8.4-distroless` when GPU Operator 26.7.3 (exporter 4.9, renamed metrics) blanks the RHOAI 3.5 GPU dashboards (RHAI-139289); only when the default exporter is >= 4.9.0, idempotent, never overrides a custom version without `--force`. Install paths only warn unless `DCGM_EXPORTER_PIN=true`. Refresh the console dashboard with `deploy-dashboards.sh --dashboard dcgm` | `--status`, `--revert`, `--dry-run`, `--force`, `-h` |
| `fix-feast-permissions.sh` | Re-apply the toolkit `permissions.py` on the Feast banking demo, then `feast apply` and `feast materialize 2025-01-01T00:00:00 <now>`. The operator keeps `/feast-data` on an emptyDir, so every Feast pod restart (node stop, cluster resume) reverts to the upstream permissions and an empty online store (TRK-038). Idempotent; re-run after each restart | `-n NS` (default `$FEAST_NS` or `feast-demo`), `--name NAME` (default `banking`), `--status` (read-only; exit 1 if upstream permissions active), `--no-materialize`, `-h` |
| `fix-gpu-resourceflavor.sh` | Fix Kueue ResourceFlavor tolerations for tainted GPU nodes | *(no flags — auto-detects and patches)* |
| `setup-gpu-scheduling.sh` | Auto-configure GPU scheduling: ResourceFlavor + ClusterQueue + HardwareProfile | `[namespace]` (positional) |

## 5. Diagnostics

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `diagnose-maas.sh` | (Also in MaaS) 11-issue MaaS post-upgrade triage + auto-fix | `--fix`, `--json` |
| `check-maas-security.sh` | Audit MaaSModelRefs for missing MaaSAuthPolicy/MaaSSubscription (ungoverned models) | *(no flags)* |
| `check-pending-installplans.sh` | Find and optionally approve all pending OLM InstallPlans across namespaces | *(no flags — optionally offers approval)* |
| `check-operator-install-status.sh` | Wait for an operator subscription to be fully installed (InstallPlan → CSV Succeeded) | `<subscription-name> <namespace> [timeout]` (positional) |
| `check-aws-prerequisites.sh` | Validate AWS environment before OpenShift install (CLI, Route53, quotas, SSH) | *(no flags)* |
| `diagnose-aws-credentials.sh` | Comprehensive AWS credentials diagnostic (env vars, config files, STS, profiles) | *(no flags)* |
| `approve-csrs.sh` | Approve pending Certificate Signing Requests (new nodes, node reboots) | `--auto`, `--watch` |

## 6. Cleanup

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `cleanup-all.sh` | Destroy OpenShift cluster + clean up ALL AWS resources (VPCs, EIPs, NAT GWs, etc.) | `--local-only` / `-l`, or interactive menu |
| `cleanup-maas.sh` | (Also in MaaS) Reverse-order MaaS teardown | `--dry-run`, `--yes`, `--keep-operators`, `--from-phase <N>` |

## 7. Security / Access

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `create-restricted-client-admin.sh` | cluster-admin for a client that can't mutate Machine API / delete Nodes (ValidatingAdmissionPolicy) | `--client-user <name>`, `--client-password <pw>`, `--owner-user <name>`, `--owner-group <name>`, `--idp-name <name>`, `--test`, `--remove` |
| `check-maas-security.sh` | (Also in Diagnostics) Audit ungoverned MaaS models | *(no flags)* |
| `scan-for-secrets.sh` | Scan repo for exposed AWS keys, passwords, private keys; check .gitignore | *(no flags)* |
| `install-pre-commit-hook.sh` | Install git pre-commit hook that blocks commits containing sensitive data | *(interactive — install/uninstall/status)* |
| `setup-letsencrypt-tls.sh` | Automated TLS certificate setup: Let's Encrypt (Route53 DNS-01) or self-signed | `letsencrypt`, `selfsigned`, `status`, `check-gateways`, `fix-gateways`, `--non-interactive`, `--email <email>` |

## 8. Observability

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `deploy-dashboards.sh` | Deploy GPU (DCGM) and vLLM monitoring dashboards to Observe tab or Grafana | `--method native\|grafana`, `--dashboard all\|dcgm\|vllm\|vllm-advanced`, `--delete` |

## 9. Storage

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `manage-storage.sh` | **General-purpose S3 storage CLI** — deploy, bucket CRUD, data connections, cluster-wide status | Subcommands: `deploy`, `status`, `info`, `bucket create\|list\|delete\|ls`, `connect`, `delete`. See `--help` for each. |
| `setup-model-storage.sh` | Deploy S3-compatible storage (SeaweedFS/Ceph-RGW/MinIO) + RHOAI data connection (model-focused convenience wrapper) | `--backend seaweedfs\|ceph-rgw\|minio`, `-n <namespace>`, `-b <bucket>`, `--storage-size <size>`, `--access-key`, `--secret-key`, `--skip-data-connection`, `--data-connection-ns <ns>` |

## 10. Utility

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `manage-kubeconfig.sh` | Interactive kubeconfig management (show, clear, set, logout) | `--show`, `--clear`, `--set`, `--logout` |
| `refresh-aws-credentials.sh` | Prompt-based AWS credentials refresh for demo platforms with temporary creds | *(interactive — prompts for key/secret/token)* |
| `setup-users.sh` | Create demo users (htpasswd), organize into groups, optionally create MaaS subscriptions | `--num-users <N>`, `--admin-group <name>`, `--user-group <name>`, `--password <pw>`, `--create-subscription`, `--model-name <name>`, `--model-namespace <ns>` |
| `clone-toolkit-in-workbenches.sh` | Retry the rhoai-toolkit git clone in workbench pods that weren't Running at deploy time | `-n <ns1,ns2>`, `--all-ns` |
| `refresh-notebook-env.sh` | Re-detect model endpoints and update workbench notebook-env ConfigMaps | `<namespace>`, `--all`, `--list` |
| `setup-mcp-servers.sh` | Configure MCP (Model Context Protocol) servers for GenAI Playground (GitHub, K8s, Brave, etc.). Renders version-gated templates `lib/manifests/mcp/mcpserver-{openshift,custom}-{35,36}.yaml.tmpl` (3.6 uses the `mcp.x-k8s.io/v1beta1` MCPServer storage shape); the OpenShift server enables the `observability/metrics` toolset; waits for the MCPServer `Available` condition | *(interactive — prompts for server selection and API keys; `--non-interactive` also supported)* |
| `manage-mcp-servers.sh` | Deploy/register/status/tools for MCP server pods (AI Asset + LlamaStack registration) | `deploy <name>`, `register <name>`, `status`, `tools` (or interactive menu) |

## 11. Orchestration

| Script | Purpose | Key Flags |
|--------|---------|-----------|
| `integrated-workflow-v2.sh` | End-to-end orchestration: OpenShift cluster → GPU nodes → RHOAI → Playground + dashboard | `--skip-openshift`, `--skip-gpu`, `--skip-rhoai` |
| `deploy-demo-environment.sh` | Deploy all demo components on an existing RHOAI 3.4+ cluster (17 components; interactive, so pipe `yes ''` for unattended runs; `feast` deploys to `FEAST_NAMESPACE`, default `feast-demo`) | `--skip-core`, `--components <list>`, `--exclude <list>`, `--model <name>`, `--list`, `--status` |
| `setup-node-scheduler.sh` | CronJob-based worker/GPU node scheduling (8 AM up, 6 PM down, Mon-Fri, Asia/Singapore) | `--trigger up\|down`, `--extend <duration>`, `--hold-status`, `--cancel-hold`, `--status`, `--remove` |
| `deploy-external-demo.sh` | Deploy a demo hosted in its own repo, pinned by tag + commit SHA in `lib/external-demos.conf`. Clones into a temp dir (removed on exit), validates `demo.yaml`, gates on RHOAI version, checks prerequisites (DSC component / operator / required input = FAIL, GPU = WARN), runs the demo's own entrypoint and records ConfigMap `external-demo-<name>`. Tag must resolve to the registry SHA or the run stops with `SHA mismatch`. `--cleanup` uses the commit recorded in the ConfigMap. `--dry-run` makes no `oc` calls, runs the entrypoint with `DEMO_DRY_RUN=true` and prints the ConfigMap on stdout. Also `./rhoai-toolkit.sh deploy demo external ...` / `deploy demo <name>`. See [EXTERNAL-DEMOS.md](../docs/guides/EXTERNAL-DEMOS.md) | `<name>`, `--list`, `--verify`, `--cleanup`, `-n <ns>`, `--rhoai-version <X.Y>`, `--dry-run`, `--skip-prereqs`, `--ref <ref> --allow-unpinned`, `--keep-tmp`, `-- <entrypoint args>` |

---

## Typical Usage Flows

### Fresh Installation (Recommended)
```bash
./scripts/install-rhoai-36.sh               # Full RHOAI 3.6 install (install-rhoai-35.sh for 3.5 EUS)
./scripts/create-gpu-machineset.sh           # Add GPU nodes
./scripts/deploy-maas-model.sh --model auto  # Deploy a model
```

### Existing Cluster — Add MaaS
```bash
./scripts/setup-maas.sh                      # RHCL + Gateway + PostgreSQL + DSC
./scripts/deploy-maas-model.sh --model simulator   # Verify with simulator
./scripts/verify-maas.sh                     # E2E verification
```

### Demo Environment
```bash
./scripts/deploy-demo-environment.sh --skip-core --list   # See components
./scripts/deploy-demo-environment.sh --skip-core           # Deploy all
```

### Cleanup
```bash
./scripts/cleanup-maas.sh --dry-run          # Preview MaaS teardown
./scripts/cleanup-all.sh                     # Full cluster + AWS cleanup
```

## Notes

- All scripts are idempotent (safe to run repeatedly)
- Scripts check for existing resources before creating
- Most scripts require `oc login` to an OpenShift cluster
- Run from the repository root directory
- Workstation YAML tooling: scripts that edit YAML (autorag-demo `deploy.sh`, `lib/functions/model-catalog.sh` remove) need either `python3` with PyYAML or mikefarah `yq` v4; `demo/lightspeed-demo/deploy.sh` needs only `jq`. Helpers are in `lib/utils/os-compat.sh` (`find_python_yaml`, `have_yq_v4`, `require_yaml_tool`). `TOOLKIT_PYTHON=<path to python>` selects the interpreter (tried first, then `python3`, `/usr/bin/python3`, `/usr/libexec/platform-python`; override the list with `TOOLKIT_PYTHON_CANDIDATES`). Install with `python3 -m pip install --user pyyaml`, a venv plus `export TOOLKIT_PYTHON=~/.venvs/toolkit/bin/python`, or `brew install yq`
- Offline test: `tests/test-lib-regressions.sh` (112 assertions, run with `/bin/bash`)
- Offline test: `tests/test-external-model-render.sh` (59 tests; renders `deploy-external-model.sh` output and checks parity with the static external-model manifests)
- Offline test: `tests/test-external-demos.sh` (run with `KUBECONFIG=/dev/null`; builds local git repos and a stub `oc` to test `deploy-external-demo.sh`)
- See `docs/TROUBLESHOOTING.md` for common issues
