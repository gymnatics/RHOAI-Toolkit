# OpenShift AI Installation Toolkit

A comprehensive toolkit for installing and configuring **OpenShift** with **Red Hat OpenShift AI (RHOAI) 3.x** on AWS, including GPU support, Model as a Service (MaaS), and GenAI capabilities.

> **Latest:** RHOAI 3.6 is now supported (GA 2026-12-16) via [`scripts/install-rhoai-36.sh`](scripts/install-rhoai-36.sh). See [What's New in RHOAI 3.6](docs/guides/rhoai-3.6/RHOAI-36-WHATS-NEW.md).
> RHOAI 3.5 (EUS) remains supported via [`scripts/install-rhoai-35.sh`](scripts/install-rhoai-35.sh); reference docs live in [`docs/reference/RHAIE 3.5 Guide/`](docs/reference/RHAIE%203.5%20Guide/). See [What's New in RHOAI 3.5](docs/guides/rhoai-3.5/RHOAI-35-WHATS-NEW.md).
> RHOAI 3.4 (EOL 2026-11-16) is unsupported: its installer moved to [`legacy/scripts/install-rhoai-34.sh`](legacy/README.md) and needs `--i-know-eol`. The RHOAI 3.3 installer (EOL 2026-10-05) was removed.

## What's New for RHOAI 3.6

- **DataScienceCluster v3** — new manifest `lib/manifests/rhoai/datasciencecluster-v3-36.yaml` (`datasciencecluster.opendatahub.io/v3`; v2 is still served but deprecated). Removed: `trainingoperator`, `llamastackoperator`, `kserve.wva`. `kserve.modelsAsService` becomes `aigateway.modelsAsAService`
- **New installer** — `scripts/install-rhoai-36.sh` (default channel `stable-3.6`); `make setup-rhoai-36`; `./rhoai-toolkit.sh install rhoai-36`. The menu marks 3.6 Recommended and 3.5 EUS
- **Upgrade preflight** — `scripts/preflight-rhoai-36-upgrade.sh` (read-only). Upgrades to 3.6 are only supported from 3.5.3+. The installer refuses to run over an existing 3.5.x install without `--upgrade-ack`
- **RHCL fail-open guard** — `ensure_kuadrant_not_fail_open` restarts the Kuadrant controller once if Kuadrant reports `MissingDependency` after the gateway is Programmed (RHCL 1.5.x; `>=1.5.1` recommended)
- **Dashboard flag changes** — AutoML, AutoRAG, Prompt Management, GenAI Studio and the NIM wizard are GA; ten new TP flags; `connectionTest` removed; `externalModels` frozen (the toolkit never writes it on 3.6). `--enable-tp-features` and `--enable-observability` now stack
- **Lifecycle** — 3.4 installer moved to `legacy/`; 3.3 installer removed
- **FMS Guardrails removed** — `deploy-guardrails.sh` exits on 3.6; use `deploy-nemo-guardrails.sh`

## What's New in the Toolkit

### MaaS Telemetry & Cost Attribution
- **Auto-enable telemetry** — `configure_maas_telemetry()` runs during install, patches `MaasTenantConfig` with all 4 capture flags (`captureGroup`, `captureModelUsage`, `captureOrganization`, `captureUser`)
- **Subscription metadata tagging** — `publish_model_to_maas()` now prompts for `costCenter` and `organizationId` after creating a `MaaSSubscription`
- **Interactive menu** — AI Services → **8) Configure MaaS Telemetry** and **9) Tag MaaS Subscription Metadata** for post-install management

### Technology Preview Features Manager
- **17 TP/DP dashboard features** — AutoML, AutoRAG, Guardrails, Observability Dashboard, Prompt Management, Tool Calling, External Models, and more
- **Interactive toggle** — RHOAI Management → Dashboard & Configuration → **Enable Technology Preview Features** — shows current ON/OFF state, enable all or pick specific features
- **Install flag** — `./scripts/install-rhoai-35.sh --enable-tp-features` enables all TP features during install
- Auto-creates prerequisites (Thanos proxy secret, dashboard pod restart) when features are enabled

### Observability Dashboard (Full Stack)
- **Tempo + OpenTelemetry operators** — now auto-installed (required for DSCI monitoring cascade)
- **DSCI monitoring configuration** — auto-patches `metrics` + `traces` settings so the RHOAI operator creates MonitoringStack → ThanosQuerier → Perses → PersesDashboards
- **NetworkPolicy fix** — allows `perses-operator` in `openshift-cluster-observability-operator` to sync dashboards (upstream bug workaround)
- **Perses datasource secret** — `monitoring-prometheus-datasource-secret` auto-created for Thanos Querier access
- Result: **Observe & monitor → Dashboard** works out of the box with Cluster, Models, and Usage tabs

### MaaS API Key Reliability
- **Gateway pod restart** after `verify_maas_deployment()` — clears stale Kuadrant WASM shim state that causes `500 "Internal Server Error."` on authenticated `/maas-api/*` calls after initial install turbulence
- **Thanos proxy secret** always created (previously gated on `observabilityDashboard` flag, causing missing secret when enabled post-install)

### Dashboard & Configuration Submenu
- Option 5 in RHOAI Management is now a submenu:
  1. Enable GA Dashboard Features
  2. Enable Technology Preview Features (interactive picker)
  3. Show Current Dashboard Config (dumps `OdhDashboardConfig` as JSON)

### Troubleshooting Additions
- **RHOAI 3.5: WASM shim stale state** — API keys "unmarshal" error diagnosis and fix
- **RHOAI 3.5: Observability dashboard missing** — Perses NetworkPolicy + DSCI monitoring diagnosis and fix

## Quick Start

```bash
./rhoai-toolkit.sh
```

This single command provides an interactive menu to:
- Install OpenShift cluster on AWS
- Set up RHOAI with all components
- Create GPU nodes
- Deploy AI models
- Configure MaaS API

---

## Features

| Feature | Description |
|---------|-------------|
| **One-Click Setup** | Interactive menu-driven installation |
| **GPU Support** | Automated GPU MachineSet creation (g6e, p5 instances) |
| **RHOAI 3.x** | Full RHOAI installation with Kueue, LWS, and Hardware Profiles |
| **Model Serving** | vLLM, vLLM-Omni (multimodal), llm-d, NVIDIA NIM, and community runtimes |
| **MaaS API** | Model as a Service with authentication via Kuadrant |
| **Observability** | Auto-configured COO + Perses + Observe tab dashboards (DCGM, vLLM) |
| **Let's Encrypt TLS** | Automated wildcard certificates via Route53 DNS-01 |
| **MCP Servers** | 8 deployable MCP servers with Gateway API routing |
| **HuggingFace to S3** | Download models from HuggingFace to S3 storage (SeaweedFS/Ceph RGW/MinIO) |
| **GenAI Playground** | Interactive model testing interface |
| **20 Demo Apps** | Banking, Open WebUI, LlamaStack, Guardrails, NIM, Pipelines, and more |
| **Cross-Platform** | Works on macOS and Linux |
| **Node Scheduling** | CronJob-based worker/GPU MachineSet scale up/down on a schedule to cut AWS costs on sandbox/demo clusters |
| **Restricted Client Admin** | Hand off real `cluster-admin` to a client while an admission-layer policy blocks Machine API/node-count changes |

---

## Prerequisites

- **AWS Account** with appropriate permissions
- **OpenShift Pull Secret** from [console.redhat.com](https://console.redhat.com/openshift/install/pull-secret)
- **AWS CLI** configured (`aws configure`)
- **oc CLI** (OpenShift client)
- **Route53 Hosted Zone** for your domain

---

## Repository Structure

```
├── rhoai-toolkit.sh              # Main interactive menu (sources lib/)
├── scripts/                      # 50+ utility scripts
│   ├── install-rhoai-36.sh       # RHOAI 3.6 full installation (recommended)
│   ├── install-rhoai-35.sh       # RHOAI 3.5 full installation (EUS)
│   ├── preflight-rhoai-36-upgrade.sh # 3.5 -> 3.6 upgrade preflight (read-only)
│   ├── install-rhoai-minimal.sh  # Minimal RHOAI install (not 3.6)
│   ├── create-gpu-machineset.sh  # GPU node creation (AWS)
│   ├── setup-maas.sh             # MaaS API gateway (version-aware)
│   ├── serve-model.sh            # Model deployment (vLLM/llm-d)
│   ├── deploy-nim.sh             # NVIDIA NIM deployment (NGC/NVAIE)
│   ├── setup-letsencrypt-tls.sh  # Let's Encrypt / self-signed TLS automation
│   ├── deploy-dashboards.sh      # GPU/vLLM dashboards (Observe tab + Grafana)
│   ├── deploy-demo-environment.sh # Deploy all 17 demo components
│   ├── setup-users.sh            # User management (htpasswd + groups)
│   └── cleanup-all.sh            # Resource cleanup
│
├── legacy/                       # EOL installers (RHOAI 3.4), see legacy/README.md
│
├── lib/
│   ├── functions/                # Reusable bash functions (15 modules)
│   ├── menus/                    # Interactive menu handlers (12 files)
│   ├── manifests/                # Kubernetes YAML templates
│   │   ├── rhoai/                # RHOAI operator, DSC, hardware profiles
│   │   ├── monitoring/           # Observe dashboards, Grafana, Perses
│   │   ├── mcp/                  # MCP server deployments + Gateway routing
│   │   ├── tls/                  # Let's Encrypt + wildcard cert templates
│   │   └── ...                   # maas, rhcl, operators, templates, etc.
│   └── utils/                    # Utility libraries (os-compat, colors, etc.)
│
├── demo/                         # 19 demo apps (each with deploy.sh)
├── docs/
│   ├── guides/                   # How-to guides
│   ├── reference/                # Technical reference
│   └── TROUBLESHOOTING.md        # Common issues and solutions
│
└── diagnostics/                  # Diagnostic scripts
```

---

## Usage

### Install RHOAI 3.6 (Recommended)

```bash
# Direct script — full automated install
./scripts/install-rhoai-36.sh

# Or interactive menu — select option 1
./rhoai-toolkit.sh

# Makefile one-liner
make setup-rhoai-36
```

Upgrading an existing 3.5.x cluster: run `./scripts/preflight-rhoai-36-upgrade.sh` first (needs 3.5.3+), then see [What's New in RHOAI 3.6](docs/guides/rhoai-3.6/RHOAI-36-WHATS-NEW.md). The installer refuses to run over a 3.5.x install without `--upgrade-ack`.

Need RHOAI 3.5 (EUS)? Use `./scripts/install-rhoai-35.sh` or `make setup-rhoai-35`.

The interactive menu puts the most common options first:
1. **Install RHOAI 3.6** — Recommended for most users (3.5 is listed as EUS)
2. **Workshop Demo Setup** — RHOAI 3.6 + OpenWebUI for hands-on workshops
3. **Complete Setup** — Full OpenShift + RHOAI + GPU + MaaS from scratch
4. **Minimal Setup** — Choose which operators to install

### Common Script Flags (3.6; `install-rhoai-35.sh` takes the same flags except `--upgrade-ack`)

```bash
# With specific RHOAI channel
./scripts/install-rhoai-36.sh --channel stable-3.6

# With external PostgreSQL for MaaS (production)
./scripts/install-rhoai-36.sh --postgres-connection 'postgresql://user:pass@host:5432/db?sslmode=require'

# Skip if prerequisites already installed
./scripts/install-rhoai-36.sh --skip-prerequisites --skip-node-scaling

# Enable TP features
./scripts/install-rhoai-36.sh --enable-vllm-maas --enable-observability

# Deploy standalone Grafana with GPU/vLLM dashboards
./scripts/install-rhoai-36.sh --deploy-grafana

# Set up TLS certificates (standalone)
./scripts/setup-letsencrypt-tls.sh
```

RHOAI 3.4 is EOL; its installer lives in `legacy/scripts/install-rhoai-34.sh` and needs `--i-know-eol` (see [legacy/README.md](legacy/README.md)).

### Individual Operations

```bash
# Create GPU nodes
./scripts/create-gpu-machineset.sh

# Set up MaaS API
./scripts/setup-maas.sh

# Deploy a model
./scripts/serve-model.sh

# Setup S3 model storage (SeaweedFS by default) and download from HuggingFace
./scripts/setup-model-storage.sh                          # SeaweedFS (default)
./scripts/setup-model-storage.sh --backend=ceph-rgw       # Or Ceph/ODF
./scripts/download-model.sh s3 Qwen/Qwen3-8B-Instruct

# Clean up resources
./scripts/cleanup-all.sh
```

---

## Supported Serving Runtimes

| Runtime | Use Case | CR Type | MaaS |
|---------|----------|---------|------|
| **vLLM (Red Hat)** | Text LLMs (default) | InferenceService | No |
| **vLLM (Community)** | Newer models (Qwen3.5, etc.) | InferenceService | No |
| **vLLM-Omni** | Multimodal: FLUX, SD3, audio | InferenceService | No |
| **llm-d** | MaaS, multi-replica | LLMInferenceService | Yes |

---

## Quick Reference

### Common Commands

```bash
# Full installation (recommended)
./scripts/install-rhoai-36.sh --channel stable-3.6

# Or interactive menu
./rhoai-toolkit.sh

# RHOAI 3.5 (EUS)
./scripts/install-rhoai-35.sh --channel stable-3.5

# 3.5 -> 3.6 upgrade preflight (read-only)
./scripts/preflight-rhoai-36-upgrade.sh

# EOL (3.4 only; the 3.3 installer was removed)
./legacy/scripts/install-rhoai-34.sh --i-know-eol --channel stable-3.4

# Add GPU nodes
./scripts/create-gpu-machineset.sh

# Create hardware profile
./scripts/create-hardware-profile.sh <namespace>

# Fix GPU tolerations
./scripts/fix-gpu-resourceflavor.sh

# Setup MaaS
./scripts/setup-maas.sh

# Clean up everything
./scripts/cleanup-all.sh
```

### Verification

```bash
# Check all operators
oc get csv -A | grep -E "nfd|gpu|kueue|lws|rhcl|rhods"

# Check RHOAI
oc get datasciencecluster

# Check hardware profiles
oc get hardwareprofiles -n redhat-ods-applications

# Check GPU nodes
oc get nodes -l nvidia.com/gpu.present=true

# Check MaaS (3.3+)
oc get gateway -n openshift-ingress

# Restart components
oc delete pod -n redhat-ods-applications -l app=odh-model-controller
oc delete pod -n kuadrant-system -l control-plane=controller-manager
```

### Operator Logs

```bash
oc logs -n redhat-ods-operator -l name=rhods-operator --tail=50
oc logs -n nvidia-gpu-operator -l app=gpu-operator --tail=50
oc logs -n kuadrant-system -l control-plane=controller-manager --tail=50
```

---

## Documentation

| Document | Description |
|----------|-------------|
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Common issues and solutions |
| [docs/guides/](docs/guides/) | Step-by-step guides |
| [docs/reference/](docs/reference/) | Technical reference |

### Key Guides

- [What's New in RHOAI 3.6](docs/guides/rhoai-3.6/RHOAI-36-WHATS-NEW.md)
- [RHAIE 3.5 Reference Guide](docs/reference/RHAIE%203.5%20Guide/) (official Red Hat docs for 3.5)
- [What's New in RHOAI 3.5](docs/guides/rhoai-3.5/RHOAI-35-WHATS-NEW.md)
- [RHOAI 3.5 Manual Installation Guide](docs/guides/rhoai-3.5/RHOAI-35-MANUAL-INSTALLATION-GUIDE.md)
- [RHOAI 3.4 Installation](docs/guides/rhoai-3.4/RHOAI-34-INSTALLATION.md) (EOL)
- [What's New in RHOAI 3.4](docs/guides/rhoai-3.4/RHOAI-34-WHATS-NEW.md)
- [RHOAI 3.4 Manual Installation Guide](docs/guides/rhoai-3.4/RHOAI-34-MANUAL-INSTALLATION-GUIDE.md)
- [OpenShift Observe Dashboards](docs/guides/OPENSHIFT-OBSERVE-DASHBOARDS.md)
- [Hardware Profile Setup](docs/guides/HARDWARE-PROFILE-SETUP.md)
- [GPU ResourceFlavor Configuration](docs/reference/GPU-RESOURCEFLAVOR-CONFIGURATION.md)
- [Tool Calling](docs/guides/TOOL-CALLING-GUIDE.md)
- [llm-d Setup](docs/guides/LLMD-SETUP-GUIDE.md)
- [Node Scheduling (Cost Saving)](docs/guides/NODE-SCHEDULING.md)
- [Restricted Client Admin Access](docs/guides/RESTRICTED-CLIENT-ADMIN-ACCESS.md)
- [External Demos](docs/guides/EXTERNAL-DEMOS.md) (demos in their own pinned repos)
- [RHOAI 3.3 Installation](docs/guides/rhoai-3.3/RHOAI-33-INSTALLATION.md) (archived, EOL; installer removed)

---

## Requirements

| Tool | Version | Purpose |
|------|---------|---------|
| `oc` | 4.14+ | OpenShift CLI |
| `aws` | 2.x | AWS CLI |
| `jq` | 1.6+ | JSON processing |
| `yq` | 4.x | YAML processing |

---

## Contributing

1. Scripts should use the OS compatibility layer (`lib/utils/os-compat.sh`)
2. Follow existing code style and patterns
3. Update documentation when adding features
4. Test on both macOS and Linux

---

## External Resources

- [RHOAI 3.5 Documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5)
- [RHOAI 3.5 MaaS Guide](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/govern_llm_access_with_models-as-a-service)
- [RHOAI 3.4 Documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4)
- [RHOAI 3.4 MaaS Guide](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4/html/govern_llm_access_with_models-as-a-service)
- [RHCL 1.4 Install Guide](https://docs.redhat.com/en/documentation/red_hat_connectivity_link/1.4/html-single/installing_on_openshift_container_platform/index)
- [RHOAI Supported Configurations](https://access.redhat.com/articles/rhoai-supported-configs)
- [OpenShift Documentation](https://docs.openshift.com)
- [Kueue Documentation](https://kueue.sigs.k8s.io/)
- [KServe Documentation](https://kserve.github.io/website/)

---

**License:** Apache License 2.0
