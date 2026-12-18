---
name: rhoai-version-bump
description: >-
  End-to-end workflow to move the rhoai-toolkit to a new RHOAI version (y-stream like
  3.6, or z-stream like 3.5.3), or to re-validate the current version: research
  changes (GA/TP/DP, removals, DSC/API/flag changes), plan and apply toolkit updates,
  run static tests, check cluster and demo permissions, install on a test cluster,
  deploy and smoke-test every demo, fix failures, update docs, and produce a test
  report. Trigger on "/rhoai-version-bump", "upgrade the toolkit to 3.6", "new RHOAI
  release", "support RHOAI X.Y", "test all demos", "make sure demos still work",
  "regression test the toolkit".
argument-hint: "<target-version e.g. 3.6 | 3.5.3> [--mode plan|update|test|full] [--demos all|core|<list>]"
---

# RHOAI Version Bump

Target: `$ARGUMENTS`

The main thread orchestrates. Subagents can't spawn subagents, so don't fork this skill. Follow the routing in `CLAUDE.md`:
- `general-purpose`: research
- `opus-planner`: plans and failure diagnosis
- `sonnet-executor`: code changes
- `sonnet-scribe`: docs
- `Explore`: repo sweeps

**Verification is owned by `toolkit-ops`.** This skill decides *what* to deploy and in which order; the read-only checks in `.claude/skills/toolkit-ops/checks/` (`$OPS` below) decide whether it worked, and the toolkit-ops debug loop (`reference/debug-playbook.md`) drives failure triage. Don't re-implement those checks inline. When a check is missing or wrong, fix it in toolkit-ops (Phase 8 step 5) so the next run inherits it.

`$OPS` = `.claude/skills/toolkit-ops/checks`. All its scripts are read-only, accept `--json --quiet --timeout N`, and append to one results file per shell (`$TOOLKIT_OPS_RESULTS`), so a whole phase yields one summary.

## Tools and MCP servers by phase

MCP tools are deferred: load them with `ToolSearch` (`select:mcp__red-hat-docs__redhat_docs_search`, `+atlassian`, ...) before calling. Run `claude mcp list` once at the start and record which servers are down in the run log. If one is down, use the fix in the *Auth fixes* table of `~/.claude/skills/tool-router/shared-rules.md` (user-local, if present), fall back to the next source and keep going. Subagents inherit the MCP servers, so research briefs can name them.

| Phase | Use | For |
|---|---|---|
| 1 Research | `rhoai-knowledge` skill, `red-hat-docs` MCP | release notes (TP/DP/removals/known issues), Supported Configurations, procedures; the authority for tiers |
| 1 Research | `rh-sc` `rhlifecycle_get` | lifecycle phases and dates for RHOAI, OCP, RHCL, Service Mesh and other pinned operators |
| 1 Research | `productpages` MCP | planned EA/GA dates for unreleased versions. Tag `[PP]`, internal: never in the repo |
| 1 Research | `atlassian` MCP (read-only) | status and fix version of known issues that hit toolkit paths (RHOAIENG-*, OCPBUGS-*) |
| 1 Research | `gh` | rhods-operator DSC types and odh-dashboard flags on the `rhoai-<target>` branch |
| 1 Research | `slack` MCP (read-only) | team discussion of the release (gotchas, EA findings). Internal context only, never a support statement |
| 2, 8 | `graphify query` / `graphify explain` | code locations for a changed item or a failing function (see `graphify-out/VERSION-TOUCHPOINTS.md`) |
| 5–7 | `toolkit-ops` checks (`$OPS`) | all readiness and platform verification |
| 6–7 | `playwright` MCP | dashboard checks with no API: flags visible with the right TP/DP label, catalog entries, demo UIs (Open WebUI chat, Playground). Screenshots to `/tmp/rhoai-bump/`, never the repo |
| 8 Debug | `rhoai-knowledge`, `rh-sc` `rhkcs_search`, `atlassian`, `slack` | the toolkit-ops debug loop: expected state from docs, then KCS, Jira and team threads for the exact error text |
| 8 Write-back | `compat-tracker`, `sonnet-scribe` | tracker rows and docs from verified facts |

Guardrails: read-only everywhere except the cluster under test. Never paste cluster hostnames, tokens, case content or Slack/Product Pages material into Jira, Slack, commits, PRs or the repo; tag such facts `[internal]` in the run log and strip them before anything leaves the session. Draft any Jira comment and show it before posting.

**Modes** (default `full`):

| Mode | Phases |
|---|---|
| `plan` | 1–2 (research and change plan only; no edits) |
| `update` | 1–4 (edit the toolkit and run static tests; no cluster) |
| `test` | 5–8 against the version already supported, for regression or z-stream validation |
| `full` | 1–8 |

Write progress to a run log: `docs/test-reports/rhoai-<target>-<YYYY-MM-DD>.md`, using the report template at the end. If the session is interrupted, read the log and resume from the last completed phase.

---

## Phase 1: Research what changed
1. Run the `compat-tracker` skill in **full review** mode, scoped to `<target>` and the version before it. Release-note chapters must include **Technology Preview**, **Developer Preview**, **Support removals** and **Known issues**, plus Supported Configurations, the lifecycle API, the operator catalog (including the `beta` channel for EA), rhods-operator DSC types, and odh-dashboard flag definitions on the `rhoai-<target>` branch.
2. Produce a **change digest**: new, renamed and removed DSC components and fields; CRD API version changes; dashboard flags (added, removed, tier or default changed); operator channel and minimum version changes (RHCL, Service Mesh, cert-manager, Kueue, LWS, GPU); OCP support window; image and modelcar path changes; deprecations; known issues that hit toolkit paths.

## Phase 2: Impact analysis and plan (approval gate)
1. Run an `Explore` agent ("very thorough") that receives the digest and returns, for every changed item, all repo locations (`file:line`) that reference it: scripts, `lib/functions`, `lib/utils/rhoai-version.sh`, `lib/manifests/**`, `demo/**`, Makefile, menus, docs, `.cursor/rules`.
2. Run `opus-planner` with the digest and the impact list. The plan must cover:
   - **Version plumbing:**
     - Add a version helper. Prefer a generic `rhoai_version_ge X.Y` over a new `is_rhoai_XY_or_higher`. If only the old per-version style exists, add the new one in the same style and note the refactor.
     - Add a new installer, or a profile if `lib/versions/` exists.
     - Add a new DSC manifest or overlay, and new dashboard config, RHCL operator and channel manifests.
   - **Removals:** every code path that writes a removed field or API gets a version gate.
   - **Pins:** image, modelcar and channel bumps, in `lib/versions/images.env` if it exists.
   - **vLLM image defaults:** on the target cluster run `source lib/functions/vllm-image.sh; print_rhoai_vllm_defaults` and refresh `lib/manifests/defaults/vllm-images.conf` (the RHOAI-bundled vLLM images, `RHOAI_VLLM_DEFAULT_*`, and the RHOAI version in its header comment). Re-check the community fallbacks (`RHOAI_VLLM_COMMUNITY_GEMMA4`, `RHOAI_VLLM_COMMUNITY_OMNI`) and the template-name map in `lib/functions/vllm-image.sh`. The drift guard in `tests/test-lib-regressions.sh` fails if any digest elsewhere differs from this file.
   - **Demos:** demo changes for API or flag changes.
   - **toolkit-ops checks:** re-verify `reference/expected-state.md` against the Phase 1 digest; add the target's case in `$OPS/check-platform.sh` (DSC manifest `datasciencecluster-v3-<XY>.yaml`, the lifecycle `case` that currently WARNs "no support yet", operator channels); extend version gates in `check-*.sh` and the `rhoai>=X.Y` conditions in `demo-specs.conf` / `notebook-specs.conf`; add fixtures for new rules in `tests/make-fixture.py`.
   - **Verification:** the static tests from Phase 4 as verification commands.
3. Show the plan to the user and **wait for approval**. In `plan` mode, stop here and save the plan to the run log.

## Phase 3: Apply updates
1. Run `sonnet-executor` with the approved plan **verbatim**, plus a context digest: user constraints, the tracker items in scope, and the rules from `.cursor/rules/*.mdc`. Those rules are: manifests are the source of truth, use the `os-compat.sh` wrappers, and gate version-specific code with version checks.
2. Escalation follows `planning-workflow` Phase 5. Round 1 retries with the advisor. Round 2 sends the failure to `opus-planner` for a revised plan. Stop after 2 rounds and report.

## Phase 4: Static tests (no cluster)
Run these yourself in the main thread and record the results:
```bash
# Shell syntax for every script
find scripts lib demo rhoai-toolkit.sh -name '*.sh' -print0 | xargs -0 -n1 bash -n
# Lint if available (record, don't block on style-only warnings)
command -v shellcheck && shellcheck -S warning scripts/*.sh lib/functions/*.sh lib/utils/*.sh
# Every kustomization builds
find lib/manifests demo -name kustomization.yaml -exec dirname {} \; | while read d; do oc kustomize "$d" >/dev/null || echo "KUSTOMIZE FAIL: $d"; done
# Every YAML parses
find lib/manifests demo -name '*.yaml' -print0 | xargs -0 -n1 yq e '.' >/dev/null
# Templates render with dummy values (catch unbalanced ${VARS})
for t in $(find lib/manifests -name '*.tmpl'); do envsubst < "$t" | yq e '.' >/dev/null || echo "TEMPLATE FAIL: $t"; done
# Standalone manual guide still in sync with manifests
python3 .claude/skills/manual-setup-configs/render.py --check
# Removed/deprecated identifiers still written ungated (deny-list from the Phase 1 digest)
grep -rnE '<removed-field-1>|<removed-field-2>' scripts lib demo
# Repo offline suites (same as the CLAUDE.md pre-push list) + toolkit-ops self-test (fake oc, asserts read-only)
bash tests/test-lib-regressions.sh
KUBECONFIG=/dev/null bash tests/test-external-model-render.sh
bash .claude/skills/toolkit-ops/tests/run-tests.sh
```
In `update` mode, stop here and report.

## Phase 5: Preflight on the test cluster (permissions gate)
**Never test on a customer or shared cluster.** Use a disposable cluster, for example an RHDP sandbox. For EA targets, install from the `beta` channel.
1. Show the user the target and get explicit confirmation before any mutating command:
   ```bash
   oc whoami --show-server; oc whoami; oc get clusterversion -o jsonpath='{.items[0].status.desired.version}{"\n"}'
   ```
2. Run the toolkit-ops preflight (identity, cluster-admin, OCP window, ClusterOperators, CSRs, GPU allocatable/taints/MachineSets, DRA nodes, default StorageClass, no ODH/OSSM2), then confirm the target channel exists:
   ```bash
   export TOOLKIT_OPS_RESULTS=/tmp/rhoai-bump/ops-results.tsv; : > "$TOOLKIT_OPS_RESULTS"
   bash $OPS/check-infra.sh [--aws]
   oc get packagemanifest rhods-operator -n openshift-marketplace -o jsonpath='{.status.channels[*].name}{"\n"}'
   ```
   Any `infra/*` FAIL blocks Phase 6: triage it with the toolkit-ops debug loop first. The GPU rows decide the Phase 7 skip rules.
3. Check Claude Code permissions. The project allowlist (`.claude/settings.local.json`) already permits `oc`, `./scripts/*.sh` and `./demo/*/deploy.sh`. **Don't edit permission settings from this skill.** If prompts are excessive, suggest the user run `/fewer-permission-prompts`. Destructive steps (namespace deletion, `--delete`, uninstall, `cleanup-maas.sh`) always need the user's confirmation in this session.
4. Server-side dry run of all static manifests against the target cluster, which catches CEL and schema rejections:
   ```bash
   find lib/manifests -name '*.yaml' ! -path '*/templates/*' | while read f; do oc apply --dry-run=server -f "$f" >/dev/null 2>/tmp/dr.err || echo "DRYRUN FAIL: $f: $(head -1 /tmp/dr.err)"; done
   ```
   CRD-not-found failures for components that aren't installed yet are expected before Phase 6. Re-run the failures after install.

## Phase 6: Platform install and verification
1. Install with the target installer, in tmux, logging to `/tmp/rhoai-bump/install.log`. For 3.5, for example:
   `./scripts/install-rhoai-<XY>.sh --channel <stable-X.Y|beta> --enable-tp-features --enable-observability`
2. Verify with toolkit-ops (operators/CSVs/channels/InstallPlans, DSCI, DSC phase and every component, upgrade gates, dashboard flags incl. DP labelling and removed flags, HardwareProfiles, Gateways, S3, serving, MaaS incl. `diagnose-maas.sh --json`):
   ```bash
   bash $OPS/run-all.sh --phases infra,platform,serving,maas \
     --report docs/test-reports/toolkit-ops-rhoai-<target>-$(date +%F)-platform.md
   ```
   Plus two checks toolkit-ops doesn't cover:
   ```bash
   ./scripts/verify-maas.sh            # MaaS E2E (deploys a simulator, creates API keys: ask first)
   oc get apirequestcounts -o json | jq -r '.items[]|select(.status.removedInRelease!=null and .status.requestCount>0)|.metadata.name'   # deprecated APIs in use
   ```
   Dashboard: with `playwright`, open the dashboard as a non-admin user and confirm the enabled TP/DP features show with the right labels (the flags exist in config is not the same as the UI shows them).
   A FAIL that comes from the new version itself (expected state changed, not a broken install) means the toolkit-ops check is stale: fix it in Phase 8 step 5, don't paper over it here.
3. Re-run the failures from Phase 5's dry run.
4. **Upgrade path, y-stream only:** on a second cluster, or after a fresh-install pass, install the previous version, then switch the Subscription channel to the target. Re-run step 2 to validate that upgrades work, not just fresh installs. `platform/upgrade-gates` FAILs: remediate, never bulk-ack (toolkit-ops rule 3).

## Phase 7: Demo regression (deploy, smoke test, clean up)
Use the test matrix in `demo-test-matrix.md` (next to this file). For each demo, in the matrix order, which respects dependencies (a model first, then consumers):
1. Skip demos whose prerequisites aren't met (GPU count, NGC key, external API keys) and record them as `SKIPPED (<reason>)`, not as failures.
2. Deploy using the matrix command, always with `-n <ns>` (toolkit-ops rule 5). Run long deploys in tmux with logs at `/tmp/rhoai-bump/demo-<name>.log`.
3. **Readiness:** `bash $OPS/check-demos.sh --demo <ops-name>` (the `ops` name from the matrix mapping table; resources, routes and built-in functional probes from `demo-specs.conf`). For demos with workbenches, also `bash $OPS/check-notebooks.sh --demo <ops-name>` (env injection, repo clone, imports, endpoint reachability). Add `--execute` only with the user's approval (it runs notebook code). Demos with no `ops` name use the matrix's inline Ready check.
4. **Functional:** the matrix's Func check, where it goes beyond the toolkit-ops probes (429 past a token limit, pipeline run Succeeded, trace in MLflow, OLS tool call). UI-only checks (catalog entries, feature store in the dashboard, chat in Open WebUI) via `playwright`.
5. Check demo RBAC where the matrix lists a service account: `oc auth can-i <verb> <resource> --as=system:serviceaccount:<ns>:<sa> -n <ns>`.
6. Record PASS / FAIL / SKIPPED, timings, and the first error line in the run log. The toolkit-ops results accumulate in `$TOOLKIT_OPS_RESULTS`.
7. Clean up with the matrix's cleanup command **only if the user chose clean-as-you-go** (ask once at the start of Phase 7). Otherwise leave demos deployed for inspection.

At the end of Phase 7, one consolidated report: `bash $OPS/run-all.sh --phases demos,notebooks --report docs/test-reports/toolkit-ops-rhoai-<target>-$(date +%F)-demos.md` (only meaningful if demos were left deployed). Link both toolkit-ops reports from the run log.

`--demos core` = the demos marked **core** in the matrix. `--demos <list>` = comma-separated matrix names.

## Phase 8: Fix loop, docs, report
1. For each FAIL, run the **toolkit-ops debug loop** (`toolkit-ops/SKILL.md` "Debug loop") in the main thread: the check's hint, the `reference/debug-playbook.md` row and its read-only evidence commands, `docs/TROUBLESHOOTING.md` / `docs/bugs/` / the tracker, then fact-check the expected state with `rhoai-knowledge` (live `red-hat-docs`). For an error with no docs match, search `rhkcs_search` (rh-sc), Jira (atlassian, read-only) and Slack (read-only) for the exact error text. Classify it: environment, toolkit bug, product known issue, or doc conflict.
2. For toolkit bugs, send `opus-planner` the demo name, the failing check id, the evidence and classification from step 1, the log excerpt and the relevant files. It returns a fix plan. Get user approval, apply with `sonnet-executor`, and re-run **that check only** (`$OPS/check-demos.sh --demo <x>` or the matching script). At most 2 rounds per demo. After that, record it as an open item.
3. Upstream bugs (not toolkit bugs): add a `docs/COMPATIBILITY-TRACKER.md` row (`compat-tracker` mode A), with a Jira ID if known and the workaround.
4. Environment problems (stopped GPU nodes, CSR backlog, expired token): fix with the playbook's toolkit command (user approval) and re-run; they aren't toolkit findings.
5. **Keep toolkit-ops current.** If a check was wrong for the new version, or a new failure mode had no playbook row, update `$OPS/*.sh` / `*-specs.conf`, `reference/debug-playbook.md` and `reference/expected-state.md`, add a fixture + assertion, and run `bash .claude/skills/toolkit-ops/tests/run-tests.sh`. If a matrix Func check was validated and can be expressed as a `demo-specs.conf` `probe`, move it there and point the matrix at it.
3. Docs: give `sonnet-scribe` an exact facts digest to update:
   - `scripts/README.md`
   - affected `docs/guides/**`
   - `docs/TROUBLESHOOTING.md`
   - `.cursor/rules/rhoai-versions.mdc`
   - the demo READMEs

   Review its diff before finishing. Then run `/manual-setup-configs --refresh`, which creates the new-version doc for a y-stream, and refresh `TOOLKIT-CONTEXT.md` (`toolkit-context` skill, update mode).
4. Finalise the run log (template below) and summarise for the user: pass/fail matrix, changes made, open items, and recommended next steps.
5. **Never commit or push without the user asking.** Offer a commit message drafted by `sonnet-scribe`.

---

## Run log template (`docs/test-reports/rhoai-<target>-<date>.md`)
```markdown
# RHOAI <target> toolkit validation -- <date>
Mode: <mode> · Cluster: <server> (OCP <ver>, RHOAI <csv>) · Channel: <channel> · GPUs: <type x count>
Baseline commit: <sha> · Phases completed: <n>/8
MCP servers unavailable: <none | list> · toolkit-ops reports: <platform.md>, <demos.md>

## Change digest
## Changes applied (file -> summary)
## Static tests (Phase 4): <pass/fail per check>
## Platform verification (Phase 6): CSVs / DSC conditions / dashboard flags / MaaS / deprecated APIs
## Demo matrix (Phase 7)
| Demo | Result | Deploy time | Readiness | Functional | RBAC | Notes / first error |
## Fixes (Phase 8)
## Open items (-> tracker IDs)
```

## Rules
- Approval gates: Phase 2 (plan), Phase 5 (cluster identity), every destructive command, every Phase 8 fix.
- Keep the version facts and the tier labels (GA/TP/DP) consistent across tracker, rules, setup docs and context.
- Don't remove support for a version still in Full Support or EUS. Retire EOL versions only with user approval (move the scripts to `legacy/`).
- Readiness and platform checks live in toolkit-ops (`$OPS`), not in this file or the matrix. `scripts/test-demos.sh` is superseded by `$OPS/run-all.sh`; don't build it. The matrix keeps only what toolkit-ops doesn't do: deploy order, prerequisites and skip rules, deeper functional checks, RBAC and cleanup.
