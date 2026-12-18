# What's New in RHOAI 3.6 — Deployment-Relevant Changes

This document covers the changes between RHOAI 3.5 and 3.6 that affect installation,
deployment, or day-2 operations for toolkit users. It is organized by severity — read the
HIGH items first if you are upgrading an existing 3.5 deployment or writing automation.

> **Automated install:** `scripts/install-rhoai-36.sh` (make target `setup-rhoai-36`).
> **Upgrade check:** `scripts/preflight-rhoai-36-upgrade.sh` (read-only).
> **Official docs:** https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/ (the docs slug changed to `red_hat_openshift_ai`)
> **Official release notes:** <https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/whats_new-red_hat_openshift_ai_3_6_release_notes>
>
> Most items were confirmed on a live 3.6.0 cluster (see [Verified on a Live Cluster](#verified-on-a-live-cluster-2026-12-17)). The unresolved ones are listed at the end.

---

## Table of Contents

- [Release and Lifecycle](#release-and-lifecycle)
- [HIGH: DataScienceCluster v3](#high-datasciencecluster-v3)
- [HIGH: Install and Upgrade](#high-install-and-upgrade)
- [HIGH: Dashboard Flags](#high-dashboard-flags)
- [HIGH: MaaS and RHCL](#high-maas-and-rhcl)
- [MEDIUM: Removed and Deprecated](#medium-removed-and-deprecated)
- [Known Issues on 3.6.0](#known-issues-on-360)
- [Documentation Conflicts](#documentation-conflicts)
- [Verified on a Live Cluster (2026-12-17)](#verified-on-a-live-cluster-2026-12-17)
- [To Verify on a Live Cluster](#to-verify-on-a-live-cluster)

---

## Release and Lifecycle

| Item | Value |
|------|-------|
| 3.6.0 GA | 2026-12-16 |
| OLM channels | `stable-3.6` (toolkit default), `stable-3.x` (the toolkit routes it to 3.6; it will move to 3.7 later) |
| Other channels | `fast-3.x` frozen at 3.3.1; `beta` = 3.6.0-ea.2 |
| Upgrade path | From 3.5.3+ only (bundle skipRange `>=3.5.3 <3.6.0`). On an older 3.5.x, upgrade to the latest 3.5 first |
| OCP validated by the toolkit | 4.19.9–4.22 (llm-d needs 4.20+; RHCL 1.5 needs 4.20+, so `setup-maas.sh` warns on 4.19) |
| Supported Configurations article | Not published yet (confirm later) |

Toolkit support by release:

| RHOAI | Status | Installer |
|-------|--------|-----------|
| 3.6 | Current, recommended | `scripts/install-rhoai-36.sh` |
| 3.5 | EUS (full support to 2027-03-29, EUS to 2028-02-28) | `scripts/install-rhoai-35.sh` |
| 3.4 | EOL 2026-11-16 | `legacy/scripts/install-rhoai-34.sh` (needs `--i-know-eol`) |
| 3.3 | EOL 2026-10-05 | Removed (`install-rhoai-33.sh` and `datasciencecluster-v3.yaml` deleted) |

`scripts/install-rhoai-minimal.sh` does not support 3.6; it prints a message pointing to
`install-rhoai-36.sh`.

---

## HIGH: DataScienceCluster v3

`datasciencecluster.opendatahub.io/v3` is the storage version. v2 is still served
(deprecated, converted by a webhook); v1 is no longer served. The toolkit manifest is
`lib/manifests/rhoai/datasciencecluster-v3-36.yaml`.

> The toolkit's older `datasciencecluster-v3-34` / `-v3-35` file names were labels; those
> manifests use apiVersion `v2`. Only `datasciencecluster-v3-36.yaml` is real v3.

### v2 → v3 field mapping

| v2 (3.5) | v3 (3.6) |
|----------|----------|
| `dashboard.managementState` | `dashboard.standard.managementState` |
| `maasConsumerPortal` | `dashboard.maasPortal` |
| `modelregistry` (`registriesNamespace`) | `aiHub` (`instancesNamespace`; default `rhoai-model-registries`; immutable while Managed) |
| `feastoperator` | `data.featureStore` (plus `data.dataRegistry`, TP). `data` has no `managementState` |
| `kserve.modelsAsService` | `aigateway.modelsAsAService` |
| `trainingoperator` | Removed. Use Trainer v2 |
| `llamastackoperator` | Removed. Use `ogx` |
| `kserve.wva` | Removed |
| `kserve.defaultDeploymentMode` | Not in the schema |

### Renamed status conditions

| Condition | Tracks |
|-----------|--------|
| `AIHubReady` | AI Hub (was Model Registry) |
| `DataReady` | `data` component (Feast feature store) |
| `MaaSPortalAvailable` | MaaS portal |

`DashboardReady` still exists. The 3.6.0 DSC also reports `DatabaseServiceReady`, `OGXReady`,
`MLflowOperatorReady` and `ModelsAsAServiceReady`.

### Toolkit helpers

`lib/utils/rhoai-version.sh` (and `demo/lib/rhoai-detect.sh`) provide `rhoai_version_ge X.Y`
and `is_rhoai_36_or_higher`. DSC helpers `dsc_component_path`, `dsc_component_state`,
`dsc_set_component_state` and `dsc_condition_name` take logical names (dashboard,
modelregistry, feast, maas, llamastack, trainingoperator) and map them to v2 or v3 paths by
version. `model-registry.sh` and `feast.sh` use them (3.6: `aiHub`, `data.featureStore`,
`AIHubReady` wait).

---

## HIGH: Install and Upgrade

### Fresh install

```bash
./scripts/install-rhoai-36.sh          # or: make setup-rhoai-36
./rhoai-toolkit.sh install rhoai-36    # CLI form; the menu marks 3.6 Recommended and 3.5 EUS
```

`install-rhoai-36.sh` takes the same flags as `install-rhoai-35.sh` plus `--upgrade-ack`.
Default channel is `stable-3.6` (`--channel stable-3.x` also resolves to 3.6). It waits for the
DSC CRD to serve v3 before creating the DSC.
`get_rhoai_channel` prefers `stable-3.x` over `fast-3.x`.

### Upgrade from 3.5

Run the preflight first. It is read-only and exits non-zero on blockers.

```bash
./scripts/preflight-rhoai-36-upgrade.sh                    # human-readable
./scripts/preflight-rhoai-36-upgrade.sh --json             # machine-readable
./scripts/preflight-rhoai-36-upgrade.sh --print-workaround # print the RHAI-12854 workaround only
```

| Check | Blocker when |
|-------|--------------|
| Installed CSV | Older than 3.5.3 |
| DSC `trainingoperator`, `kserve.wva` | Managed |
| DSC CRD `storedVersions` | Contains `v1`. Remedy printed: `rhai-cli migrate run --migration dsc.storage-version.migrate` (image `registry.redhat.io/rhoai/rhai-cli-rhel9:v3.6`) |
| `kserve.modelsAsService` | Managed (migrate to `aigateway.modelsAsAService` first) |
| Dashboard / Feast / Model Registry states | Not a blocker; recorded so they can be restored |

`install-rhoai-36.sh` refuses to run over an existing 3.5.x install unless `--upgrade-ack` is
given; it runs the preflight first.

### RHAI-12854 workaround

The 3.5 → 3.6 OLM upgrade can reset the DSC dashboard, feast and modelregistry components to
`Removed`. The workaround (`lib/manifests/rhoai/upgrade-36-workaround.txt`, printed by
`--print-workaround`; never executed automatically):

1. Scale `rhods-operator` (namespace `redhat-ods-operator`) to 0 before approving the 3.6 InstallPlan.
2. Approve the InstallPlan.
3. Scale the operator back up after the new CSV installs.
4. Restore the DSC component states recorded by the preflight.

---

## HIGH: Dashboard Flags

Toolkit manifests: `lib/manifests/rhoai/odh-dashboard-config-36-{base,tp,observability}.yaml`.
Unlike 3.5, the patches **stack**: base is always applied, `--enable-tp-features` adds the TP
patch, `--enable-observability` adds the observability patch (in 3.5 they replaced each other).

| Flag | 3.6 status | Notes |
|------|-----------|-------|
| `genAiStudio` | GA, default on | |
| `automl` | GA, default on | |
| `autorag` | GA, default on | TP-era runs and configurations are not reusable |
| `promptManagement` | GA, default on | |
| `nimWizard` | GA, default on | |
| `llmGatewayField` | Default true, still TP | |
| `skillRegistry` | TP, default off | |
| `genAiImageUpload` | TP, default off | |
| `genAiAudioUpload` | TP, default off | |
| `genAiAgentDeployment` | TP, default off | |
| `genAiMcpRegistryServers` | TP, default off | |
| `modelCapabilities` | TP, default off | |
| `inferencePriorityField` | TP, default off | |
| `dataRegistry` | TP, default off | |
| `dataConnectHub` | Developer Preview (UI labels "Connections" Dev Preview), default off | Not set by the toolkit |
| `hardwareProfileDRA` | TP, default off | Pairs with `HardwareProfile.spec.dra`. The toolkit does not use it yet |
| `externalVectorStores` | Moved TP → Developer Preview | Not set by the toolkit on 3.6 |
| `workbenchesV2` | Dev-only | Not set |
| `connectionTest` | **Removed** from the CRD | Writing it is rejected |
| `externalModels` | **Deprecated, frozen** | Writing it makes CEL reject the whole patch (RHAI-151180). The toolkit never writes it on 3.6 |
| `maasAuthPolicies` | Unused | Rejected since 3.5 |

`OdhDashboardConfig` is planned to be replaced by `DashboardSettings` (deprecation notice
expected in 3.7).

---

## HIGH: MaaS and RHCL

- **RHCL 1.5.x.** Manifest `lib/manifests/rhcl/rhcl-operator-36.yaml` (channel `stable-1.5`, because plain `stable` still resolves to RHCL 1.4.x;
  `>=1.5.1` recommended). The operator gets memory limit 2Gi / request 512Mi through the
  Subscription config. RHCL 1.5 needs OCP 4.20+. Checked on a 3.6 test cluster (2026-12-17): `stable` → 1.4.3,
  `stable-1.4` → 1.4.6, `stable-1.5` → 1.5.2.
- **Fail-open guard.** If the Kuadrant operator starts before Authorino, Limitador or the
  Gateway provider, RHCL fails open: endpoints accept unauthenticated requests (release-notes
  known issue, RHCL 1.4.3 / 1.5.0). `ensure_kuadrant_not_fail_open` (in
  `lib/functions/rhcl-install.sh`) runs after `maas-default-gateway` is Programmed. If the
  Kuadrant Ready reason is `MissingDependency` it restarts the pods
  `-l app=kuadrant,control-plane=controller-manager` once and re-checks. It also warns if more
  than one Kuadrant CR exists (RHCL 1.5 requires exactly one). It runs on 3.5+ from
  `setup-maas.sh` and `install-rhoai-36.sh`. `rhcl_operator_namespace` returns the operator
  namespace (`openshift-operators` on 3.5+) and `restart_kuadrant_operator` uses it.
- **`setup-maas.sh --rhoai-version 3.6`** uses `rhcl-operator-36.yaml` and warns on OCP < 4.20.
- **External models.** `deploy-external-model.sh --rhoai-version 3.6`: ExternalProvider auth
  `oauth2` / `sigv4` (Bedrock, Vertex presets) is blocked on exactly 3.6.0 unless `--force`
  (RHAI-153741; only `apikey`/bearer work). It warns when the patch version is unknown. On 3.6
  it prints the frozen-`externalModels`-flag note instead of suggesting to enable it.
  Legacy `maas.opendatahub.io` ExternalModel creation is denied; use `inference.opendatahub.io`
  ExternalProvider / ExternalModel.
- **Subscription windows** no longer accept `d`; use `24h`.
- **`diagnose-maas.sh`:** missing payload-processing (IPP) on 3.6 is INFO (Praxis replaces IPP
  on fresh 3.6). New check `kuadrant-missing-dependency` (FAIL with a remedy hint).
- **Token limits** are not enforced on `/v1/messages` and `/v1/responses`.
- **MCP servers.** `MCPServer` storage on 3.6 is `mcp.x-k8s.io/v1beta1`, with storage items
  `{path, permissions, source{type: ConfigMap, configMap}}`. `setup-mcp-servers.sh` renders
  `lib/manifests/mcp/mcpserver-{openshift,custom}-{35,36}.yaml.tmpl` by version and waits for the
  `Available` condition. The floating `openshift-mcp-server-rhel9:0.4` image renamed toolset
  `observability` to `observability/{logs,metrics,otelcol,traces}`; the toolkit uses
  `observability/metrics` on 3.5 and 3.6.

---

## MEDIUM: Removed and Deprecated

| Feature | Status in 3.6 | Toolkit behaviour |
|---------|---------------|-------------------|
| FMS Guardrails | Removed | `scripts/deploy-guardrails.sh` and `demo/lemonade-trustyai-demo/deploy.sh` exit on 3.6 and point to `scripts/deploy-nemo-guardrails.sh`; `demo/agentic-platform-demo/deploy/07-guardrails.yaml` has a header note |
| NeMo `spec.MCPGatewayConfig` | Removed | |
| Training Operator (`trainingoperator`) | Removed from DSC | Use Trainer v2 |
| `llamastackoperator` | Removed from DSC | Use `ogx` |
| `kserve.wva` | Removed from DSC | |
| Intel Gaudi | Deprecated (removal planned 3.7) | |

---

## Known Issues on 3.6.0

| ID | Issue | Action |
|----|-------|--------|
| RHAI-12854 | 3.5 → 3.6 OLM upgrade can reset DSC dashboard / feast / modelregistry to `Removed` | `preflight-rhoai-36-upgrade.sh --print-workaround` |
| RHAI-151180 | `externalModels` in a dashboard patch: the whole patch is rejected | Remove the key. The toolkit does not write it on 3.6 |
| RHCL fail-open (RN known issue, RHCL 1.4.3 / 1.5.0) | Endpoints accept unauthenticated requests if the kuadrant operator started before its dependencies | Automated by `ensure_kuadrant_not_fail_open` |
| RHAI-153741 | ExternalProvider `oauth2` / `sigv4` (Bedrock, Vertex) fail to reconcile on 3.6.0 | Use `apikey`/bearer, or `--force` to render anyway |
| RHAI-151963 | Any AIGuardrail on a tenant/subscription makes its ExternalModels return 401/403 | Do not attach guardrails to tenants serving ExternalModels |
| RHAI-147650 | istiod (OSSM 1.30.4) crashes with more than one model on the MaaS gateway; new LLMInferenceServices stay `HTTPRoutesNotReady` | No workaround. Affects multi-model MaaS demos |
| RHAI-139289 | DCGM metric rename not fixed in 3.6.0 | The dcgm-exporter pin workaround still applies (`scripts/fix-dcgm-exporter-metrics.sh`) |
| RHAI-59434 | AIHub `CatalogStartupFailed` in restricted networks after upgrade | |
| RHAI-23193 | Tempo trace export on port 4317 fails | Patch the Service to add port 4317 → targetPort `grpc-public` |
| RHAI-51283 | `uv` removed from the 3.6 CUDA training image (GRPO LoRA example fails) | |
| OGX `externalAccess` (no ID) | The 3.6 OGX operator requires `hostname` and `tls.secretName` when `spec.network.externalAccess.enabled=true` (CEL) | The autorag OGXServer no longer enables `externalAccess`; the demo uses the internal service |
| OGX `distribution.name` (TRK-056) | `rh-dev` is deprecated; use `rh` | Not changed yet in the toolkit |
| NeMo Guardrails route root (no ID) | The route `/` returns 404 on 3.6 (401 on 3.5). Expected; API paths (`/v1/...`) still return 401 without auth | toolkit-ops route checks probe `/v1/rails/configs` |

---

## Documentation Conflicts

- The 3.6 install guide's default DSC is still v2, while the release notes show v3. The
  toolkit follows the release notes.
- The MaaS guides still say to set `externalModels` to true, which contradicts the frozen flag.
  The toolkit does not set it.
- The "Enable MaaS" page says `kserve.modelsAsService` works through 3.6, while the release
  notes say to migrate before upgrading. The preflight treats it as a blocker.

---

## Verified on a Live Cluster (2026-12-17)

Tested on RHOAI 3.6.0 on OCP 4.22.25 (3x g6e.xlarge, L40S GPUs).

**Platform**

- OLM channels: `rhods-operator` default `stable-3.x` → 3.6.0; `stable-3.6` → 3.6.0; `stable-3.5` → 3.5.6.
- RHCL channels: `stable` → 1.4.3, `stable-1.4` → 1.4.6, `stable-1.5` → 1.5.2. The toolkit subscribes `stable-1.5` (1.5.2 installed).
- DSC CRD: v2 served (deprecated); v3 served and storage. `databaseservice` is a DSC v3 component (`Managed` or `Removed`, default `Removed`); the toolkit leaves it unset. v3 also has `aigateway.batchGateway`, `kserve.enableLLMInferenceServiceTLS` and `kserve.enableLLMInferenceServiceConsoleDashboards`.
- Stale v2 keys in a v3 DSC are silently pruned (no error). The 3.2–3.4 DSC manifests are rejected (`kserve.modelsAsService` "cannot re-enable once Removed").
- Conditions present: `DashboardReady`, `AIHubReady`, `DataReady`, `MaaSPortalAvailable`, `DatabaseServiceReady`, `OGXReady`, `MLflowOperatorReady`, `ModelsAsAServiceReady`.
- Dashboard shows "Welcome to OpenShift AI 3.6". Nav labels: AutoRAG, AutoML, Playground and Prompts have no label; Skills and Evaluations are "Tech Preview"; Agents and Connections are "Dev Preview". `dataConnectHub` ("Connections") is Developer Preview, not TP, so it is no longer in the toolkit's TP set.
- toolkit-ops platform checks on a fresh 3.6 install: 73 PASS / 0 FAIL. `verify-maas.sh`: all checks pass (401 without a token, 403 with a bad token, 429 on rate limit).

**Demos (core set)**

| Demo | Result | Notes |
|------|--------|-------|
| pipeline | PASS | |
| feast / banking | PASS | Run `fix-feast-permissions.sh` after the TRK-038 restart |
| maas-ratelimit | PASS | 429 past 100 tokens / 1m |
| open-webui | PASS | |
| nemo-guardrails | PASS | PII blocked, 401 without auth, eval errors=0 |
| financial-loan | PASS | Model Registry via aiHub accepts the workbench SA token; the predictive model needs a notebook run |
| autorag | PASS | After the OGX `externalAccess` fix; OGX lists bge-m3 and gpt-oss-20b |
| mlflow-tracing | PASS | 37-span distributed trace |
| lmeval | PARTIAL | EvalHub and the model are Ready; LMEvalJob benchmarks fail offline (templates lack `allowOnline`, DSC `permitOnline=deny`) |
| lightspeed | SKIPPED | OpenShift Lightspeed operator not installed (the toolkit does not install it) |

The core run used 3 GPUs: one each for the shared MaaS model, the financial-loan workbench and the lmeval model.

---

## To Verify on a Live Cluster

- OCP support window (Supported Configurations article not published) and the MCP Lifecycle Operator OCP requirement.
- Upgrade-path behaviour (3.5.3+ → 3.6, RHAI-12854 workaround) on an upgraded cluster; the checks above ran on a fresh install.
- `aiHub` `instancesNamespace` immutability on upgraded clusters.
- DSC-installed OSSM 3 / Limitador versus the toolkit's `servicemesh3` Subscription.
- OCP support window and the MCP Lifecycle Operator OCP requirement.
