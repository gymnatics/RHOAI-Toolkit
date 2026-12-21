# Documentation Index

Documentation for OpenShift AI installation and configuration on AWS.

## Quick Navigation

- [Main README](../README.md) — Project overview and quick start
- [Troubleshooting](TROUBLESHOOTING.md) — All issues and solutions in one place

---

## Guides

Step-by-step instructions for common tasks.

### Installation

| Guide | Description |
|-------|-------------|
| [RHOAI 3.4 Installation](guides/rhoai-3.4/RHOAI-34-INSTALLATION.md) | Full RHOAI 3.4 install guide (recommended) |
| [RHOAI 3.4 Manual Installation](guides/rhoai-3.4/RHOAI-34-MANUAL-INSTALLATION-GUIDE.md) | Step-by-step with all YAMLs — Path A (no MaaS) and Path B (full MaaS) |
| [RHOAI 3.4 What's New](guides/rhoai-3.4/RHOAI-34-WHATS-NEW.md) | Changes from 3.3 to 3.4 (MaaS GA, NeMo GA, AutoML/AutoRAG) |
| [AWS Prerequisites](guides/AWS-PREREQUISITES-CHECK.md) | Pre-installation validation |
| [Using Existing AWS Infrastructure](guides/USING-EXISTING-AWS-INFRASTRUCTURE.md) | Reuse VPCs and subnets |
| [Configuration Reuse](guides/CONFIGURATION-REUSE.md) | Save and reuse install settings |
| [Kubeconfig Management](guides/KUBECONFIG-MANAGEMENT.md) | Manage cluster connections |

### GPU & Hardware

| Guide | Description |
|-------|-------------|
| [GPU ResourceFlavor Configuration](reference/GPU-RESOURCEFLAVOR-CONFIGURATION.md) | GPU tolerations and Kueue ResourceFlavor setup |
| [Hardware Profile Setup](guides/HARDWARE-PROFILE-SETUP.md) | Create hardware profiles for RHOAI 3.x |

### Model Deployment

| Guide | Description |
|-------|-------------|
| [Interactive Model Deployment](guides/INTERACTIVE-MODEL-DEPLOYMENT.md) | Deploy models via interactive menu |
| [llm-d Setup](guides/LLMD-SETUP-GUIDE.md) | Set up llm-d serving runtime |
| [Tool Calling](guides/TOOL-CALLING-GUIDE.md) | Enable function calling in models |
| [Model Registry](guides/MODEL-REGISTRY.md) | Model versioning and lifecycle |
| [GenAI Playground](guides/GENAI-PLAYGROUND-INTEGRATION.md) | Add models to playground |

### MaaS (Models as a Service)

| Guide | Description |
|-------|-------------|
| [MaaS Serving Runtimes](guides/MAAS-SERVING-RUNTIMES.md) | Which runtimes work with MaaS |
| [MaaS Policy Enforcement](guides/MAAS-POLICY-ENFORCEMENT.md) | Configure MaaS authentication and rate limiting |
| [MaaS Demo](guides/MAAS-DEMO-GUIDE.md) | Running the MaaS demo |

### Observability & Monitoring

| Guide | Description |
|-------|-------------|
| [OpenShift Observe Dashboards](guides/OPENSHIFT-OBSERVE-DASHBOARDS.md) | Add DCGM/vLLM dashboards to OpenShift Observe tab (ConfigMap approach) |

### Security & Governance

| Guide | Description |
|-------|-------------|
| [RHCL + NeMo Guardrails Architecture](guides/RHCL-GUARDRAILS-ARCHITECTURE.md) | RHCL (MaaS access control) + TrustyAI NeMo Guardrails |
| [AI Agent Security & Governance](guides/AI-AGENT-SECURITY-GOVERNANCE.md) | Guardrails, access controls, data protection |
| [Restricted Client Admin Access](guides/RESTRICTED-CLIENT-ADMIN-ACCESS.md) | Give a client cluster-admin without letting them resize worker/control-plane nodes (ValidatingAdmissionPolicy) |
| [Worker Node Scheduling](guides/NODE-SCHEDULING.md) | CronJob-based scale-up/down of worker & GPU nodes (8 AM - 6 PM Mon-Fri) to save AWS costs |

### MCP & Tool Calling

| Guide | Description |
|-------|-------------|
| [MCP Catalog Setup](guides/MCP-CATALOG-SETUP.md) | Install MCP Lifecycle Operator + enable catalog in dashboard |
| [MCP Servers](guides/MCP-SERVERS.md) | Model Context Protocol for tool calling |
| [MCP Server Setup](guides/MCP-SERVER-SETUP.md) | Configure MCP servers |
| [OCP MCP Server Deployment](guides/OCP-MCP-SERVER-DEPLOYMENT.md) | Deploy MCP servers on OpenShift |

### Workshops

| Guide | Description |
|-------|-------------|
| [Model Deployment Workshop](guides/RHOAI-MODEL-DEPLOYMENT-WORKSHOP.md) | Hands-on: deploy models via the UI + test with AI Playground |
| [LLMOps GitOps Demo](guides/LLMOPS-GITOPS-DEMO.md) | Customer demo: deploy LLMs with ArgoCD GitOps (dev/staging/prod) |

### Demo Environment

| Guide | Description |
|-------|-------------|
| [Demo Environment](guides/DEMO-ENVIRONMENT.md) | Full demo environment — 17 components, GPU requirements |
| [External Demos](guides/EXTERNAL-DEMOS.md) | Demos hosted in their own repos: pinned registry, `deploy-external-demo.sh`, demo repo contract, toolkit-ops integration |

### End-to-End Setup Guides

| Guide | Description |
|-------|-------------|
| [Setup Guide (English)](guides/setup-guide_EN.md) | Full walkthrough from AWS install through RHOAI 3.4 |
| [Setup Guide (Korean)](guides/setup-guide_KO.md) | Korean translation of the setup guide |

---

## Bugs & Known Issues

Active bug reports for RHOAI 3.4:

| Report | Description |
|--------|-------------|
| [MaaS Bugs (RHOAI 3.4)](bugs/maas-bugs-rhoai-34.md) | Tenant `gatewayRef` + Authorino CEL issues |
| [EvalHub Bugs (RHOAI 3.4)](bugs/evalhub-bugs-rhoai-34.md) | LMEval / EvalHub TP issues |
| [EvalHub Dashboard Namespace](bugs/evalhub-dashboard-namespace-lookup.md) | CR must be in `redhat-ods-applications` |
| [Authorino CEL MetricLabels Bug](bugs/authorino-cel-metriclabels-bug.md) | Breaks MaaS Usage dashboard labels |
| [MaaS Token Rate Limit Span Buffer](bugs/maas-token-ratelimit-span-buffer-bug.md) | WasmPlugin span buffer saturation |

---

## Reference

Technical reference documentation.

| Document | Description |
|----------|-------------|
| [Serving Runtime Comparison](reference/SERVING-RUNTIME-COMPARISON.md) | Compare vLLM, llm-d, and other runtimes |
| [KServe Deployment Modes](reference/KSERVE-DEPLOYMENT-MODES.md) | RawDeployment vs Serverless |
| [GPU ResourceFlavor Configuration](reference/GPU-RESOURCEFLAVOR-CONFIGURATION.md) | Kueue ResourceFlavor setup for GPU tolerations |
| [OS Compatibility](reference/OS-COMPATIBILITY.md) | macOS/Linux compatibility layer (`os-compat.sh`) |
| [RHAIE vs SUSE AI Feature Comparison](<reference/RHAIE vs SUSE AI Feature Comparison.md>) | **Internal use only.** Detailed, advocacy-framed competitive analysis: features, hardware/accelerator support, and strategic/upstream differentiators |
| [RHAIE vs SUSE AI Battle Card](<reference/RHAIE vs SUSE AI Battle Card.md>) | **Internal use only.** Sales/SE quick-reference: positioning, top differentiators, objection handling, discovery questions — written as a script for the rep, not for the customer |
| [RHAIE vs SUSE AI Customer-Facing Comparison](<reference/RHAIE vs SUSE AI Customer-Facing Comparison.md>) | **Safe to share with customers/prospects.** Neutral, third-person, sourced side-by-side comparison with no verdicts — same topic coverage as the internal doc above, reframed for external use |

---

## Archived — RHOAI 3.3

Kept for reference if running a 3.3 cluster. See `docs/guides/rhoai-3.3/`.

| Guide | Description |
|-------|-------------|
| [RHOAI 3.3 Installation](guides/rhoai-3.3/RHOAI-33-INSTALLATION.md) | Full RHOAI 3.3 install guide |
| [RHOAI 3.3 What's New](guides/rhoai-3.3/RHOAI-33-WHATS-NEW.md) | Changes from 3.2 to 3.3 |
| [MaaS Setup (3.3)](guides/rhoai-3.3/MAAS-SETUP-STEP-BY-STEP.md) | Tier-based MaaS setup for RHOAI 3.3 |
| [Manual Installation Guide (3.3)](guides/rhoai-3.3/RHOAI-MANUAL-INSTALLATION-GUIDE.md) | Step-by-step with all YAMLs for 3.3 |

---

## Troubleshooting

All troubleshooting is consolidated in [TROUBLESHOOTING.md](TROUBLESHOOTING.md), covering:
- OpenShift installation issues
- RHOAI component problems (Kueue, LWS, Authorino, dashboard)
- Model deployment (hardware profiles, vLLM args)
- MaaS / rate limiting
- macOS compatibility

---

## External Resources

- [RHOAI 3.4 Documentation](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4)
- [OpenShift Documentation](https://docs.openshift.com)
- [Kueue Documentation](https://kueue.sigs.k8s.io/)
- [KServe Documentation](https://kserve.github.io/website/)
- [vLLM Documentation](https://docs.vllm.ai/)

---

**Last Updated**: July 2026
**RHOAI Version**: 3.4
**OpenShift Version**: 4.19+
