---
name: toolkit-ops
description: >-
  Operate the rhoai-toolkit end to end and verify that every layer actually works: infrastructure
  (cluster, nodes, GPU, storage, identity), platform (operators, channels, DSC/DSCI, components,
  dashboard flags incl. TP/DP labelling, hardware profiles, gateway), model serving, MaaS, each demo,
  and the Jupyter notebooks inside RHOAI workbenches (env injection, repo clone, imports, endpoint
  reachability, optional headless execution). Failures are debugged against official Red Hat docs
  with the rhoai-knowledge skill. Trigger on "/toolkit-ops", "check the cluster", "verify the
  install", "is the demo working", "did X deploy properly", "check the notebooks/workbench",
  "health check", "smoke test", "set up a cluster with the toolkit", "debug <demo/component>".
---

# toolkit-ops

Run the toolkit and prove each step worked. The checks are read-only bash scripts in `checks/`. Every
FAIL comes with a hint and a playbook row, and gets fact-checked against official docs before any fix.

`$SKILL` = `.claude/skills/toolkit-ops` (relative to the repo root). Run everything from the repo root.

## Rules

1. **Read-only by default.** The `checks/*.sh` scripts only run `oc get/describe/auth can-i/whoami`,
   `oc get --raw` (service proxy GET), and `oc exec` for `env`, `test`, `git log`, and `python3` probes.
   `tests/run-tests.sh` asserts this.
2. **Ask before anything that changes the cluster or runs code**, and say what it will do:
   install scripts, `demo/*/deploy.sh`, `scripts/verify-maas.sh` (deploys a simulator, creates API keys),
   `scripts/diagnose-maas.sh --fix`, `scripts/refresh-notebook-env.sh` (deletes workbench pods),
   restarting workbenches, `oc patch/apply/delete`, and `check-notebooks.sh --execute` (runs notebook
   code that may call models or write to S3/MLflow/EvalHub). Approval covers that one action only.
3. **Never acknowledge upgrade gates in bulk** (`odh-upgrade-acks`). Do the remediation first.
4. **Facts come from official docs.** When a check fails or something is missing, use the
   `rhoai-knowledge` skill (live red-hat-docs MCP) to confirm the expected state before calling it a
   bug or "fixing" it. The toolkit's own docs can be wrong (e.g. TOOLKIT-CONTEXT says Kueue `Managed`
   is "rejected"; the docs say deprecated, and it stops reconciliation alongside the Kueue operator).
   For an error message with no match in the docs, also search KCS (`rhkcs_search`, rh-sc MCP) and the
   Jira status/fix version (atlassian MCP, read-only) if those servers are connected. If one isn't, see the
   *Auth fixes* table in `~/.claude/skills/tool-router/shared-rules.md` when that file exists (user-local).
   Never paste cluster hostnames, case contents or internal data into Jira, Slack or the repo.
5. **Always pass `-n <namespace>` to demo deploy scripts** (8 scripts mis-parse a leading flag).
6. Set the cluster context first: `export KUBECONFIG=<path>` (or `scripts/manage-kubeconfig.sh`).

## Modes

| Mode | What to do |
|---|---|
| `preflight` | `checks/check-infra.sh [--aws]`. Before an install, or when nothing works. |
| `install` | Follow "Operate" below, running the matching check after each step. |
| `verify` (default) | `checks/run-all.sh --report docs/test-reports/toolkit-ops-$(date +%F).md`, then triage. |
| `demo <name>` | `checks/check-demos.sh --demo <name>`, then `checks/check-notebooks.sh --demo <name>` if it has notebooks. |
| `notebooks` | `checks/check-notebooks.sh [--demo X] [--all-workbenches]`. Add `--execute` only with approval. |
| `debug <symptom/check-id>` | "Debug loop" below. |
| `full` | preflight → verify all phases → debug every FAIL → write back findings → report. |

All check scripts accept `--json`, `--quiet`, `--timeout N`. Results accumulate in `$TOOLKIT_OPS_RESULTS`
(TSV), so several scripts in one shell produce one summary. Exit code 1 means at least one FAIL.

## Check scripts

| Script | Covers |
|---|---|
| `check-infra.sh` | tools, reachability, identity/IdP/cluster-admin, OCP version window (+ llm-d 4.20, MCP LCO 4.22), ClusterVersion/ClusterOperators, CSRs, node capacity, GPU allocatable/taints/MachineSets, `gpu-dcgm-metrics` (dcgm-exporter >= 4.9.0 renamed metrics: WARN on RHOAI 3.5 and 3.6 (RHAI-139289 is not fixed in 3.6.0), run `scripts/fix-dcgm-exporter-metrics.sh`; INFO only once `DCGM_FIXED_IN` names a fixed release; WARN if pinned but GPU Operator is not 26.7.x), DRA nodes (`gpu-dra`: ResourceSlice per `rhoai-toolkit.io/gpu-stack=dra` node; FAIL if ClusterPolicy and GPUCluster coexist), default StorageClass, no ODH, no OSSM2, UWM |
| `check-platform.sh` | operator Subscriptions/CSVs/channels (fast-3.x, RHCL 1.4.x, Kueue 1.3), InstallPlans, lifecycle, DSCI, DSC phase/ReconcileComplete/upgrade gates, every component vs `datasciencecluster-v3-3X.yaml`, MCP LCO vs OCP, Kueue/JobSet rules, unhealthy pods, dashboard flags (DP warnings, removed flags, drift vs patch manifest), dashboard URL, Gateways, HardwareProfiles (GPU toleration, Kueue namespaces), S3 backends |
| `check-serving.sh [-n ns] [--probe]` | InferenceService / LLMInferenceService Ready, pods, hardware-profile annotations, `/v1/models` via API service proxy |
| `check-maas.sh [--no-diagnose]` | DSC field + conditions, CRDs, maas-api, DB secret, tenant, gateway (+hostname), Kuadrant, Authorino TLS, MaaSModelRefs, auth enforced on `/v1/models`, plus `diagnose-maas.sh --json` |
| `check-demos.sh [--demo X] [--list]` | per-demo resources from `checks/demo-specs.conf`, plus extra spec sources (see "Extra spec sources"). Undeployed demos are SKIP, unless requested with `--demo`, then FAIL |
| `check-notebooks.sh` | workbench Ready/stopped/image tag/repo clone/env drift/MLflow env, then per notebook from `checks/notebook-specs.conf` (and the extra spec sources): file present, env vars, URLs reachable from the pod, imports, run class. External demos with a pinned repo also get `wb:<wb>-repo-pin`. `--execute` runs notebooks with `jupyter nbconvert --execute --allow-errors` into `/tmp/toolkit-ops/` in the pod and FAILs when any cell raised (`ERRCELLS>0`); `--force` also runs long/needs-data notebooks |

### Extra spec sources (external demos)

`check-demos.sh` and `check-notebooks.sh` read demo and notebook rows from three places (`ops_spec_lines` in `checks/lib.sh`), in this order:

1. `checks/demo-specs.conf` / `checks/notebook-specs.conf` (in-repo demos).
2. Each directory in `TOOLKIT_OPS_EXTRA_SPECS` (colon-separated list, e.g. `TOOLKIT_OPS_EXTRA_SPECS=/path/a:/path/b`) that contains `demo-specs.conf` or `notebook-specs.conf`.
3. Registration ConfigMaps labelled `rhoai-toolkit.io/external-demo` (written by `scripts/deploy-external-demo.sh`; data keys `demo-specs.conf` / `notebook-specs.conf`). Read-only `oc get configmap -A -l rhoai-toolkit.io/external-demo`; nothing is added when no cluster answers.

Override rule: a later source wins by demo name (first column). If a demo name appears in a later source, all rows for that name are dropped from every earlier source, so a migrated demo is not checked twice. `check-demos.sh --list` includes these sources.

`notebook-specs.conf` has an optional 8th column `repo_dir`: the directory under `/opt/app-root/src` holding the repo. Empty means `RHOAI-Toolkit`. Per workbench the checks run once per `(workbench, repo_dir)`. When the row's `repo_dir` is not `RHOAI-Toolkit` and a registration ConfigMap exists for that demo, `wb:<wb>-repo-pin` compares the pod's `git rev-parse HEAD` with the registration's `sha`: PASS `Repo <dir> at pinned commit <sha12>`, FAIL `pod at <sha12>, pinned <sha12>`.

`--execute` counts error cells (`ERRCELLS`) in the executed copy `/tmp/toolkit-ops/<notebook>.out.ipynb`. FAIL if nbconvert exits non-zero or any cell raised (the message names that path in the pod; the hint shows the `oc exec ... cat ... | jq` command to list the errors). WARN if the cells could not be counted.
| `run-all.sh [--phases ...] [--demo X] [--report F]` | all phases in order; stops if the cluster is unreachable |

## Operate: install from scratch with a check after each step

Use `/manual-setup-configs` for the by-hand equivalent of any step.

| # | Step (toolkit command) | Then verify |
|---|---|---|
| 0 | Cluster: `scripts/check-aws-prerequisites.sh`, then `scripts/openshift-installer-master.sh` (or `scripts/integrated-workflow-v2.sh` end to end) | `check-infra.sh --aws` |
| 1 | Users/IdP (kubeadmin is not allowed for RHOAI): `scripts/setup-users.sh` | `check-infra.sh` (identity rows) |
| 2 | GPU nodes: `scripts/create-gpu-machineset.sh --instance-type ... --apply`; `scripts/manage-gpu-nodes.sh start` | `check-infra.sh` (gpu rows; allocatable needs NFD + GPU operator from step 3) |
| 3 | RHOAI + prerequisites: `scripts/install-rhoai-36.sh --channel stable-3.6 [--skip-maas] [--enable-tp-features] [--enable-observability]` (3.5 EUS: `scripts/install-rhoai-35.sh --channel stable-3.5`; an existing 3.5 install needs `--upgrade-ack` after `scripts/preflight-rhoai-36-upgrade.sh`) | `check-platform.sh` |
| 4 | Storage: `scripts/setup-model-storage.sh --backend seaweedfs` | `check-platform.sh` (storage) |
| 5 | Hardware profiles: `scripts/create-hardware-profile-quick.sh --all` | `check-platform.sh` (hwprofile) |
| 6 | Dashboard flags: `scripts/enable-dashboard-features.sh` (tell the user which flags are DP) | `check-platform.sh` (dashboard) |
| 7 | MaaS (OCP 4.20+): `scripts/setup-maas.sh`; model `scripts/deploy-maas-model.sh --model simulator` | `check-maas.sh`, `check-serving.sh --probe`; with approval: `scripts/verify-maas.sh` |
| 8 | Demos: `demo/<name>/deploy.sh -n <ns>` (or `scripts/deploy-demo-environment.sh --components ...`) | `check-demos.sh --demo <name>` |
| 9 | Workbench demos: after deploy, check env drift; restart the workbench if needed (approval) | `check-notebooks.sh --demo <name>`; with approval: `--execute` |
| 10 | Report | `run-all.sh --report docs/test-reports/toolkit-ops-<date>.md` |

On OCP < 4.22, step 3 enables `mcplifecycleoperator`, which the docs require 4.22+ for: expect
`dsc/mcplifecycleoperator-ocp` FAIL and offer to set it `Removed`.

## Tools and MCP servers beyond `oc`

MCP tools are deferred: load them with `ToolSearch` (`select:mcp__rh-sc__rhkcs_search`, `+atlassian`, `+slack`) before
calling. If a server is down, say so in one line with the fix from `~/.claude/skills/tool-router/shared-rules.md`
(user-local, if present) and continue with the next source. Don't call `tool-router` for this domain: this skill owns it.

| Need | Use | Notes |
|---|---|---|
| Expected state, tier, prerequisites, known issues | `rhoai-knowledge` skill → `red-hat-docs` MCP | the authority; cite URL + `lastModified` |
| Lifecycle / support window (RHOAI, OCP, operators) | `rh-sc` `rhlifecycle_get` | exact product name |
| Error text with no docs match | `rh-sc` `rhkcs_search`, then `atlassian` (Jira search by error text: status, fix version) | read-only; never comment without an explicit OK |
| Has the team seen it? | `slack` MCP search (read-only) | internal context, not a support statement |
| Has a customer hit it? | `rh-sc` `rhcase_search` | case content is confidential: never into the repo, Jira or Slack |
| Dashboard / UI state with no API | `playwright` MCP | flags shown with the right TP/DP label, catalog entries, feature store in the dashboard, chat in Open WebUI / Playground. Log in as a non-admin user where relevance differs. Screenshots to `/tmp/toolkit-ops/`, not the repo |
| Code behind a failing check | `graphify query` / `graphify explain`, `Explore` agent for wider sweeps | |
| Upstream behaviour (operators, NVIDIA, KServe) | `gh` at a pinned tag, WebFetch on official upstream docs | never proof of product support |
| Fix plan for a toolkit bug | `opus-planner` → (approval) → `sonnet-executor` | give it check id, evidence, classification |
| Write-back | `compat-tracker`, `sonnet-scribe` | facts only, review the diff |

Never paste cluster hostnames, tokens or internal material (`[case]`, `[internal]`, Slack) into Jira, Slack, commits or the repo.

## Debug loop (for every FAIL, and every WARN the user cares about)

1. **Read the result**: message plus `->` hint. Find the row in `reference/debug-playbook.md`.
2. **Collect evidence (read-only)**: the commands in the playbook row (`oc describe`, events, logs,
   `oc exec ... env`). Also check `docs/TROUBLESHOOTING.md`, `docs/bugs/`, `docs/COMPATIBILITY-TRACKER.md`,
   and `graphify query "<symptom>"` / `graphify explain "<path>::<fn>()"` for the code involved.
3. **Fact-check with `rhoai-knowledge`** (invoke the skill; live MCP first): what do the official docs
   say the state should be? Prerequisites, supported versions, tier (GA/TP/DP), known issues and
   workarounds for this component. Cite URL + `lastModified`. If docs and toolkit disagree, the docs win
   for product facts. `reference/expected-state.md` lists the facts already verified, so re-check only
   when stale or disputed.
4. **Classify**: cluster/environment problem, toolkit bug (script/manifest/notebook), product known
   issue (Jira), or doc conflict.
5. **Propose the fix**: the toolkit command or patch, its effect, and the source. Wait for approval if it
   changes the cluster or the repo.
6. **Re-run the failing check** (same script, `--demo`/`-n` to narrow) and show before/after.
7. **Write back** (see the end of the playbook): compat tracker for toolkit-vs-docs gaps,
   TROUBLESHOOTING for new symptom/fix pairs, `docs/bugs/` for upstream bugs, `checks/` + `tests/`
   when a check was wrong.

## Report format

Start with totals (PASS/WARN/FAIL/SKIP) and OCP/RHOAI versions. Then one line per FAIL:
`check id → cause → fix (source)`. Then WARNs grouped (DP features in use, stale images, drift).
Say what was not checked (SKIP, notebooks not executed, no approval for E2E). Save reports under
`docs/test-reports/`.

## Known toolkit defects the checks will surface

Details and file:line in `reference/demo-checks.md` ("Defects found"):
- workbench env not applied on first deploy (env-drift FAIL)
- `${1:-ns}` flag parsing in 8 demo scripts
- autorag `local` at top level (3.5 OGX path aborts)
- `:3.4` workbench image tags on 3.5
- MCP LCO enabled on OCP < 4.22
- DP dashboard flags labelled TP (TRK-001)
- several notebooks that cannot run headless (missing pip cell, `input()`, bucket mismatches, keys never injected)
- Feast permissions + online store reset on every Feast pod restart (`/feast-data` emptyDir; `scripts/fix-feast-permissions.sh`)

## Maintaining this skill

- New/changed demo: edit `checks/demo-specs.conf` (and `notebook-specs.conf`), then update
  `reference/demo-checks.md`. An external demo (own repo, `docs/guides/EXTERNAL-DEMOS.md`) ships
  `toolkit-ops/demo-specs.conf` / `notebook-specs.conf` in its repo instead; they reach the checks through its
  registration ConfigMap.
- New RHOAI version: re-verify `reference/expected-state.md` with rhoai-knowledge, add the
  `datasciencecluster-v3-3X.yaml` case in `check-platform.sh`, and extend the version gates.
  `/rhoai-version-bump` plans these edits (Phase 2) and calls these checks for its Phases 5–8: `check-infra.sh`
  for preflight, `run-all.sh --phases infra,platform,serving,maas` after install, `check-demos.sh` /
  `check-notebooks.sh --demo X` per demo, and this debug loop for every FAIL. Its
  `demo-test-matrix.md` maps matrix names to `demo-specs.conf` names: keep both in sync.
- Test offline after any change: `bash $SKILL/tests/run-tests.sh` (fake `oc`/`curl` + fixture cluster,
  asserts results and that no mutating `oc` verb was attempted). Add a fixture + assertion for new rules.
