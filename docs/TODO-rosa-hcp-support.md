# TODO: ROSA (HCP and classic) support in the toolkit

Status: **planned, not started**. Written on 2026-12-02 after installing RHOAI 3.5 on a ROSA HCP
cluster (a customer ROSA HCP PoC cluster, OCP 4.22.22, ap-northeast-1) for a customer PoC.

The RHOAI 3.5 docs list ROSA classic and ROSA HCP as supported platforms for OpenShift AI Self-Managed
(Installing and uninstalling OpenShift AI Self-Managed 3.5, §3.1.1 Platform requirements, lastModified
2026-11-27). The toolkit assumes a self-managed OCP cluster built with `openshift-install`: MachineSets,
an editable `oauth/cluster`, an in-cluster ingress operator, and Route53 zones in the customer account.
On ROSA HCP that assumption fails in several places, often silently because of `set -e` combined with
`2>/dev/null`.

## What already works / was fixed (2026-12-02, uncommitted at time of writing)

| Change | File | ROSA-specific? |
|---|---|---|
| Ingress-operator `ISTIO_VERSION` lookup no longer aborts when the deployment is absent (HCP runs it in the hosted control plane) | `lib/functions/rhcl-install.sh:190` | **Yes** |
| `oc_apply_retry` reads stdin only when called with no args; exit code captured without tripping `set -e` (made non-TTY/background runs fail silently) | `lib/utils/common.sh:50,62` | No |
| Phase 1 skip now also requires Authorino TLS enabled (an interrupted run left TLS unconfigured) | `scripts/setup-maas.sh` `phase1_rhcl` | No |
| Gateway-access namespace labels re-applied after Phase 4 (namespaces don't exist when the installer runs phases 1-2 pre-RHOAI) | `scripts/setup-maas.sh` `label_gateway_namespaces` | No |
| Authorino TLS EnvoyFilter workaround as a manifest (MaaS returns HTTP 500 until the first LLMInferenceService) | `lib/manifests/rhcl/maas-gateway-authn-ssl-envoyfilter.yaml` | No |
| Hardware profile template pinned to a GPU model (`nvidia.com/gpu.product`) for mixed-GPU clusters | `lib/manifests/templates/hardwareprofile-gpu-product.yaml.tmpl` | No (but typical on ROSA with several GPU machine pools) |

Working install command on ROSA HCP today (manual flags, no auto-detection):

```bash
scripts/install-rhoai-35.sh --channel stable-3.5 --skip-node-scaling --skip-admin-user
```

## Gap inventory

### 1. Platform detection: none exists
Nothing in `lib/` detects ROSA or HCP. Every gap below depends on detecting it first.

Signals (read-only, available to cluster-admin):
- HCP: `oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}'` = `External`
  (confirmed on the PoC cluster).
- Known limit (implemented detection, `lib/utils/platform-detect.sh`): `External` + `AWS` is classed as
  `rosa-hcp`, so a non-ROSA ACM/MCE hosted cluster on AWS is also treated as ROSA HCP. Skipping node scaling
  and the admin user is still right there; skipping Let's Encrypt may not be if that cluster owns its Route53
  zone. Override with `--platform ocp-aws` / `TOOLKIT_PLATFORM=ocp-aws`.
- ROSA (classic or HCP): to be confirmed. Candidates are the `openshift-backplane` / `openshift-ocm-agent-operator`
  namespaces, or `infrastructure.status.platformStatus.aws.resourceTags` containing
  `red-hat-managed=true` / `api.openshift.com/*`. **Verify against the ROSA docs before relying on any of these.**

### 2. Node scaling uses MachineSets (HCP has none; ROSA classic should use machine pools)
- `lib/functions/install-common.sh:268` `scale_cluster_nodes()`: scales and creates MachineSets. It is skipped today
  only via `--skip-node-scaling`.
- `scripts/create-gpu-machineset.sh`, `lib/menus/gpu.sh`, `lib/functions/operators.sh:76` (hint text),
  `scripts/setup-node-scheduler.sh`, `scripts/deploy-demo-environment.sh`, `scripts/integrated-workflow-v2.sh`,
  `demo/nim-demo/deploy.sh`, `demo/dra-gpu-demo/deploy.sh`.
- ROSA equivalent: `rosa create machinepool -c <cluster> --name gpu-xxx --instance-type g6e.2xlarge --replicas N
  [--taints nvidia.com/gpu=:NoSchedule] [--labels ...]`, and `rosa edit machinepool --replicas`.

### 3. Identity providers are patched into `oauth/cluster` (OCM manages them on ROSA)
- `lib/functions/install-common.sh:155,208` `create_admin_user()`: skipped today only via `--skip-admin-user`.
- `scripts/setup-users.sh:150-167`, `lib/functions/user-management.sh:128-144`,
  `lib/functions/workshop-setup.sh:35-76` (`--setup-users`, `--num-users`).
- ROSA equivalent: `rosa create idp -c <cluster> --type htpasswd --name <idp> --users user1:pw,...`
  (or `--from-file`), `rosa create user`/`rosa grant user`, and `oc adm groups` for `rhods-admins`/`rhods-users`
  (groups are still in-cluster). The ROSA `cluster-admin` user (from `rosa create admin`) is not kubeadmin, so
  it already satisfies the RHOAI "kubeadmin is not allowed" rule.

### 4. GPU start/stop uses `aws ec2 stop/start-instances`
- `scripts/manage-gpu-nodes.sh:146,206,291`. On ROSA, nodes belong to a machine pool, so stopping an instance
  behind the platform's back may get it replaced or flagged (to verify). The ROSA-native approach is
  `rosa edit machinepool --replicas 0|N`, or autoscaling with `--min-replicas 0`.

### 5. Let's Encrypt via Route53 DNS-01 cannot work on ROSA
- `scripts/setup-letsencrypt-tls.sh:75,93,325`, called from the installer's `create_gateway_tls_secret`.
- The `*.openshiftapps.com` zone lives in Red Hat's account, not the customer's. On the PoC cluster the
  installer **found unrelated local AWS credentials (a different account) and prompted to use them**. It only
  fell back to a self-signed (router-ca) cert because stdin was `/dev/null`. On ROSA it should skip straight
  to the router-ca path without probing AWS credentials.

### 6. Checks give false results on HCP
- `.claude/skills/toolkit-ops/checks/check-infra.sh:50-54` `infra/identity-provider`: always FAIL on HCP
  (`oauth/cluster` has no `spec.identityProviders` there).
- `check-infra.sh:118,124-128`: capacity and GPU hints say "scale a MachineSet"; the GPU check looks up
  MachineSets to explain missing GPUs.
- `check-infra.sh` kubeadmin logic: confirm the behaviour is right for the ROSA `cluster-admin` user.

### 7. Cluster provisioning paths are `openshift-install` only
- `scripts/openshift-installer-master.sh`, `scripts/integrated-workflow-v2.sh`, `lib/utils/aws-checks.sh`,
  `scripts/cleanup-all.sh`, `lib/utils/config-manager.sh`. Out of scope at first: assume the ROSA cluster
  already exists (created through the console, `rosa create cluster`, or
  https://github.com/rh-mobb/validated-pattern-terraform-rosa).

### 8. `set -e` + `2>/dev/null` silent exits (general, but ROSA surfaces them)
About 30 bare `var=$(oc get ... 2>/dev/null)` assignments without `|| true` in the install path
(`install-common.sh`, `install-rhoai-35.sh`, `setup-maas.sh`). Each one kills the installer with no message
when its object is missing. Highest risk on a fresh cluster: `install-rhoai-35.sh:496` (Perses statefulset)
and `setup-maas.sh:508` (`maastenantconfig`).

## Plan

### Phase A: detection helper (prerequisite)
1. Add `lib/utils/platform-detect.sh` with `is_hcp_cluster`, `is_rosa_cluster`, and `detect_platform`
   (returns `rosa-hcp | rosa-classic | ocp-aws | ocp-other`), cached in an env var. Read-only `oc get` only.
2. Add `require_rosa_cli` (checks that `rosa` is installed and `rosa whoami` succeeds, that the cluster name
   resolves via `rosa describe cluster`, and prints `rosa login --use-auth-code` when it doesn't).
3. **Verify:** unit tests with a fake `oc` returning `controlPlaneTopology: External` / `HighlyAvailable`.

### Phase B: installer auto-adapts (smallest change with the biggest effect)
1. `install-rhoai-35.sh` (and `install-rhoai-34.sh`, `install-common.sh`): on ROSA, set
   `SKIP_NODE_SCALING=true` and `SKIP_ADMIN_USER=true` by default, and print why plus the `rosa` equivalents.
2. `create_gateway_tls_secret`: on ROSA, skip Route53/Let's Encrypt and never probe local AWS credentials.
3. Sweep the bare `var=$(oc ...)` assignments in the install path (gap 8); add `|| true` where empty is valid.
4. **Verify:** a fresh install on ROSA HCP **with no skip flags**, run in the background (non-TTY), completes
   with EXIT=0. Then `checks/run-all.sh` passes.

### Phase C: ROSA-native node and user management
1. `create-gpu-machineset.sh` → add a ROSA branch (or a new `scripts/create-gpu-machinepool.sh`) wrapping
   `rosa create machinepool` with instance type, replicas, GPU taint and labels. Default to a
   `nvidia.com/gpu=:NoSchedule` taint so platform pods stay off GPU nodes. On the PoC cluster, untainted GPU pools
   left about 2.5 CPU per L40S node used by RHOAI/MaaS pods.
2. `manage-gpu-nodes.sh start|stop` → on ROSA use `rosa edit machinepool --replicas`.
3. `setup-users.sh` / `workshop-setup.sh` / `user-management.sh` → on ROSA use `rosa create idp --type htpasswd`
   (create, or add users to an existing IdP), then create and bind groups in-cluster as today.
4. All `rosa` calls are mutating; keep them behind the same confirmations/flags the scripts already use.
5. **Verify:** create a GPU pool, scale it to 0 and back, and create 5 workshop users who can log in to the RHOAI
   dashboard.

### Phase D: checks and tests
1. `check-infra.sh`: on HCP, report `infra/identity-provider` as INFO/PASS ("managed by OCM; verify with
   `rosa list idps`"). Make capacity/GPU hints platform-aware (machine pools vs MachineSets). Add an
   `infra/platform` INFO row.
2. Add an HCP fixture to `.claude/skills/toolkit-ops/tests/make-fixture.py` and assertions in
   `tests/run-tests.sh`. Also assert that no `rosa` mutating verb is called by the checks.
3. Optionally, a `check-infra.sh --rosa` mode: `rosa describe cluster`, `rosa list machinepools`, and IdP
   presence (read-only, needs `rosa login`).

### Phase E: docs and tracking
1. `docs/TROUBLESHOOTING.md`: add entries for the silent installer exits (ingress-operator on HCP,
   `oc_apply_retry` non-TTY), MaaS TLS skipped after an interrupted run, and HTTP 500 before the first model
   (link the new manifest).
2. `docs/COMPATIBILITY-TRACKER.md` (via the `compat-tracker` skill): add a row "ROSA HCP supported by RHOAI 3.5 but
   not by the toolkit's node/IdP paths", and a row for the MaaS authn-ssl EnvoyFilter only being created after
   the first LLMInferenceService.
3. `scripts/README.md` and `docs/guides/rhoai-3.5/RHOAI-35-MANUAL-SETUP-CONFIGS.md`: add a "ROSA" section
   (prerequisites: `rosa` CLI + OCM login; command mapping table).
4. `TOOLKIT-CONTEXT.md` (via the `toolkit-context` skill): add a note on the platform detection helper.
5. Hand the doc work to `sonnet-scribe` with the exact facts from this file.

## Open questions (resolve with rhoai-knowledge / ROSA docs before Phase C)
- What is the reliable ROSA (classic vs HCP) detection signal from inside the cluster?
- On ROSA, does stopping an EC2 instance behind a machine pool trigger node replacement?
- Does ROSA classic expose MachineSets in a way the toolkit could safely scale, or should it always use `rosa`?
- Should `rosa create idp` reuse the `cluster-admin` htpasswd IdP or create a separate `workshop-users` IdP?
- Is the authn-ssl EnvoyFilter workaround still needed on RHOAI 3.5.x / 3.6, or has odh-model-controller started
  creating it at MaaS enablement time? If still needed, should `setup-maas.sh` apply it automatically (see the
  TROUBLESHOOTING note at `docs/TROUBLESHOOTING.md:326`)?

## Test environment
A customer ROSA HCP PoC cluster (ap-northeast-1) is a customer PoC cluster, so **do not use it for toolkit
testing**. Request a separate RHDP ROSA HCP environment for Phases B-D.
