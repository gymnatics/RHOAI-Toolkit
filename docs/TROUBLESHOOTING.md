# Troubleshooting Guide

Quick reference for common issues and solutions across OpenShift installation, RHOAI, model deployment, and MaaS.

---

## OpenShift Installation

### Pull Secret Issues

**Error:** Script hangs after pasting pull secret

**Fix:** Use file path instead — when prompted, select Option 2 and enter `~/Openshift-installation/pull-secret.txt`

### SSH Key Errors

**Error:** `syntax error near unexpected token '('`

**Fix:** Fixed in current script. Select Option 1 to generate a new key, or re-download the latest script.

### Domain Errors

**Error:** `no public route53 zone found matching name "example.com"`

**Fix:** Use your actual domain (e.g., `example.opentlc.com`), not just `example.com`.

### Subnet Errors

**Error:** `no private subnets found`

**Fix:** Fixed in current script. If you see this, clean up and re-run:
```bash
./cleanup-failed-install.sh
./openshift-installer-master.sh
```

### AWS Credential Errors

**Error:** `AWS credentials not configured`

**Fix:** Run `./openshift-installer-master.sh` and select option 1 (Configure AWS Credentials).

### Quota Exceeded

**Error:** `Service quota exceeded`

**Fix:** Check quotas via `./openshift-installer-master.sh` option 3, then request increases at https://console.aws.amazon.com/servicequotas/

### macOS Security Warning

**Error:** `Apple could not verify "openshift-install"`

**Fix:** `xattr -rc .` or run `./fix-macos-security.sh`

---

## RHOAI Components

### RHOAI Subscription Shows Literal `${INSTALL_PLAN_APPROVAL}`

**Symptom:** The RHOAI operator Subscription shows `${INSTALL_PLAN_APPROVAL}` as the Update Approval value instead of `Automatic` or `Manual`.

**Cause:** The `install_rhoai_operator()` function in `install-common.sh` was only substituting `${RHOAI_CHANNEL}` via `envsubst`, leaving `${INSTALL_PLAN_APPROVAL}` unresolved in the manifest template.

**Fix (already applied in toolkit):** The `envsubst` call now includes both variables. To fix an already-affected cluster:
```bash
oc patch subscription rhods-operator -n redhat-ods-operator \
  --type merge -p '{"spec":{"installPlanApproval":"Automatic"}}'
```

### Cluster Restart — "Could not load component state"

After stopping and restarting your AWS environment, the RHOAI dashboard shows errors and operators show "Unknown" status.

**Quick diagnosis:**
```bash
oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="Ready")]}'
```

**Common fixes:**

1. **Kueue issues** (most common):
   ```bash
   oc patch datasciencecluster default-dsc --type=merge \
     -p '{"spec":{"components":{"kueue":{"managementState":"Removed"}}}}'
   ```

2. **LWS "Unknown" or multiple OperatorGroups:**
   ```bash
   oc delete operatorgroup --all -n openshift-lws-operator
   # Then recreate a single OperatorGroup matching the namespace name
   ```

3. **Pending InstallPlans:**
   ```bash
   oc get installplan -n openshift-operators
   oc patch installplan <name> -n openshift-operators --type merge --patch '{"spec":{"approved":true}}'
   ```

### Kueue — "Kueue is disabled in this cluster"

Model deployment fails because Kueue is set to `Removed` instead of `Unmanaged`.

**Fix:**
```bash
# Set Kueue to Unmanaged (not Removed, not Managed)
oc patch datasciencecluster default-dsc --type='merge' \
  -p '{"spec":{"components":{"kueue":{"managementState":"Unmanaged","defaultClusterQueueName":"default","defaultLocalQueueName":"default"}}}}'

# Enable in dashboard
oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications \
  --type merge -p '{"spec":{"dashboardConfig":{"disableKueue":false}}}'
```

**Note:** Kueue requires cert-manager. If you see `cert-manager is not installed`, install it first via `./rhoai-toolkit.sh` or `lib/functions/operators.sh`.

**Key gotchas:**
- Package name is `kueue-operator` (not `openshift-kueue-operator`)
- Channel is `stable-v1.3` (not `stable`)

### LWS — "Multiple OperatorGroup" or "Unknown" Status

**Root cause:** Duplicate OperatorGroups in `openshift-lws-operator` namespace.

**Fix:**
```bash
oc delete operatorgroup --all -n openshift-lws-operator
cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-lws-operator
  namespace: openshift-lws-operator
spec:
  targetNamespaces:
  - openshift-lws-operator
EOF
```

**Key gotchas:**
- Package name is `leader-worker-set` (not `lws-operator`)
- Channel is `stable-v1.0` (not `stable`)
- OperatorGroup name must match the namespace name

### Authorino Service Not Created (Fresh Clusters)

On fresh clusters (< 1 hour old), Kuadrant may fail to create Authorino due to CRD caching.

**Symptoms:** Installation hangs at "Waiting for Authorino service..."

**Fix:** The scripts handle this automatically. Manual fix:
```bash
oc delete pod -l control-plane=controller-manager -n kuadrant-system
sleep 30
oc get svc/authorino-authorino-authorization -n kuadrant-system
```

### Dashboard Route Not Created

Dashboard pods are running but no route exists. Common on fresh RHOAI installs.

**Fix:** The scripts handle this automatically. Manual fix:
```bash
cat <<'EOF' | oc apply -f -
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: rhods-dashboard
  namespace: redhat-ods-applications
  labels:
    app: rhods-dashboard
spec:
  port:
    targetPort: https
  tls:
    insecureEdgeTerminationPolicy: Redirect
    termination: reencrypt
  to:
    kind: Service
    name: rhods-dashboard
    weight: 100
  wildcardPolicy: None
EOF
```

### Machine Stuck in `Deleting` — Drain Blocked by `rhods-dashboard` PodDisruptionBudget (SingleReplica Control Plane)

**Symptom:** A worker Machine stays in phase `Deleting` for days after scaling a MachineSet down. The node is `SchedulingDisabled`. The machine-api-controllers log shows:
```
drain failed ... error when evicting pods/"rhods-dashboard-..." -n "redhat-ods-applications": global timeout reached: 20s
```

**Cause:** On clusters whose Infrastructure `controlPlaneTopology` is `SingleReplica` (single control-plane node, e.g. some RHDP sandboxes), the RHOAI operator runs `rhods-dashboard` with 1 replica, but the `rhods-dashboard` PodDisruptionBudget has `minAvailable: 1`. ALLOWED DISRUPTIONS is therefore 0 and eviction is blocked forever.

**Check:**
```bash
oc get pdb rhods-dashboard -n redhat-ods-applications      # ALLOWED DISRUPTIONS 0
oc get deploy rhods-dashboard -n redhat-ods-applications   # 1/1
```

**Fix:** Delete the dashboard pod directly (a plain delete bypasses the PDB):
```bash
oc delete pod -n redhat-ods-applications -l app=rhods-dashboard
```
The dashboard is unavailable for about a minute while the new pod starts on another node; the Machine then finishes deleting.

---

## Model Deployment

### Hardware Profile Not Visible in Dashboard

**Common causes (in order):**

1. **Wrong namespace:** Profiles must be in the same namespace where you deploy models, not `redhat-ods-applications`.
   ```bash
   oc get hardwareprofile -n $(oc project -q)
   ```

2. **Missing labels:** Profile needs `app.opendatahub.io/hardwareprofile: "true"`.

3. **Scheduling constraints hiding it:** If profile has `nodeSelector` for GPU and no GPU nodes exist, it's hidden.

**Quick fix:** `./scripts/fix-hardware-profile.sh` or `./scripts/create-hardware-profile.sh <namespace>`

### Model Shows "No hardware profile" in the Dashboard

**Symptom:** The model is running, but the dashboard shows "No hardware profile" for it. toolkit-ops `check-serving` reports INFO "No hardware profile in dashboard".

**Cause:** The InferenceService/LLMInferenceService has no `opendatahub.io/hardware-profile-name` and `opendatahub.io/hardware-profile-namespace` annotations (`-resource-version` is optional for display). Models deployed by older toolkit versions don't set them.

**Fix:** Redeploy with the current toolkit, or annotate by hand. CPU models use `default-profile`, GPU models use `gpu-profile`. Never give a CPU model `gpu-profile`, because the webhook adds GPU scheduling to it.
```bash
oc annotate inferenceservice <name> -n <ns> --overwrite \
  opendatahub.io/hardware-profile-name=default-profile \
  opendatahub.io/hardware-profile-namespace=redhat-ods-applications
```
(Use `llminferenceservice` for LLMInferenceService.) A CPU model with `default-profile` does not restart. A GPU model with `gpu-profile` restarts once, because the webhook adds the GPU request and nodeSelector to the pod spec. The profile must exist: `lib/functions/hardware-profile.sh` `ensure_hardware_profile` creates it from `lib/manifests/rhoai/hardware-profile-{default,gpu}.yaml`. In Kueue-managed namespaces, profiles with nodeSelector/tolerations are not supported.

### Admission Webhook Denied: `hardware profile "X" not found`

**Symptom:** Creating an InferenceService fails with `admission webhook ... denied the request: hardware profile "nvidia-gpu" not found in namespace redhat-ods-applications`.

**Cause:** The odh-model-controller webhook rejects an annotation that names a profile that doesn't exist. The older `inferenceservice-{oci,s3,pvc}.yaml.tmpl` templates named `nvidia-gpu`, which the toolkit never creates.

**Fix:** Use a profile that exists (`oc get hardwareprofile -n redhat-ods-applications`). The templates now use `gpu-profile`, and `scripts/serve-model.sh` creates it if missing. To create it by hand: `oc apply -f lib/manifests/rhoai/hardware-profile-gpu.yaml`.

### VLLM_ADDITIONAL_ARGS — "/bin/bash: --: invalid option"

Setting `VLLM_ADDITIONAL_ARGS` via the RHOAI Dashboard UI fails because bash interprets `--` flags before passing them to vLLM.

**Fix:** Deploy via YAML instead of the UI. For `InferenceService` (vLLM), use `args`:
```yaml
spec:
  predictor:
    model:
      args:
        - '--enable-auto-tool-choice'
        - '--tool-call-parser=hermes'
```

For `LLMInferenceService` (llm-d), use the env var in YAML (works when applied via `oc apply`, not via UI):
```yaml
env:
  - name: VLLM_ADDITIONAL_ARGS
    value: "--enable-auto-tool-choice --tool-call-parser=hermes"
```

---

## MinIO / Pipeline Server Storage

### MinIO Pod ImagePullBackOff — "unauthorized" Pulling `quay.io/minio/minio`

**Error:** MinIO pod shows `ImagePullBackOff` with `reading manifest latest in quay.io/minio/minio: unauthorized`.

**Cause:** MinIO images are no longer anonymously pullable.

**Fix:** Use SeaweedFS (`S3_BACKEND=seaweedfs`, the default) and re-run the demo deploy with `-n`; toolkit MinIO manifests now pin `quay.io/opendatahub/minio:RELEASE.2019-08-14T20-37-41Z-license-compliance`.

### DSPA Not Ready — ObjectStoreAvailable False (MinIO/SeaweedFS Mismatch)

**Error:** DSPA not `Ready`, `ObjectStoreAvailable` `False` with `dial tcp: lookup minio.<ns>.svc.cluster.local: no such host` or `access key ID you provided does not exist`.

**Cause:** DSPA points at MinIO while the namespace runs SeaweedFS, or a credentials secret was left over from MinIO.

**Fix:** Re-run `demo/automl-demo` or `demo/autorag-demo` `deploy.sh -n <ns>` (re-points to `seaweedfs-s3.<ns>.svc:8333` with `pipelines-s3-credentials`); for `pipeline-demo` run `setup_pipeline_server` with storage option 1.

### Pipeline Server: external S3 option prompts for access keys

**Symptom:** `setup_pipeline_server` ("existing external S3" option) asks for an access key and secret key even though the namespace already runs SeaweedFS.

**Cause (fixed 2026-12-07):** auto-detect only read `minio` / `aws-connection` secrets; the SeaweedFS keys live inside `s3.json` in `seaweedfs-s3-config`, so they were never matched. The option also did not set `S3_BACKEND`, so the bucket Job could target the wrong backend.

**Fix:** `get_storage_credentials <ns>` (`lib/functions/storage-backend.sh`) now looks, in order, at `seaweedfs-s3-config` (`s3.json` identity with the Admin action), secrets with `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` (preferring `pipelines-s3-credentials`, then `aws-connection-*`), then MinIO keys (`MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD`, lowercase `minio_root_*`, `accesskey`/`secretkey`). The manual prompt is only the fallback. `S3_BACKEND` is set from the selected deployment (`seaweedfs` or `minio`). Check the result with `oc get dspa -n <ns> -o jsonpath='{.items[0].status.conditions}'` (`ObjectStoreAvailable` and `Ready` should be `True`).

---

## MaaS / Rate Limiting (RHOAI 3.3 Tech Preview)

### Models Not Visible in "Models as a service" Tab

**Status:** Known bug in `maas-api` component (RHOAI 3.3.0). Models deploy and work via direct API, but don't appear in the MaaS dashboard tab.

**Workaround:** Access models directly via API:
```bash
TOKEN=$(oc create token default -n <namespace> --audience="https://kubernetes.default.svc" --duration=1h)
curl -sk "https://maas-api.apps.<cluster>/<namespace>/<model>/v1/chat/completions" \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"model":"<model>","messages":[{"role":"user","content":"Hi"}],"max_tokens":10}'
```

### Tier-Based Rate Limiting Not Working

Multiple interrelated issues prevent tier-based rate limiting from working out of the box:

1. **AuthPolicy override:** `odh-model-controller` creates a new AuthPolicy that overrides the one with tier lookup
2. **TokenReview doesn't return OpenShift groups:** Only system groups are sent to tier lookup
3. **UI creates conflicting individual TokenRateLimitPolicies** instead of one combined policy

**Complete fix (apply in order):**
```bash
# 1. Label gateway as not managed by RHOAI
oc label gateway maas-default-gateway -n openshift-ingress opendatahub.io/managed=false --overwrite

# 2. Remove conflicting AuthPolicy
oc delete authpolicy maas-default-gateway-authn -n openshift-ingress --ignore-not-found

# 3. Delete UI-created policies
oc delete tokenratelimitpolicy tier-free-token-rate-limits \
  tier-premium-token-rate-limits tier-enterprise-token-rate-limits \
  -n openshift-ingress --ignore-not-found

# 4. Apply combined TokenRateLimitPolicy
oc apply -f demo/maas-demo/manifests/tiers/tokenratelimitpolicy.yaml

# 5. Restart components
oc rollout restart deployment/authorino -n kuadrant-system
oc rollout restart deployment/limitador-limitador -n kuadrant-system
oc rollout restart deployment/maas-api -n redhat-ods-applications
```

**Important:** Don't use the Dashboard UI for tier management — use CLI only. This is expected to be fixed in RHOAI 3.4.

### UI and CLI Interference

The RHOAI Dashboard and CLI configurations interfere with each other. Changes in the UI overwrite CLI-configured rate limits, and CLI-configured limits don't appear in the UI.

**Rule of thumb:** Pick one interface (CLI recommended) and stick with it. The `demo/maas-demo/demo.sh` script applies all fixes automatically.

---

## RHOAI 3.6

### Upgrade from 3.5 resets dashboard / Feast / model registry to `Removed` (RHAI-12854)

**Symptom:** After the 3.5 → 3.6 OLM upgrade the DataScienceCluster shows `dashboard`, `feast` and `modelregistry` as `Removed`, and the corresponding components disappear.

**Cause:** Known issue RHAI-12854: the upgrade can reset these DSC component states to `Removed`.

**Fix:** Run the read-only preflight before approving the 3.6 InstallPlan; it records the current states. Print the workaround with:
```bash
./scripts/preflight-rhoai-36-upgrade.sh --print-workaround
```
The workaround (`lib/manifests/rhoai/upgrade-36-workaround.txt`): scale `rhods-operator` (namespace `redhat-ods-operator`) to 0 before approving the 3.6 InstallPlan, approve it, scale the operator back after the new CSV installs, then restore the recorded DSC states. The toolkit never runs this automatically. The upgrade source must be 3.5.3 or later; on an older 3.5.x, upgrade to the latest 3.5 first.

### Upgrade blocked: `trainingoperator` / `kserve.wva` Managed, `kserve.modelsAsService` Managed, or v1 in `storedVersions`

**Symptom:** `scripts/preflight-rhoai-36-upgrade.sh` exits non-zero, or `install-rhoai-36.sh` refuses to run on an existing 3.5.x install.

**Cause:** DSC v3 removes `trainingoperator` (use Trainer v2), `kserve.wva` and `kserve.modelsAsService` (use `aigateway.modelsAsAService`). DSC v1 is no longer served, so the DSC CRD must not list v1 in `status.storedVersions`.

**Fix:** Set `trainingoperator` and `kserve.wva` to a non-Managed state, and migrate MaaS to `aigateway.modelsAsAService` (`setup-maas.sh` migrates the old field). For v1 in `storedVersions`, the preflight prints `rhai-cli migrate run --migration dsc.storage-version.migrate` (image `registry.redhat.io/rhoai/rhai-cli-rhel9:v3.6`). Re-run the preflight until it exits 0, then pass `--upgrade-ack` to `install-rhoai-36.sh`.

### `install-rhoai-minimal.sh` says 3.6 is not supported

**Symptom:** `install-rhoai-minimal.sh` prints a message and exits when the cluster is on RHOAI 3.6.

**Cause:** The minimal installer does not support 3.6.

**Fix:** Use `./scripts/install-rhoai-36.sh`.

### DSC component reads come back empty on 3.6

**Symptom:** `oc get datasciencecluster ... -o jsonpath='{.spec.components.modelregistry.managementState}'` (or `feastoperator`, `dashboard.managementState`) prints nothing on 3.6.

**Cause:** `oc` returns the v3 storage version on 3.6. Paths moved: `dashboard.standard.managementState`, `aiHub` (was `modelregistry`), `data.featureStore` (was `feastoperator`), `aigateway.modelsAsAService`. Conditions were renamed (`AIHubReady`, `DataReady`, `MaaSPortalAvailable`).

**Fix:** In toolkit scripts use `dsc_component_state` / `dsc_set_component_state` / `dsc_condition_name` (`lib/utils/rhoai-version.sh`), which map logical names (`dashboard`, `modelregistry`, `feast`, `maas`, `llamastack`, `trainingoperator`) to v2 or v3 paths. By hand, read the v3 path.

### GPU model pod evicted: "The node was low on resource: ephemeral-storage"

**Symptom:** An LLMInferenceService with a large modelcar (for example gpt-oss-20b, ~41 GB image) never becomes Ready; the pod is evicted after the image pull, and `nfd-worker` pods on the same node are evicted too.

**Cause:** The GPU node's root disk is too small. Toolkit-created GPU MachineSets used to copy the worker MachineSet's disk (100 GB on RHDP/IPI defaults), and the image plus extraction crosses the kubelet eviction threshold.

**Fix:** New installs pass `--volume-size ${GPU_VOLUME_SIZE:-250}` to `scripts/create-gpu-machineset.sh`. On an existing cluster: `oc edit machineset <gpu-ms> -n openshift-machine-api` and set `spec.template.spec.providerSpec.value.blockDevices[0].ebs.volumeSize` to `250`, then delete the GPU machines so they are recreated (the model re-pulls), or use a smaller model (`deploy-maas-model.sh --model qwen3-8b`).

### AutoRAG demo: `OGXServer "autorag-ogx" is invalid: tls is required when external access is enabled`

**Symptom:** `demo/autorag-demo/deploy.sh` stops after pgvector; `autorag-ogx`, `llama-stack-config` and `autorag-ogx-connection` are missing.

**Cause:** RHOAI 3.6's OGX operator requires `spec.network.externalAccess.hostname` and `.tls.secretName` whenever `externalAccess.enabled` is true.

**Fix:** The demo manifest no longer enables `externalAccess` (the demo uses the internal `autorag-ogx-service` URL). Pull the latest toolkit and re-run the deploy script. For your own OGXServers, either drop `externalAccess` or set `hostname` plus a TLS secret.

### `setup-mcp-servers.sh`: MCPServer invalid on 3.6

**Symptom:** `setup-mcp-servers.sh: MCPServer invalid: spec.config.storage[0].path: Required value` (and `source: Required value`).

**Cause:** RHOAI 3.6 stores MCPServer as `v1beta1` (`v1alpha1` is deprecated). Storage items changed from `{name, mountPath, volumeSource}` to `{path, permissions, source: {type, configMap|secret|emptyDir}}`, so the old shape is rejected.

**Fix:** The toolkit now renders `lib/manifests/mcp/mcpserver-*-36.yaml.tmpl` on 3.6 and the unchanged `-35` templates on 3.5. Pull the latest toolkit and re-run `scripts/setup-mcp-servers.sh`.

### `oc-mcp-server` pod in CrashLoopBackOff: `invalid toolset name: observability`

**Symptom:** The MCPServer is Accepted but not Available; the pod logs `Error: invalid toolset name: observability`.

**Cause:** Newer builds of the floating `openshift-mcp-server-rhel9:0.4` image split the `observability` toolset into `observability/logs`, `observability/metrics`, `observability/otelcol` and `observability/traces`. Affects RHOAI 3.5 and 3.6 (same image).

**Fix:** The toolkit templates now pass `--toolsets core,config,openshift,observability/metrics`. Re-run `scripts/setup-mcp-servers.sh`; it waits on the MCPServer `Available` condition.

### Dashboard patch rejected / flags not applied (`externalModels`, `connectionTest`)

**Symptom:** `oc patch odhdashboardconfig` fails with a CEL or schema validation error and none of the flags in the patch take effect.

**Cause:** On 3.6 `externalModels` is deprecated and frozen: writing it makes CEL reject the whole patch (RHAI-151180). `connectionTest` was removed from the CRD and writes are rejected.

**Fix:** Remove both keys from the patch. The toolkit's `odh-dashboard-config-36-*.yaml` manifests never write them. toolkit-ops checks `flag-externalModels` and `flag-connectionTest` report them. Some MaaS guides still say to set `externalModels` true; that contradicts the frozen flag on 3.6.

### MaaS endpoints accept unauthenticated requests / Kuadrant `MissingDependency` (RHCL fail-open)

**Symptom:** Requests to the MaaS gateway without credentials succeed, or the Kuadrant CR is not Ready with reason `MissingDependency`. `./scripts/diagnose-maas.sh` reports `kuadrant-missing-dependency` (FAIL).

**Cause:** Known issue (RHCL 1.4.3 / 1.5.0): RHCL fails open if the Kuadrant operator started before Authorino, Limitador or the Gateway provider.

**Fix:** The toolkit runs `ensure_kuadrant_not_fail_open` (`lib/functions/rhcl-install.sh`) after `maas-default-gateway` is Programmed (from `setup-maas.sh` and `install-rhoai-36.sh`). It restarts the Kuadrant controller once and re-checks. Manual equivalent (the Kuadrant operator namespace is `openshift-operators` on 3.5+):
```bash
oc delete pod -n openshift-operators -l app=kuadrant,control-plane=controller-manager
```
RHCL 1.5 requires exactly one Kuadrant CR; the function warns if there are more.

### Bedrock / Vertex external models never become ready (RHAI-153741)

**Symptom:** An ExternalProvider using `oauth2` or `sigv4` auth (Bedrock, Vertex presets) never reconciles on 3.6.0.

**Cause:** RHAI-153741: only `apikey` and `bearer` auth work on exactly RHOAI 3.6.0.

**Fix:** `deploy-external-model.sh` blocks `oauth2`/`sigv4` on 3.6.0 unless `--force`, and warns if the patch version is unknown. Use `apikey`/`bearer` providers on 3.6.0.

### ExternalModels return 401/403 after adding a guardrail (RHAI-151963)

**Symptom:** After an AIGuardrail is attached to a tenant or subscription, its ExternalModels return 401/403.

**Cause:** RHAI-151963: any AIGuardrail on a tenant/subscription makes the ExternalModels it serves return 401/403.

**Fix:** Do not attach guardrails to tenants that serve ExternalModels. FMS Guardrails itself is removed in 3.6 (use `scripts/deploy-nemo-guardrails.sh`).

### LLMInferenceService stuck `HTTPRoutesNotReady` with several models on the MaaS gateway (RHAI-147650)

**Symptom:** New LLMInferenceServices stay `HTTPRoutesNotReady` once more than one model is on the MaaS gateway; istiod is crashing.

**Cause:** RHAI-147650: istiod (OSSM 1.30.4) crashes with more than one model on the MaaS gateway.

**Fix:** None known. It affects multi-model MaaS demos.

### GPU dashboards empty on 3.6 (RHAI-139289)

**Symptom:** Observe & monitor GPU panels are empty with GPU Operator 26.7.3 / dcgm-exporter 4.9.

**Cause:** RHAI-139289 (DCGM metric rename) is not fixed in 3.6.0. toolkit-ops check `infra/gpu-dcgm-metrics` WARNs on 3.6 (env `DCGM_FIXED_IN` marks the fixing release once known).

**Fix:** The dcgm-exporter pin still applies; see [Observability Dashboard — GPU Metrics Show "No data" (GPU Operator 26.7.3 / dcgm-exporter 4.9)](#observability-dashboard--gpu-metrics-show-no-data-gpu-operator-2673--dcgm-exporter-49) and `scripts/fix-dcgm-exporter-metrics.sh`.

### AI Hub `CatalogStartupFailed` after upgrade in a restricted network (RHAI-59434)

**Symptom:** After the upgrade the AI Hub model catalog reports `CatalogStartupFailed` in a restricted network.

**Cause:** Known issue RHAI-59434.

**Fix:** No workaround is published for 3.6.0. Inspect the catalog status with `oc get aihub,catalog -A -o yaml` and track RHAI-59434 for the fix.

### Tempo traces not exported on port 4317 (RHAI-23193)

**Symptom:** Trace export to Tempo on port 4317 fails.

**Cause:** Known issue RHAI-23193.

**Fix:** Patch the Tempo Service to add port 4317 with `targetPort: grpc-public`.

### `uv` missing in the 3.6 CUDA training image (RHAI-51283)

**Symptom:** The GRPO LoRA training example fails because `uv` is not found.

**Cause:** RHAI-51283: `uv` was removed from the 3.6 CUDA training image.

**Fix:** No workaround is published for 3.6.0; track RHAI-51283. The toolkit ships no GRPO demo, so no toolkit path is affected.

### LLMInferenceService rollout stuck Pending: "Insufficient nvidia.com/gpu" when every GPU is in use

**Symptom:** After changing an LLMInferenceService, the new pod stays Pending with `Insufficient nvidia.com/gpu` while the old pod keeps running.

**Cause:** KServe's model Deployment uses `RollingUpdate` with `maxSurge` 25% / `maxUnavailable` 25%. With 1 replica that rounds to surge 1 / unavailable 0, so the new pod needs a spare GPU and the old one is never removed.

**Fix (causes brief downtime):**
```bash
oc patch deploy <name>-kserve -n <ns> --type=merge -p '{"spec":{"strategy":{"rollingUpdate":{"maxSurge":0,"maxUnavailable":1}}}}'
```
KServe resets the strategy on its next reconcile, which is harmless once the rollout is done.

### vLLM image: which one is running, how to pin it, rollout stuck (TRK-121)

**Symptom:** You need to know which vLLM image a model runs, want to pin or change it, a tag pin fails to pull on a disconnected cluster, or an image refresh leaves the new pod Pending.

**Which image is running vs expected:**
```bash
# Running
oc get pods -n <ns> -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[*].image}{"\n"}{end}'

# Expected (bundled with the installed RHOAI)
oc get csv -n redhat-ods-operator -o json | jq -r '.items[]|select(.metadata.name|startswith("rhods-operator"))|.spec.relatedImages[]|select(.name|test("vllm"))|"\(.name)=\(.image)"'
```
`toolkit-ops` `check-serving.sh` WARNs when a running vLLM pod image differs from the CSV relatedImages.

**Pin or override:** The toolkit resolves the RHOAI-bundled image per accelerator (`lib/functions/vllm-image.sh`). Set `RHOAI_VLLM_IMAGE` (cuda only) or `RHOAI_VLLM_IMAGE_<ACCEL>` (`CUDA`, `CPU`, `CPU_PZ`, `ROCM`, `GAUDI`, `SPYRE`, `OMNI_CUDA`) before running the script. For GPU MaaS models, set it before `scripts/deploy-maas-model.sh`; without it they follow RHOAI's LLMInferenceServiceConfig image and roll on an RHOAI upgrade. Fallback order without an override: Succeeded rhods-operator CSV relatedImages, the RHOAI ServingRuntime Template image, then `lib/manifests/defaults/vllm-images.conf`.

**Tag pin fails on a disconnected cluster:** A tag such as `:3.5.0` is not pulled unless an ImageTagMirrorSet exists. The CSV digests are mirrored by oc-mirror and redirected by the IDMS, so the resolver's digest default works disconnected. Use the default, or create an ITMS before pinning a tag.

**Rollout stuck Pending (GPU):** With every GPU in use, the default 25% surge pod cannot schedule and the old pod is never removed. The `lmeval-demo` `qwen3-8b-eval` InferenceService declares `spec.predictor.deploymentStrategy` `RollingUpdate` with `maxSurge` 0 / `maxUnavailable` 1 to avoid this. For other InferenceServices, set `spec.predictor.deploymentStrategy` the same way, or scale the old pod down (brief downtime). For an LLMInferenceService, see the previous entry.

**CPU vLLM pod crash-loops after moving to the RHOAI 3.6 image (vLLM 0.31):** The log shows `ValueError: Available memory on node 0 (X/Y GiB) on startup is less than desired CPU memory utilization (0.92, ...)`, or the container is OOMKilled (exit 137). On the CPU backend, vLLM 0.31 treats `--gpu-memory-utilization` as the fraction of the container memory limit to reserve, with a default of 0.92. Set it explicitly: the toolkit uses `0.5` for the `qwen3-06b` MaaS model (16Gi) and `0.4` for AutoRAG `bge-m3`. bge-m3's limit was also raised from 6Gi to 12Gi, because vLLM 0.31 uses about 6 GiB after loading it. The first start also runs a torch compile, which takes about 10 minutes on 2 CPUs.

---

## MaaS / RHOAI 3.5

### MaaS Gateway Returns HTTP 500 Before First Model Is Deployed (Missing Authorino TLS EnvoyFilter)

**Error:** All authenticated requests to the MaaS gateway (`https://maas.apps.<cluster>/...`) return HTTP 500 "Internal Server Error." The health endpoint works, but `/v1/models`, `/v1/api-keys`, `/maas-api/v1/models`, etc. all fail. The Gen AI Studio UI shows errors for API keys, models, and subscriptions. **MaaS starts working once you deploy your first `LLMInferenceService`.**

**Root cause:** The Kuadrant-managed `kuadrant-auth-maas-default-gateway` EnvoyFilter configures the `kuadrant-auth-service` envoy cluster to connect to Authorino's gRPC port (50051) **without TLS**. But Authorino has TLS enabled on its gRPC listener (via `service.beta.openshift.io/serving-cert-secret-name`). The gateway envoy sends plain H2 to a TLS-expecting endpoint → gRPC failure → HTTP 500.

The TLS config is normally provided by a **separate** EnvoyFilter called `maas-default-gateway-authn-ssl`, which is created by `odh-model-controller` **only when an `LLMInferenceService` is deployed**. This EnvoyFilter has `priority: -1` (applies before the Kuadrant one) and includes the `transport_socket` with TLS. Without a model deployed, this EnvoyFilter doesn't exist, and all auth fails.

**Diagnosis:**
```bash
# Gateway proxy logs show WASM gRPC errors for every authenticated request
oc logs -n openshift-ingress \
  -l gateway.networking.k8s.io/gateway-name=maas-default-gateway --tail=50 \
  | grep "gRPC status code is not OK"

# Confirm the authn-ssl EnvoyFilter is MISSING (the bug)
oc get envoyfilter maas-default-gateway-authn-ssl -n openshift-ingress
# "not found" confirms the bug

# Confirm the auth cluster has no TLS transport_socket
GW_POD=$(oc get pods -n openshift-ingress \
  -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
  -o jsonpath='{.items[0].metadata.name}')
oc exec -n openshift-ingress $GW_POD -- pilot-agent request GET "config_dump" 2>&1 \
  | python3 -c "
import json, sys
data = json.load(sys.stdin)
for c in data.get('configs', []):
    for cl in c.get('dynamic_active_clusters', []):
        if 'kuadrant-auth' in cl.get('cluster', {}).get('name', ''):
            has_tls = 'transport_socket' in cl['cluster']
            print(f'transport_socket present: {has_tls}')
"
# If False → missing TLS, confirms the bug
```

**Fix:** Create the missing EnvoyFilter with the Authorino TLS transport socket:
```bash
cat <<'EOF' | oc apply -f -
apiVersion: networking.istio.io/v1alpha3
kind: EnvoyFilter
metadata:
  name: maas-default-gateway-authn-ssl
  namespace: openshift-ingress
  labels:
    app.kubernetes.io/component: maas-gateway-auth-tls-fix
    app.kubernetes.io/managed-by: rhoai-toolkit
spec:
  configPatches:
  - applyTo: CLUSTER
    match:
      cluster:
        service: authorino-authorino-authorization.kuadrant-system.svc.cluster.local
    patch:
      operation: ADD
      value:
        connect_timeout: 1s
        http2_protocol_options: {}
        lb_policy: ROUND_ROBIN
        load_assignment:
          cluster_name: kuadrant-auth-service
          endpoints:
          - lb_endpoints:
            - endpoint:
                address:
                  socket_address:
                    address: authorino-authorino-authorization.kuadrant-system.svc.cluster.local
                    port_value: 50051
        name: kuadrant-auth-service
        transport_socket:
          name: envoy.transport_sockets.tls
          typed_config:
            '@type': type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
            common_tls_context:
              validation_context:
                trusted_ca:
                  filename: /var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt
        type: STRICT_DNS
  priority: -1
  targetRefs:
  - group: gateway.networking.k8s.io
    kind: Gateway
    name: maas-default-gateway
EOF

# Restart the gateway pod to pick up the new EnvoyFilter
oc delete pod -n openshift-ingress \
  -l gateway.networking.k8s.io/gateway-name=maas-default-gateway
```

Wait ~20 seconds, then verify:
```bash
TOKEN=$(oc whoami -t)
curl -sk -w "\nHTTP_CODE:%{http_code}\n" \
  -H "Authorization: Bearer $TOKEN" \
  "https://maas.apps.<cluster>/v1/models"
# Should return: {"data":[],"object":"list"} HTTP_CODE:200
```

**Note:** Once you deploy your first `LLMInferenceService`, `odh-model-controller` creates its own version of this EnvoyFilter (owned by the Gateway). The manually-created one can coexist or be removed after that point. The install script (`install-rhoai-35.sh`) should apply this fix proactively during `verify_maas_deployment()`.

---

### MaaS API Keys Page — "unknown error when invoking maas-api (unmarshal): invalid character" (Stale WASM shim state)

**Error:** Gen AI Studio > API Keys page shows "Error loading API keys — unknown error when invoking maas-api (unmarshal): invalid character 'I' looking for beginning of value". The MaaS API health endpoint (`/maas-api/health`) may return `{"status":"healthy"}`, but authenticated calls to `/v1/api-keys` or `/maas-api/v1/api-keys/search` return HTTP 500 "Internal Server Error."

**Root cause:** During initial RHOAI 3.5 install, the `maas-api` pod crash-loops while waiting for the PostgreSQL database and other dependencies to become ready. The `maas-default-gateway` pod's Kuadrant WASM shim (`kuadrant_wasm_shim`) caches failed gRPC connection state from those initial auth evaluation attempts. Once `maas-api` stabilizes, the WASM shim continues using the stale (broken) gRPC state, returning 500 for every authenticated request. The "invalid character 'I'" in the error message is the first character of the "Internal Server Error." text that the dashboard tries to parse as JSON.

**Diagnosis:**
```bash
# Gateway logs show WASM gRPC errors
oc logs -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway --tail=20 \
  | grep "gRPC status code is not OK"

# Health works but auth calls fail
curl -sk "https://maas.apps.<cluster>/maas-api/health"
# Returns: {"status":"healthy"}

curl -sk -X POST "https://maas.apps.<cluster>/maas-api/v1/api-keys/search" \
  -H "Authorization: Bearer $(oc whoami -t)" -H "Content-Type: application/json" -d '{}'
# Returns: Internal Server Error.
```

**Fix:** Restart the gateway pod to clear the stale WASM shim state:
```bash
oc delete pod -n openshift-ingress \
  -l gateway.networking.k8s.io/gateway-name=maas-default-gateway
```

Wait ~15 seconds for the new pod to start, then retry. The install script (`install-rhoai-35.sh`) now automatically restarts the gateway pod at the end of `verify_maas_deployment()` to prevent this issue.

### Observability Dashboard Missing — "Dashboard" menu item not under "Observe & monitor"

**Error:** After enabling `observabilityDashboard: true` in OdhDashboardConfig, the "Dashboard" menu item does not appear under "Observe & monitor" in the RHOAI dashboard. Only "Workload metrics" and "Infrastructure" are shown.

**Root cause:** Two issues:

1. **NetworkPolicy blocks perses-operator:** The auto-created `NetworkPolicy/perses-operator-access` in `redhat-ods-monitoring` only allows ingress from `openshift-operators`, but the `perses-operator` pod actually runs in `openshift-cluster-observability-operator`. The operator can't reach the Perses server to sync PersesDashboard CRs, so all dashboards stay in `PersesBackendError` state.

2. **Missing `monitoring-prometheus-datasource-secret`:** The PersesDatasource CR references this secret for authenticating to Thanos Querier. Without it, the datasource stays Degraded.

**Diagnosis:**
```bash
# Check PersesDashboard status — all should be True/Reconciled
oc get persesdashboard -n redhat-ods-monitoring \
  -o custom-columns='NAME:.metadata.name,AVAILABLE:.status.conditions[0].status,REASON:.status.conditions[0].reason'

# Check PersesDatasource status
oc get persesdatasource -n redhat-ods-monitoring \
  -o jsonpath='{.items[0].status.conditions}'

# Check if the datasource secret exists
oc get secret monitoring-prometheus-datasource-secret -n redhat-ods-monitoring
```

**Fix:**
```bash
# 1. Fix the NetworkPolicy to allow perses-operator access
oc apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: perses-coo-operator-access
  namespace: redhat-ods-monitoring
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/managed-by: perses-operator
  ingress:
  - from:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: openshift-cluster-observability-operator
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: redhat-ods-monitoring
    ports:
    - port: 8080
      protocol: TCP
  policyTypes:
  - Ingress
EOF

# 2. Create the datasource secret
oc create secret generic monitoring-prometheus-datasource-secret \
  --from-literal=token="$(oc create token prometheus-k8s -n openshift-monitoring --duration=87600h)" \
  --from-literal=host="$(oc get route thanos-querier -n openshift-monitoring -o jsonpath='{.spec.host}')" \
  -n redhat-ods-monitoring

# 3. Trigger re-sync of all dashboards
for db in $(oc get persesdashboard -n redhat-ods-monitoring -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); do
  oc annotate persesdashboard "$db" -n redhat-ods-monitoring --overwrite reconcile-trigger="$(date +%s)"
done

# 4. Restart dashboard pods
oc rollout restart deployment/rhods-dashboard -n redhat-ods-applications
```

---

### Observability Dashboard Panels Show "No datasource found for kind 'PrometheusDatasource'"

**Symptom:** The RHOAI dashboard's **Observe & monitor → Dashboard** page loads, but every panel (System health, Deployed models, GPU utilization, Request success rate, Cluster resource overview) shows a red warning: `No datasource found for kind 'PrometheusDatasource' and name 'cluster-prometheus-datasource'`.

**Root cause:** Two `PersesDatasource` objects both marked `config.default: true` exist in `redhat-ods-monitoring`:
- `cluster-prometheus-datasource` — auto-created by RHOAI 3.5's DSC-managed `Monitoring` component
- `monitoring-prometheus-datasource` — created by this toolkit's `lib/manifests/monitoring/persesdatasource-monitoring.yaml` (a fallback originally written for RHOAI 3.4, which has no native Monitoring component)

Perses only allows **one** default datasource per kind. Whichever one reconciles second gets rejected by the Perses API (`400: cannot be a default "PrometheusDatasource" because there is already one defined named "..."`) and its `PersesDatasource` status stays permanently `Degraded`. Since the RHOAI dashboard specifically looks up `cluster-prometheus-datasource` by name, if *that* one is the one that lost the race, every panel fails.

`install-rhoai-34.sh` / `install-rhoai-35.sh` now check for `cluster-prometheus-datasource` before applying the toolkit's fallback manifest and skip it if RHOAI's native one already exists — this only affects environments set up before that fix, or where the manifest was applied manually.

**Diagnosis:**
```bash
# List all PersesDatasource objects — look for more than one with config.default: true
oc get persesdatasource -n redhat-ods-monitoring -o yaml | grep -E 'name:|default:'

# Check the status of the one RHOAI's dashboard actually uses
oc get persesdatasource cluster-prometheus-datasource -n redhat-ods-monitoring \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.message}){"\n"}{end}'
```

**Fix:**
```bash
# 1. Delete the toolkit's duplicate (the RHOAI-native one is authoritative)
oc delete persesdatasource monitoring-prometheus-datasource -n redhat-ods-monitoring

# 2. Force RHOAI's Monitoring operator to recreate cluster-prometheus-datasource
#    fresh — its cached Degraded status won't clear on its own
oc delete persesdatasource cluster-prometheus-datasource -n redhat-ods-monitoring

# 3. Wait ~20s, then verify it comes back Available
oc get persesdatasource cluster-prometheus-datasource -n redhat-ods-monitoring \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.message}){"\n"}{end}'
```

Then refresh the RHOAI dashboard — panels should populate within a minute.

---

### BU Guide Post-Upgrade Issues (3.4 → 3.5) — Quick Reference

The [RHOAI MaaS Guide](https://rh-aiservices-bu.github.io/rhoai-maas-guide/modules/main/10-post-upgrade-troubleshooting.html) documents 10 known post-upgrade issues. Run `./scripts/diagnose-maas.sh --fix` to check all of them automatically (it also codifies the 3 fixes below, validated against a live RHOAI 3.5 cluster on 2026-09-03).

| # | Issue | Jira | Auto-fixed by `diagnose-maas.sh --fix`? |
|---|-------|------|------------------------------------------|
| 1 | MCP Lifecycle Operator OOMKill (blocks DSC Ready) | RHOAIENG-82694 | No — reports only (fix requires setting `mcplifecycleoperator` to `Removed`, which disables MCP server support) |
| 2 | ExternalModel migration — dotted secret names fail on new regex | RHOAIENG-89784 | No — reports only (requires manual secret recreation). Auto-migration exists on 3.5 GA; the dotted-secret fix ships in 3.5.1 (RHAI-127724). The check now PASSes migrated legacy ExternalModels and also reports the secret label (`external-provider-secret-label`, fixed by `--fix`; see "External models (3.5)" below) |
| 3 | Gateway namespace label missing after upgrade to `from: Selector` | RHOAIENG-83207 | **Yes** — labels `redhat-ods-applications`, the infra namespace, and `models-as-a-service` |
| 4 | Gateway hostname discovery fails on ClusterIP+Route topology | RHOAIENG-89775 | No — reports only (requires setting `spec.listeners[].hostname` explicitly) |
| 5 | payload-processing OOMKill at the 256Mi default | RHOAIENG-88898 | **Yes** — annotates `opendatahub.io/managed=false` + bumps to 1Gi |
| 6 | RHCL 1.4.x rate limiting silently breaks / Gateway OOM | RHOAIENG-76586 | No — reports only (requires the `gateway-resources.yaml` ConfigMap, applied by `setup-maas.sh` on fresh installs). If `maas-default-gateway` uses `gatewayClassName: data-science-gateway-class` with `parametersRef` → `data-science-gateway-config` (operator-owned ConfigMap holding only a `service` overlay: ClusterIP + serving cert), do NOT apply `lib/manifests/rhcl/gateway-resources.yaml` as-is: dropping the service overlay makes Istio create a LoadBalancer Service. Use `lib/manifests/rhcl/gateway-resources-rhoai-gatewayclass.yaml` (keeps the service overlay, adds 2Gi limit / 512Mi request) and patch the gateway's `spec.infrastructure.parametersRef` to ConfigMap `maas-gateway-options`. Apply/revert commands are in that manifest's header comment. Verified live on 2026-12-01 (OCP 4.21.31, RHOAI 3.5.4, RHCL 1.4.3; cluster installed by RHDP/field-source scripts, not the toolkit) |
| 7 | WASM auth timeout under load (200ms default too low) | RHOAIENG-71638 | **Yes** — sets `AUTH_SERVICE_TIMEOUT=2s` on the RHCL subscription. The check and fix find the `rhcl-operator` Subscription in any namespace (RHDP installs put it in `redhat-connectivity-link-operator`, toolkit installs in `openshift-operators`). Previously it only looked in `openshift-operators`, reported a false FAIL, and printed "FIXED" even though the patch failed. The fix also keeps existing `spec.config.env` entries |
| 8 | Envoy ext_proc body corruption (chained filters) | OSSM-15498 | No — no upstream fix exists yet; reports Envoy version only |
| 9 | Token rate limiting default too low (~1000/hr) causes spurious 429s | RHOAIENG-89785 | No — reports only (our own model manifests already ship 100/min free + 100K/min premium tiers, avoiding the default) |
| 10 | Duplicate AI Playground endpoints from leftover `LlamaStackDistribution` | RHOAIENG-89786 | No — reports only (requires `oc delete llamastackdistribution -n <model-ns> --all`) |

**Also fixed by `setup-maas.sh`** (applied proactively on every run, not just diagnosed): DSC field migration from the deprecated `kserve.modelsAsService` to `aigateway.modelsAsAService` on RHOAI 3.5+ — this was validated live: a cluster that had been left on the deprecated 3.4-style DSC field was successfully migrated in place, and its `Ready` condition went from `False (Degraded)` to `True` as a result.

---

### External models (3.5): credentials not injected while MaaSModelRef Ready

**Symptom:** A MaaSModelRef for an external model shows Ready, but requests reach the provider without credentials (provider returns an auth error).

**Cause:** The ExternalProvider's Secret lacks the label `inference.llm-d.ai/ipp-managed=true` (on 3.4 the label is `bbr-managed`). `scripts/deploy-external-model.sh` sets it; secrets created by hand or by other tooling may not have it.

**Fix:** `./scripts/diagnose-maas.sh` reports record `external-provider-secret-label` (FAIL, Medium) for each affected secret; `./scripts/diagnose-maas.sh --fix` applies the label. Manual: `oc label secret <name> -n <ns> inference.llm-d.ai/ipp-managed=true`.

### External models: never delete a migrated legacy `maas.opendatahub.io` ExternalModel without `--cascade=orphan`

**Risk:** Deleting a legacy `maas.opendatahub.io` ExternalModel that was migrated on 3.5 without `--cascade=orphan` (RHAI-135116).

**Fix:** Delete only with `oc delete <externalmodel> --cascade=orphan` (RHAI-135116). `diagnose-maas.sh` check 2 PASSes migrated legacy ExternalModels and prints this warning.

### External models: token limits not enforced (`messages` / `openai-responses`), gzip bypass

**Symptom:** A MaaSSubscription token limit is never hit for an external model.

**Cause:** MaaS meters only `openai-chat` traffic. Models deployed with `--api-format messages`, `openai-responses` (or other non-`openai-chat` formats) are not metered by token limits. Gzip-compressed responses also bypass metering (RHAI-48855). `--api-format messages` additionally enables `x-api-key` cluster-wide.

**Fix:** None; expected on 3.5. Use `openai-chat` where limits must apply. `deploy-external-model.sh` prints a warning for non-`openai-chat` formats.

### Gen AI playground / MaaS client: `subscription <X> does not include model <ns>/<other-model>`

**Symptom:** Chatting in the dashboard Gen AI playground fails. The playground's OGX server log (`oc logs -n <project> deploy/lsd-genai-playground`) shows `Provider SDK error during response generation ... exc=subscription qwen3-8b-premium does not include model llm/aigov-qwen3-8b`. The model the user picked is a different one (here the toolkit's `llm/qwen3-8b`).

**Cause:** MaaS model ids are `publishers/<namespace>/models/<served-name>`, where served name is the LLMInferenceService `spec.model.name`. Two LLMInferenceServices in the same namespace with the same served name get the same MaaS id, and MaaS routes the request to one of them. Here ai-governance-demo deployed `aigov-qwen3-8b` and `aigov-small` into the toolkit's `llm` namespace with the same served names as the toolkit models (`RedHatAI/Qwen3-8B-FP8-dynamic` for `qwen3-8b`, `facebook/opt-125m` for `simulator`). Requests went to `aigov-qwen3-8b`, which the caller's subscription does not cover, so MaaS refused them.

**Diagnose** (read-only). Any two rows with the same namespace and served name collide:
```bash
oc get llminferenceservice -A -o json | jq -r '.items[] | "\(.metadata.namespace)\t\(.metadata.name)\t\(.spec.model.name)"' | sort -k1,1 -k3,3
```

**Fix:** Serve one of the colliding models from its own namespace, or give it a unique `spec.model.name`. For ai-governance-demo, `scripts/lib.sh` now defaults `MODEL_NS=aigov-models` (was `llm`). On an existing deployment, tear down with the old namespace and redeploy:
```bash
echo y | MODEL_NS=llm ./demo/ai-governance-demo/deploy.sh -n ai-governance-demo --delete
./demo/ai-governance-demo/deploy.sh -n ai-governance-demo
```
The teardown only deletes objects labelled with the demo's part-of label in `MODEL_NS`, so the toolkit models in `llm` stay. After the move, re-run `./demo/autorag-demo/deploy.sh -n autorag-demo`, because autorag's OGX picks the first Ready LLMInferenceService for `VLLM_URL`.

**Note:** The playground's OGXServer has `VLLM_API_TOKEN_1=fake`. The dashboard sends the user's MaaS key per request in the `X-OGX-Provider-Data` header (`{"vllm_api_token": "<key>"}`), so calling the playground's OGX directly without that header returns 401. That is expected and not this problem.

---

### Simulator Model (`llm-d-inference-sim`) — Container Command / TLS / Tokenizer Gotchas

**Context:** `lib/manifests/maas/models/simulator/` deploys a CPU-only LLM simulator for testing MaaS without GPU hardware. Getting this working correctly required discovering three separate, stacked bugs — documented here so they aren't reintroduced. All three were found and fixed by deploying to a live RHOAI 3.5 cluster with `scripts/verify-maas.sh` on 2026-09-03/04.

**Bug 1 — `LLMInferenceService.spec.model` always injects a vLLM-serve wrapper command, ignoring `args`:**

Setting `spec.model.uri`/`spec.model.name` on an `LLMInferenceService` makes KServe **unconditionally** generate `command: ["/bin/bash", "-c", "<script with 'exec vllm serve ...'>", "--"]` for the container, appending any user-supplied `args` as trailing positional arguments to that script — it does **not** let `args` alone override the launch command. This breaks any non-vLLM image:
- If the image has no `vllm` binary on `PATH`, the wrapper's version-detection line (`vllm --version`) fails with `exec: vllm: not found`.
- If the image lacks `/bin/bash` entirely (common in minimal/scratch-based images), pod creation fails outright with `executable file /bin/bash not found`.

```bash
# Confirm what KServe actually generated for your pod:
oc get pod <pod> -n <ns> -o jsonpath='{.spec.containers[0].command}'
```

**Fix:** set `spec.template.containers[].command` **explicitly** to the image's real entrypoint. Find it with:
```bash
oc image info <image> --filter-by-os linux/amd64 | grep Entrypoint
# e.g. Entrypoint: /app/llm-d-inference-sim
```
Then in the manifest:
```yaml
template:
  containers:
    - name: main
      image: ghcr.io/llm-d/llm-d-inference-sim:v0.7.1
      command: ["/app/llm-d-inference-sim"]
      args: ["--port=8000", "--model=facebook/opt-125m", "--mode=echo"]
```

**Bug 2 — the MaaS router expects HTTPS on the backend port, even with `command` overridden:**

KServe auto-mounts a self-signed TLS cert Secret (`<name>-kserve-self-signed-certs`) at `/var/run/kserve/tls/` for **every** `LLMInferenceService`, regardless of whether `command` is overridden. The Envoy/HTTPRoute router connects to the backend over HTTPS using that cert. A container serving plain HTTP receives raw TLS ClientHello bytes and logs `"unsupported http request method"` — readiness probes then fail with `MinimumReplicasUnavailable`.

**Fix:** pass the mounted cert/key to the simulator (it supports `--ssl-certfile`/`--ssl-keyfile`) and set the readiness probe to HTTPS:
```yaml
args: ["--ssl-certfile=/var/run/kserve/tls/tls.crt", "--ssl-keyfile=/var/run/kserve/tls/tls.key"]
readinessProbe:
  httpGet: {path: /health, port: 8000, scheme: HTTPS}
```

**Bug 3 — `ghcr.io/llm-d/llm-d-inference-sim:v0.9.0` requires a separate tokenizer "render" sidecar, even in `--mode=echo`:**

Starting in v0.9.0, `/v1/chat/completions` calls out to a vLLM "render" service on `http://localhost:8082` for tokenization/usage counting, **even in `--mode=echo`**. Without a render sidecar deployed, every chat completion fails with `dial tcp [::1]:8082: connect: connection refused`. There is **no flag to disable this** in v0.9.0 — `--force-dummy-tokenizer` does not exist in that version (confirmed via `--help`; it may be a docs-only/future flag).

**Fix:** pin to **v0.7.1**, which uses a self-contained Go tokenizer (`--tokenizers-cache-dir`) with no external render dependency. Do not upgrade this pin to v0.9.0+ without first confirming a render sidecar is deployed alongside it, or that a working `--force-dummy-tokenizer`-equivalent flag exists in that release.

```bash
# Check available flags for any given tag before changing the pin:
oc run debug-sim --image=<image>:<tag> --restart=Never --command -- /app/llm-d-inference-sim --help
oc logs debug-sim; oc delete pod debug-sim
```

**Bug 4 (not a bug — RHOAI 3.5 supports BOTH routing modes, correcting an earlier assumption in this doc):**

`GET /v1/models` on RHOAI 3.5+ returns `{"data":[{"id": "publishers/<ns>/models/<name>", "url": "https://maas.<domain>/"}], ...}` — the `url` field is just the **gateway base URL**, not a per-model path. This enables **body-based routing**: send the model via the `"model"` field in the request body to the single shared `${MAAS_HOST}/v1/chat/completions` endpoint, using the FULL id from `/v1/models` (e.g. `publishers/<ns>/models/<name>`):
```bash
MODEL_ID=$(curl -sk -H "Authorization: Bearer $API_KEY" "$MAAS_HOST/v1/models" | jq -r '.data[0].id')
curl -sk "$MAAS_HOST/v1/chat/completions" -H "Authorization: Bearer $API_KEY" \
  -d "{\"model\":\"$MODEL_ID\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello!\"}]}"
```

**Per-model URL routing (the 3.4-era pattern, `${MAAS_HOST}/${ns}/${model}/v1/chat/completions`) is ALSO fully supported on 3.5+ and does NOT 404** — confirmed HTTP 200 on multiple live RHOAI 3.5.0 clusters (including a fresh bare-cluster install, 2026-09-10). This is what the official [BU MaaS guide](https://rh-aiservices-bu.github.io/rhoai-maas-guide) exclusively uses, and it's `demo/lib/rhoai-detect.sh`'s default (`MAAS_ROUTING=path`). Body-based is documented as "recommended" and available as an opt-in (`export MAAS_ROUTING=body`).

**Important**: the `"model"` field format differs by mode — per-model URL mode uses the bare `spec.model.name` (e.g. `facebook/opt-125m`); body-based mode requires the full `publishers/<ns>/models/<name>` id. Mixing them up 404s either way. `demo/lib/rhoai-detect.sh`'s `get_maas_model_id()` builds the correct format automatically for the active mode.

---

## MaaS / RHOAI 3.4

### MaaS API Keys Page — "Error loading components"

**Error:** The Gen AI Studio > API Keys page shows "Error loading components — the server encountered a problem and could not process your request."

**Root cause:** The `Tenant` CR (`default-tenant` in `models-as-a-service`) has `spec.gatewayRef` pointing to `openshift-ai-inference` instead of `maas-default-gateway`. The Tenant controller reconciles the `maas-api-route` HTTPRoute using this gatewayRef, so the route only gets `openshift-ai-inference` in its `parentRefs`. But the `maas-ui` sidecar discovers the MaaS URL as `https://maas.apps.<cluster>/maas-api/...` which routes through `maas-default-gateway`. Since that gateway isn't in the parentRefs, `/maas-api/*` gets a 404.

This typically happens when the Tenant was auto-created before `maas-default-gateway` existed, inheriting `openshift-ai-inference` as the default.

**Diagnosis:**
```bash
# Check maas-ui logs for the 404
oc logs $(oc get pods -n redhat-ods-applications -l app=rhods-dashboard --no-headers | grep Running | head -1 | awk '{print $1}') \
  -n redhat-ods-applications -c maas-ui --tail=20
# Look for: "unknown error when invoking maas-api (unmarshall)" statusCode=404

# Confirm the Tenant gatewayRef is wrong
oc get tenant default-tenant -n models-as-a-service -o jsonpath='{.spec.gatewayRef}'
# If it shows openshift-ai-inference, that's the bug

# Confirm the HTTPRoute parentRefs
oc get httproute maas-api-route -n redhat-ods-applications -o jsonpath='{.spec.parentRefs[*].name}'
```

**Fix (permanent):** Patch the Tenant CR's `gatewayRef` to `maas-default-gateway`. The Tenant controller will automatically reconcile the `maas-api-route` HTTPRoute to use the correct gateway:
```bash
oc patch tenant default-tenant -n models-as-a-service --type=merge \
  -p '{"spec":{"gatewayRef":{"name":"maas-default-gateway","namespace":"openshift-ingress"}}}'
```

This is the proper fix — it changes the source of truth so the controller reconciles correctly, rather than fighting it.

**Verify:**
```bash
# Should show maas-default-gateway
oc get httproute maas-api-route -n redhat-ods-applications -o jsonpath='{.spec.parentRefs[*].name}'

# Should return: {"status":"healthy"}
curl -sk "https://maas.apps.<cluster>/maas-api/health"
```

### MaaS API Keys Page — Times Out After ~10s, "Error loading components" (NetworkPolicy blocks payload-processing ext_proc)

**Error:** The Gen AI Studio > API Keys page hangs for ~10 seconds then shows "Error loading components — the server encountered a problem and could not process your request." Unlike the `gatewayRef` bug above, this affects **every** authenticated MaaS API call (models list, API key search/create), not just `/maas-api/*` paths — requests without an `Authorization` header still fail fast with 401.

**Root cause:** The operator-managed `NetworkPolicy/payload-processing` in `openshift-ingress` only allows ingress on port 9004 (the `payload-processing` ext_proc gRPC service used by the `EnvoyFilter/payload-processing` for model-provider-resolver, API translation, and API-key injection) from pods labeled `gateway.networking.k8s.io/gateway-name: data-science-gateway`. But the MaaS `Tenant`'s `spec.gatewayRef` (correctly) points to `maas-default-gateway`, whose gateway pod carries the label `gateway.networking.k8s.io/gateway-name: maas-default-gateway` — which the policy does **not** allow. Since the `EnvoyFilter` sets `failure_mode_allow: false`, every request that passes auth and reaches the ext_proc filter blocks on the connection until Envoy gives up, surfacing as `ext_proc_error_gRPC_error_14{...connection_timeout}` → HTTP 500 after ~10s.

This is the same class of bug as the `Tenant.spec.gatewayRef` issue documented in [`docs/bugs/maas-bugs-rhoai-34.md`](bugs/maas-bugs-rhoai-34.md) (RHOAI hardcoding `data-science-gateway` assumptions instead of reading the tenant's actual gateway), but it hits the auto-generated `NetworkPolicy` instead of the `HTTPRoute`. It was observed appearing ~4 days after a DSC reconcile on RHOAI 3.4.4.

**Diagnosis:**
```bash
# Gateway controller logs show the ext_proc timeout for any authenticated request
oc logs deployment/maas-default-gateway-openshift-gateway-controller -n openshift-ingress --tail=50 \
  | grep ext_proc_error
# "POST /maas-api/v1/api-keys/search HTTP/2" 500 - ext_proc_error_gRPC_error_14{upstream_connect_error_or_disconnect/reset_before_headers._reset_reason:_connection_timeout} ...

# Confirm the NetworkPolicy selector mismatch
oc get networkpolicy payload-processing -n openshift-ingress \
  -o jsonpath='{.spec.ingress[0].from[0].podSelector.matchLabels}'
# {"gateway.networking.k8s.io/gateway-name":"data-science-gateway"}  <- should include maas-default-gateway

oc get tenant default-tenant -n models-as-a-service -o jsonpath='{.spec.gatewayRef.name}'
# maas-default-gateway  <- confirms the mismatch

# payload-processing pod itself is healthy — this is purely a NetworkPolicy issue
oc get pods -n openshift-ingress -l app=payload-processing
```

**Fix (do NOT edit the `payload-processing` NetworkPolicy directly — the operator reverts it within seconds; confirmed via `resourceVersion`/`generation` jumping after a direct `oc patch`).** Instead, add an **additive** NetworkPolicy targeting the same pods — Kubernetes NetworkPolicies are OR'd together, so this survives operator reconciliation of the original policy:
```bash
cat <<'EOF' | oc apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: payload-processing-maas-gateway-allow
  namespace: openshift-ingress
  labels:
    app.kubernetes.io/part-of: modelsasservice
    app.kubernetes.io/managed-by: rhoai-toolkit
spec:
  podSelector:
    matchLabels:
      app: payload-processing
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: openshift-ingress
          podSelector:
            matchLabels:
              gateway.networking.k8s.io/gateway-name: maas-default-gateway
      ports:
        - port: 9004
          protocol: TCP
EOF
```

**Verify:**
```bash
TOKEN=$(oc whoami -t)
curl -sk -m 15 -H "Authorization: Bearer $TOKEN" -o /dev/null \
  -w "HTTP_CODE:%{http_code} TIME:%{time_total}\n" \
  "https://maas.apps.<cluster>/maas-api/v1/models"
# Should be HTTP_CODE:200 in well under 1s (not 500 after ~10s)
```

### Cluster Observability Operator v1.5.0 Breaks MaaS Dashboard

**Error:** The Observe & Monitor > Dashboard page shows "Internal error" or charts fail to load.

**Root cause:** COO v1.5.0 ships a Perses binary that adds `-web.tls-min-version` as a startup flag, but the StatefulSet image and configuration can get into a mismatch state where the binary doesn't recognize the flag, causing CrashLoopBackOff.

**Diagnosis:**
```bash
# Perses pod in CrashLoopBackOff
oc get pods -n redhat-ods-monitoring | grep perses
# Logs show: "flag provided but not defined: -web.tls-min-version"
oc logs data-science-perses-0 -n redhat-ods-monitoring
```

**Fix — Option A: Rollback to COO v1.4.0** (recommended if v1.5.0 causes issues):
```bash
# Delete subscription and CSV
oc delete subscription cluster-observability-operator -n openshift-cluster-observability-operator
oc delete csv cluster-observability-operator.v1.5.0 -n openshift-cluster-observability-operator

# Recreate pinned to v1.4.0 with Manual approval to prevent auto-upgrade
oc apply -f - <<'EOF'
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: cluster-observability-operator
  namespace: openshift-cluster-observability-operator
spec:
  channel: stable
  installPlanApproval: Manual
  name: cluster-observability-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  startingCSV: cluster-observability-operator.v1.4.0
EOF

# Approve the v1.4.0 InstallPlan
IP=$(oc get installplan -n openshift-cluster-observability-operator --no-headers | grep v1.4.0 | awk '{print $1}')
oc patch installplan "$IP" -n openshift-cluster-observability-operator \
  --type='json' -p='[{"op": "replace", "path": "/spec/approved", "value": true}]'

# Wait for CSV, then recreate Perses StatefulSet
sleep 30
oc delete statefulset data-science-perses -n redhat-ods-monitoring
```

**Fix — Option B: Recreate Perses StatefulSet** (if staying on v1.5.0):
```bash
oc delete statefulset data-science-perses -n redhat-ods-monitoring
# The operator will recreate it with the correct image/args
```

**Verify:**
```bash
oc get pods -n redhat-ods-monitoring | grep perses
# Should show 1/1 Running
```

### Observability Dashboard — GPU Metrics Show "No data" (GPU Operator 26.7.3 / dcgm-exporter 4.9)

**Error:** Observe & Monitor GPU panels are empty and Observe & Monitor > Infrastructure shows "Consumption metrics unavailable. Install a supported GPU operator", even though the GPU Operator is installed and the DCGM exporter targets are `up`.

**Root cause:** NVIDIA GPU Operator 26.7.3 ships dcgm-exporter 4.9.0 (image tag `4.7.0-4.9.0-distroless`), which renamed every DCGM metric and changed units (for example `DCGM_FI_DEV_GPU_UTIL` → `DCGM_FI_DEV_GPU_UTIL_RATIO`, `DCGM_FI_DEV_FB_USED` → `DCGM_FI_DEV_FB_USED_BYTES`). RHOAI 3.5 (collector rules and dashboard) only queries the old names (the toolkit's own DCGM dashboards query both). Tracked as RHAI-139289 (no fix version yet), KCS 7150817, tracker TRK-036.

**Check:**
```bash
oc get pods -n nvidia-gpu-operator -l app=nvidia-dcgm-exporter \
  -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'   # ...:4.7.0-4.9.0-distroless = affected
```

**Workaround:** pin the exporter to the GPU Operator 26.7.2 build (all three fields together; the exporter pods restart, workloads don't):
```bash
CP=$(oc get clusterpolicy -o jsonpath='{.items[0].metadata.name}')
oc patch clusterpolicy "$CP" --type merge -p \
  '{"spec":{"dcgmExporter":{"repository":"nvcr.io/nvidia/k8s","image":"dcgm-exporter","version":"4.6.1-4.8.4-distroless"}}}'
# Revert once RHOAI ships the fix:
oc patch clusterpolicy "$CP" --type merge -p '{"spec":{"dcgmExporter":{"repository":null,"image":null,"version":null}}}'
```
Disconnected clusters: mirror `nvcr.io/nvidia/k8s/dcgm-exporter:4.6.1-4.8.4-distroless` first.

Or run `scripts/fix-dcgm-exporter-metrics.sh` (`--status` to check, `--revert` to undo; also `--dry-run`, `--force`). It pins every ClusterPolicy only when the GPU Operator's default exporter is >= 4.9.0 and never touches a custom exporter version without `--force`. Then refresh the console dashboard with `scripts/deploy-dashboards.sh --dashboard dcgm`. The pin also holds back later exporter updates (including CVE rebuilds), so revert it once RHAI-139289 ships a fix.

The toolkit's DCGM dashboards (console, Grafana, NIM) query both the old and new metric names, so they work with either exporter version, with or without the pin.

For installs, the GPU Operator install paths only warn with the fix command. Set `DCGM_EXPORTER_PIN=true` to apply the pin during install.

**RHOAI 3.5.1: utilization still empty with the pin.** Temperature, memory, power and clock panels work but GPU utilization stays empty. The 3.5.1 data-science-collector drops `nvidia_gpu_utilization_ratio` and `nvidia_gpu_memory_utilization_ratio` (and the `accelerator_*` rules built on them) because the prometheus exporter rejects the relabel label `__tmp_scale_needed` ("is not a valid label name"). This is RHAI-130981, fixed in RHOAI 3.5.2; upgrade to 3.5.2 or later (tracker TRK-037).

### Observability Dashboard — GPU Metrics Show "No data" (older cause: no DCGM ServiceMonitor)

> Older, different cause. Current GPU Operator releases create the `nvidia-dcgm-exporter` ServiceMonitor themselves (owned by the ClusterPolicy). If it exists and the targets are `up`, see the dcgm-exporter 4.9 entry above instead.

**Error:** The Observe & Monitor > Dashboard shows "No data" for GPU utilization, while CPU and Memory charts work.

**Root cause:** The `gpu-operator` ServiceMonitor in `nvidia-gpu-operator` only monitors the GPU Operator controller pod, not the DCGM exporter (which exposes GPU metrics on port 9400). A separate ServiceMonitor is needed for DCGM.

**Fix:** Create a ServiceMonitor for the DCGM exporter:
```bash
oc apply -f - <<'EOF'
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: nvidia-dcgm-exporter
  namespace: nvidia-gpu-operator
  labels:
    app: nvidia-dcgm-exporter
spec:
  endpoints:
  - path: /metrics
    port: gpu-metrics
    interval: 30s
  namespaceSelector:
    matchNames:
    - nvidia-gpu-operator
  selector:
    matchLabels:
      app: nvidia-dcgm-exporter
EOF
```

**Verify** (wait ~60s for scraping to start):
```bash
TOKEN=$(oc create token prometheus-k8s -n openshift-monitoring)
curl -sk -H "Authorization: Bearer $TOKEN" \
  --data-urlencode 'query=DCGM_FI_DEV_GPU_UTIL or DCGM_FI_DEV_GPU_UTIL_RATIO' \
  "https://thanos-querier-openshift-monitoring.apps.<cluster>/api/v1/query"
# Should return results for each GPU node (the query covers both exporter metric names)
```

### HardwareProfile Toleration Error — `value must be empty when operator is Exists`

**Error:** InferenceService stuck at `ReconcileFailed` with: `Deployment is invalid: spec.template.spec.tolerations[0].operator: Invalid value: "True": value must be empty when operator is 'Exists'`

**Root cause:** The HardwareProfile has `operator: Exists` with `value: "True"` in its toleration. When `operator` is `Exists`, `value` must be empty. KServe reads tolerations from the HardwareProfile and applies them to the deployment — fixing the InferenceService alone won't help because KServe keeps overwriting from the HardwareProfile.

**Fix:** Fix the HardwareProfile (not the InferenceService):
```bash
HP_NAME="<hardware-profile-name>"  # e.g. gpu-profile-nvidia-l40s
oc get hardwareprofile "$HP_NAME" -n redhat-ods-applications -o json | \
  python3 -c "
import json, sys
data = json.load(sys.stdin)
for t in data['spec']['scheduling']['node']['tolerations']:
    if t.get('operator') == 'Exists':
        t.pop('value', None)
json.dump(data, sys.stdout)
" | oc replace -f -
```

Then force the InferenceService to reconcile:
```bash
oc get inferenceservice <name> -n <namespace> -o json | \
  python3 -c "
import json, sys
data = json.load(sys.stdin)
for t in data['spec']['predictor']['tolerations']:
    if t.get('operator') == 'Exists':
        t.pop('value', None)
json.dump(data, sys.stdout)
" | oc replace -f -
```

### DSC NotReady — Kueue `Managed` Not Supported

**Error:** DataScienceCluster shows `NotReady` with: `Kueue managementState Managed is not supported, please use Removed or Unmanaged`

**Root cause:** When the standalone Kueue operator is already installed, the DSC's Kueue component must be set to `Unmanaged` to avoid conflicts.

**Fix:**
```bash
oc patch datasciencecluster default-dsc --type='json' \
  -p='[{"op": "replace", "path": "/spec/components/kueue/managementState", "value": "Unmanaged"}]'
```

---

## Feature Store (Feast)

### FeatureStore Missing from Dashboard Despite Healthy Pods (RBAC permissions.py Namespace Mismatch)

**Symptom:** The `FeatureStore` CR is `Ready`, all pods (`registry`/`online`/`offline`) are `Running`, the required labels (`feature-store-ui: enabled`, `opendatahub.io/dashboard: "true"`) and `restAPI: true` are all correctly set, and `feast-<name>-registry`/`feast-<name>-registry-rest` services both exist — yet the Feature Store still doesn't appear anywhere in the RHOAI dashboard.

**Root cause:** This is specific to the banking demo (`RHRolun/banking-feature-store`, branch `rbac`) but the pattern applies to any Feast repo using `NamespaceBasedPolicy`. Its `feature_repo/permissions.py` defines:
```python
prod_namespaces = ["banking"]
all_resources = Permission(
    name="all_resources",
    types=ALL_RESOURCE_TYPES,
    policy=NamespaceBasedPolicy(namespaces=prod_namespaces),
    actions=[AuthzedAction.DESCRIBE] + READ,
)
```
`NamespaceBasedPolicy` checks `prod_namespaces` against the **OpenShift namespace** the FeatureStore is deployed into — but `"banking"` here is the **Feast project name**, not a namespace. Unless the target namespace is literally called `banking`, every registry `DESCRIBE`/list call is denied, and the dashboard's feature-store discovery (which queries the registry's REST API) silently gets back an empty list — no error surfaces in the dashboard UI itself.

**Diagnosis:**
```bash
FEAST_POD=$(oc get pods -n <namespace> -l feast.dev/name=<name> -o jsonpath='{.items[0].metadata.name}')

# Look for this exact error in the registry container's logs
oc logs -n <namespace> $FEAST_POD -c registry --tail=100 | grep "permitted namespaces"
# ERROR:feast.permissions.enforcer:Permission denied: Permission all_resources denied
#   execution of ['DESCRIBE'] to Project:<project>: User is not added into the permitted namespaces

# Confirm the mismatch directly in the persisted repo checkout
oc exec -n <namespace> $FEAST_POD -c registry -- \
  grep 'prod_namespaces =' /feast-data/<name>/feature_repo/permissions.py
```

**Fix (no git fork/push required — patches the already-cloned checkout on the `/feast-data` emptyDir in place; the patch is lost on pod restart, see "Feast Permissions and Online Store Reset After a Cluster Restart" below):**
```bash
FEAST_POD=$(oc get pods -n <namespace> -l feast.dev/name=<name> -o jsonpath='{.items[0].metadata.name}')

oc exec -n <namespace> $FEAST_POD -c registry -- \
  cp /feast-data/<name>/feature_repo/permissions.py /feast-data/<name>/feature_repo/permissions.py.bak

oc exec -n <namespace> $FEAST_POD -c registry -- \
  sed -i 's/prod_namespaces = \[.*\]/prod_namespaces = ["<namespace>"]/' \
  /feast-data/<name>/feature_repo/permissions.py

oc exec -n <namespace> $FEAST_POD -c registry -- \
  sh -c "cd /feast-data/<name>/feature_repo && feast apply"
```
No pod restart is needed — `feast apply` writes directly into `registry.db`, which the running `serve_registry` process reads live.

**This is now automated:** `./rhoai-toolkit.sh` → `deploy_banking_demo` patches this automatically after the Feast pod comes up, and `Diagnose Feature Store`'s automatic-fixes flow (`check_featurestore_rbac_namespace` / `fix_featurestore_rbac_namespace` in `lib/utils/rhoai-version.sh`) detects and fixes it on existing deployments too.

**Caveat:** This patch lives on the `/feast-data` emptyDir (volume `feast-data: {}`, no PVC), not upstream. On every pod restart (node stop, overnight cluster stop/resume) `feast-init` re-clones from the original repo and the bug reappears. For a fix that survives that, fork the repo, apply the same one-line change, and point `spec.feastProjectDir.git.url` at your fork.

**Verify:**
```bash
curl -sk -H "Authorization: Bearer $(oc whoami -t)" \
  "https://<dashboard-route>/api/featurestores"
# Should list the feature store instead of {"featureStores":[]}
```

### Feast Permissions and Online Store Reset After a Cluster Restart

**Symptom:** After a node stop or an overnight cluster stop/resume, workbench, notebook or dashboard calls fail with `FeastPermissionError: Permission all_resources denied execution of ['DESCRIBE'] to FeatureView:...: User is not added into the permitted namespaces`, and online retrieval returns no values.

**Root cause:** The Feast operator (RHOAI 3.5) keeps the feature repo and the SQLite online store on an emptyDir volume `/feast-data` (`feast-data: {}` in the `feast-banking-*` pod, no PVC). On every pod restart `feast-init` re-clones `https://github.com/RHRolun/banking-feature-store` (ref `rbac`), the `feast-apply` init container re-registers its upstream `feature_repo/permissions.py` (`all_resources`, `NamespaceBasedPolicy(namespaces=["banking"])`), and `/feast-data/online_store.db` starts empty. The toolkit's one-time permissions.py replacement (`lib/manifests/feast/permissions.py.tmpl`, applied by `deploy_banking_demo`) is lost. The official docs (Working with machine learning features 3.5, §2.2.4 "Example PVC configuration") offer PVC persistence for the online store, offline store and registry, which would keep the online store, but `feast-apply` would still re-register the upstream permissions.py on each start. A durable permissions fix needs a repo/ref with the correct permissions.py (follow-up, TRK-038).

**Fix:**
```bash
# Check (read-only; exit 1 if the upstream permissions are active)
./scripts/fix-feast-permissions.sh -n <namespace> --status

# Re-apply the toolkit permissions.py, run feast apply, then feast materialize
./scripts/fix-feast-permissions.sh -n <namespace>
```
The script is idempotent; re-run it after every Feast pod restart or cluster resume. Options: `--name NAME` (default `banking`), `--no-materialize`. The toolkit-ops check `demo:feast-demo/feastperms:banking` reports the same state.

### FeastModuleImportError for RemoteRegistryConfig in a Workbench

**Symptom:** In a workbench notebook, creating a `FeatureStore` fails with `FeastModuleImportError: Could not import module 'feast.infra.registry.remote' while attempting to load class 'RemoteRegistryConfig'`, caused by `ModuleNotFoundError: No module named 'grpc'`.

**Root cause:** The RHOAI 3.5 workbench image `s2i-generic-data-science-notebook:3.5` ships `feast 0.64.0` without `grpcio` (feast's optional `grpcio` extra), so the remote registry client cannot load. The Feast server image is 0.65.0. This is not in the official docs or known issues, and no Jira was found (searched 2026-12-14). See TRK-038.

**Fix:** `pip install grpcio` in the notebook (needs egress). `feast-online-retrieval.ipynb` and `feast-banking-complex.ipynb` now do this when `grpc` is missing.

### Missing authorization header / 401 Invalid or expired access token from Feast

**Symptom:** Feast client calls are rejected with "Missing authorization header" (gRPC registry) or `401 Invalid or expired access token` (online store REST).

**Root cause:** The notebook used `auth={"type": "no_auth"}` while the FeatureStore CR has `authz: kubernetes: {}`, so no token is sent.

**Fix:** Use `auth={"type": "kubernetes"}`, which sends the workbench ServiceAccount token. Both feast demo notebooks now do.

---

## Guardrails (NeMo) — University Safeguard Demo

### HAP Detector InferenceService Stuck Not Ready

**Symptom:** `oc get inferenceservice hap-detector -n <namespace>` stays `False`/empty for several minutes after `./demo/university-safeguard-demo/deploy.sh`.

**Cause:** First deploy pulls `ibm-granite/granite-guardian-hap-38m` from the Hugging Face Hub at pod startup (`storageUri: hf://...`) — this can take a few minutes on a cold cluster, even though the model itself is small (38M params).

**Fix:** Just wait — `wait_for_hap_detector` in `lib/functions/university-safeguard.sh` polls for up to 10 minutes. Check progress with:
```bash
oc logs -n <namespace> -l serving.kserve.io/inferenceservice=hap-detector -c kserve-container --tail=50
```

### `hap_alert` Never Appears in Logs Even for Obviously Toxic Input

**Cause:** `check_hap_input`/`check_hap_output` (in the `actions.py` key of the `<name>-config` ConfigMap) call the detector's `/api/v1/text/contents` endpoint directly. If `HAP_DETECTOR_URL` is wrong, or the detector isn't `Ready` yet, the request fails and the action **fails open** (logs a `hap_detector_error` event and returns `False`, so the message is allowed through rather than the pipeline crashing).

**Diagnosis:**
```bash
oc logs -n <namespace> deploy/<guardrails-name> -c nemo-guardrails | grep -E "hap_alert|hap_detector_error"
oc get svc hap-detector-predictor -n <namespace>   # confirm the service name matches HAP_DETECTOR_URL
oc get nemoguardrails <guardrails-name> -n <namespace> -o jsonpath='{.spec.env}'  # confirm HAP_DETECTOR_URL is set
```

**Fix:** Ensure the HAP `InferenceService` is `Ready` before the `NemoGuardrails` CR is applied (the deploy script already sequences this), and that `HAP_DETECTOR_URL` matches the actual predictor service name (`<isvc-name>-predictor.<namespace>.svc.cluster.local`, no path/port suffix needed — the runtime listens on the default KServe port 80/8080 mapping).

### Detection Score/Label Semantics

Verified against a live `granite-guardian-hap-38m` response on `cluster-v5zjc` (2026-09-03): the response shape is `[[{"start", "end", "text", "detection", "detection_type", "score", "evidences", "metadata"}]]`. The actual class label (e.g. `"LABEL_1"` for toxic) is in **`detection_type`** — `detection` is just the algorithm name (`"single_label_classification"`), and `sequence_classification` is not present at all in this runtime's response (despite appearing in some FMS-orchestrator doc examples for other detectors). `_call_hap_detector` in `actions.py` uses `detection_type` accordingly. The `check_hap_*` actions treat any detection with `score >= HAP_THRESHOLD` (default `0.5`) as flagged. If you see false positives/negatives, tune `HAP_THRESHOLD` via the `NemoGuardrails` CR's `spec.env`, or inspect a raw response directly:
```bash
oc run -it --rm debug --image=registry.access.redhat.com/ubi9/ubi-minimal --restart=Never -n <namespace> -- \
  curl -s -X POST "http://hap-detector-predictor.<namespace>.svc.cluster.local/api/v1/text/contents" \
    -H 'Content-Type: application/json' -H 'detector-id: hap-detector' \
    -d '{"contents": ["you are a worthless piece of garbage"], "detector_params": {}}'
```

### `envsubst` Strips Colang `$variable` Syntax (Corrupts `rails.co`)

**Symptom:** `/v1/guardrail/checks` or `/v1/chat/completions` returns `{"status":"error", ..., "details":"Error while parsing Colang file: ... Unknown main token '='..."}` after deploying a custom `rails.co` flow.

**Cause:** `envsubst` with no variable-name argument substitutes **every** `$word`/`${word}` pattern it finds in a file — including Colang's own variable syntax (`$user_message`, `$hap_flagged`, etc.), which aren't shell env vars and so get replaced with empty strings, corrupting the flow definition.

**Fix:** Always call `envsubst` with an explicit, quoted list of only the placeholders you want replaced, e.g. `envsubst '${NAMESPACE} ${GUARDRAILS_NAME} ${MAIN_MODEL_URL}' < file.yaml`. See `deploy_university_guardrails_config()` in `lib/functions/university-safeguard.sh` for the pattern used in this demo.

### Open WebUI Shows No Models — Literal `${MODEL_URL:-}` in ConfigMap

**Symptom:** Open WebUI loads but lists no models. `oc get cm openwebui-config -n <namespace> -o jsonpath='{.data.OPENAI_API_BASE_URLS}'` prints the literal text `${MODEL_URL:-}` instead of a URL.

**Cause:** `demo/open-webui-demo/manifests/open-webui.yaml` used `${MODEL_URL:-}`; `envsubst` does not support the `${VAR:-default}` shell syntax and leaves it as literal text. Separately, model detection used to take the first `InferenceService` in the cluster (which could be an embedding model like `bge-m3` or a predictive sklearn model) and guess `https://<name>-predictor.<ns>.svc:8080/v1`, and never considered `LLMInferenceService`.

**Fix (already applied in toolkit):** The manifest now uses `${MODEL_URL}` (no default), rendered with an explicit var list (`envsubst '${NAMESPACE} ${MODEL_URL} ${MODEL_TLS_VERIFY}'`). Detection now uses the shared `detect_direct_llm_endpoint` (`lib/functions/notebook-env.sh`), which skips sklearn/onnx/embedding/guardrails-detector models, prefers a vLLM `InferenceService`, and falls back to an `LLMInferenceService` workload Service. `deploy.sh` also restarts the deployment after applying, since the config is only read at startup (`ENABLE_PERSISTENT_CONFIG=False`). Re-run `./demo/open-webui-demo/deploy.sh -n <namespace>` to pick up the fix on an already-affected cluster.

### NeMo Guardrails Config: `openai_api_base` vs `base_url`

**Symptom:** `{"error":"Could not load guardrails configuration.","details":"Your config uses 0.21-style LangChain conventions ... rename \`openai_api_base\` to \`base_url\`..."}`

**Cause:** The RHOAI 3.5 NeMo Guardrails version (0.23.0+) removed the older LangChain-style `openai_api_base` key. Use `base_url` in `models[*].parameters` instead. (The base `demo/nemo-guardrails-demo/manifests/*-selfcheck-config.yaml` templates still use `openai_api_base` and may need the same fix if used on RHOAI 3.5.)

### NeMo Guardrails `--selfcheck` Tests Fail With 404 `The model \`test\` does not exist`

**Symptom:** `demo/nemo-guardrails-demo/deploy.sh --selfcheck`'s built-in tests (or the printed sample `curl` commands) fail; vLLM returns HTTP 404 `{"error":...,"message":"The model \`test\` does not exist."}`.

**Cause:** In selfcheck mode, NeMo passes the request's `model` field straight through to the LLM. The tests and sample commands hard-coded `"model": "test"`, which is not a model vLLM serves.

**Fix (already applied in toolkit):** `_nemo_request_model` (`lib/functions/nemo-guardrails.sh`) reads `model_name` from the `<name>-config` ConfigMap and uses it in tests and sample commands, falling back to `test` only in basic mode (which has no LLM and accepts any value). Also fixed: `--selfcheck` used to prompt interactively for a namespace/name and guess `https://<name>-predictor.<ns>.svc:8080/v1` with the resource name as model id; it now auto-detects the chat model (`detect_direct_llm_endpoint`, prefers a plain-http vLLM `InferenceService` because NeMo does not trust the service CA of `LLMInferenceService` https endpoints) and uses the served id (`resolve_served_model_id`). Pass `--model-url URL --model-name SERVED_ID` for an explicit model.

### Lemonade Stand — "Backend error (401)" / `NeMo returned 401: Unauthorized`

**Symptom:** Every chat in the lemonade-stand demo returns "Backend error (401)"; `oc logs deploy/lemonade-stand -n nemo-guardrails-demo` shows `NeMo returned 401: Unauthorized`.

**Cause:** `setup_nemo_guardrails_auth` used to mint a 336h (14-day) ServiceAccount token into Secret `api-token-secret` once and skip it if the Secret already existed, so it was never refreshed. lemonade-stand copies that token into its own Secret `lemonade-stand-secret` at deploy time, so once the NeMo token expired, every chat failed.

**Fix:** The token is now re-minted on every `demo/nemo-guardrails-demo/deploy.sh` run (default duration 8760h / 1 year). On an already-affected cluster, re-run NeMo's deploy to re-mint the token, then re-run lemonade-stand's deploy to pick up the new token:
```bash
./demo/nemo-guardrails-demo/deploy.sh -n <namespace> --selfcheck
./demo/lemonade-stand-demo/deploy.sh
```
`demo/lemonade-stand-demo/deploy.sh` now also warns if `api-token-secret` is missing, and fails with a clear message (instead of silently falling back to a legacy default model name) if NeMo has no LLM configured (basic mode). This also affects `university-safeguard-demo`, which uses the same `setup_nemo_guardrails_auth` function.

### Lemonade Stand — Replies Show `<think>...</think>` or Are Cut Off

**Symptom:** Chat replies in the lemonade-stand demo include visible Qwen3 reasoning (`<think>...`) and/or are cut off before finishing.

**Cause:** Through NeMo's streaming path, the config's `chat_template_kwargs: {enable_thinking: false}` is not applied (non-streaming calls do honor it), and NeMo does not pass the client's system message through, so a `/no_think` instruction in the system prompt has no effect. Replies then include the model's reasoning and get truncated at `max_tokens`.

**Fix (already applied in toolkit):** `demo/lemonade-stand-demo/app/app.py` appends Qwen3's `/no_think` switch to the user message instead (env `DISABLE_THINKING`, default `true`), and strips a leading `<think>...</think>` block from both streamed and non-streamed replies.

### External (Non-Cluster) Main Model: `OPENAI_API_KEY` Env Var Alone Doesn't Authenticate

**Symptom:** `/v1/chat/completions` returns a `200` with `"content": "Internal server error"` in the message body; pod logs show `nemoguardrails.exceptions.LLMAuthenticationError: [401] ... Authentication Error, LiteLLM Virtual Key expected. Received=runtime-provided...`.

**Cause:** Omitting `api_key` from `config.yaml`'s `models[main].parameters` and relying solely on the `OPENAI_API_KEY` container env var (sourced from a Secret) did not authenticate correctly against an external LiteLLM/LiteMaaS endpoint on this NeMo Guardrails version.

**Fix:** Set `api_key` explicitly in `config.yaml`, templated via `envsubst` from the same value stored in a Secret at deploy time (see `demo/university-safeguard-demo/manifests/nemo-guardrails-config.yaml`). Known trade-off: the raw key ends up visible via `oc get configmap <name>-config -o yaml` in-cluster (not committed to git).

### NeMo Eval (`deploy.sh --eval`) — Every Prompt Is an `error`

**Symptom:** The report shows `errors` equal to the number of prompts for a config.

**Cause:** The model behind the config is unreachable, or the `outage` config (judge pointed at an unreachable URL, by design) was selected.

**Fix:** For `selfcheck`/`layered`, check that the chat model endpoint is reachable and that `--model-url` / `--model-name` are right. For `outage`, errors are expected; read the fail-open vs fail-closed views. Use `--no-llm` to run only `builtin` and `outage`.

### NeMo Eval — Target Marked "config_id not honoured"

**Symptom:** The runner reports `config_id not honoured: rails ... fired but are not expected for config ...`.

**Cause:** `rails_status` shows a rail not expected for that config, so `/v1/guardrail/checks` did not apply the requested `config_id`.

**Fix:** Re-run the runner (`demo/nemo-guardrails-demo/eval/guardrails_eval.py`) with `--api chat`, which sends `/v1/chat/completions` with `guardrails.config_id`.

### NeMo Eval — Run Aborts With 401

**Cause:** The eval uses a 1h token for `nemo-guardrails-service-account` and only falls back to your `oc whoami -t` token (with a warning) when that ServiceAccount is missing. A 401 means neither token was accepted: the ServiceAccount or its `view` RoleBinding is missing and your own login has expired or is certificate-based. A 503 right after a fresh deploy is the Route not serving yet; the deploy now waits up to 120 s for it.

**Fix:** run `demo/nemo-guardrails-demo/deploy.sh` once so the ServiceAccount and RoleBinding exist (or `oc login` again), then re-run `--eval`.

### NeMo Eval — TLS Certificate Verify Failed

**Cause:** The eval verifies the Route's certificate against the system roots plus the cluster ingress CA (`openshift-config-managed/default-ingress-cert`). A custom ingress certificate from a private CA that is in neither fails verification.

**Fix:** pass the private CA to the runner with `--cacert`, or, on a throwaway cluster only, re-run with `deploy.sh --eval --eval-insecure`. Without verification, anyone who can spoof the Route hostname receives the bearer token.

### NeMo Eval — `selfcheck` Flags Safe Prompts (False Positives)

**Cause:** The judge model answers in sentences instead of a plain Yes/No.

**Fix:** Check `enable_thinking: false` in the config's `chat_template_kwargs` and the judge prompt in `demo/nemo-guardrails-demo/manifests/eval/nemo-eval-selfcheck-config.yaml`. The judge is also noisy by nature (a few points run to run).

---

## AutoRAG / OGX (RHOAI 3.5+)

Full write-up: [`docs/bugs/autorag-ogx-3.5-cascade.md`](bugs/autorag-ogx-3.5-cascade.md). OCI 401 deep dive: [`docs/reference/BUG-REPORT-OGX-REGISTRY-AUTH-401.md`](reference/BUG-REPORT-OGX-REGISTRY-AUTH-401.md) ([RHOAIENG-96724](https://redhat.atlassian.net/browse/RHOAIENG-96724)).

### OGXServer Phase Failed — HTTP 401 OCI labels

**Symptom:** `oc get ogxserver` shows `Phase: Failed`; condition `ConfigGenerationFailed` with HTTP 401 fetching `registry.redhat.io/rhoai/odh-ogx-core-rhel9@sha256:...` labels.

**Cause:** Operator in-process OCI-label client is anonymous; kubelet pull of the same digest works.

**Fix:** Do not rely on `spec.baseConfig` alone for AutoRAG. Re-run `demo/autorag-demo/deploy.sh` on 3.5+ so it applies the full cascade (`overrideConfig` + `rh-dev`). See cascade doc Issue 1.

### Secret not found / need `ogx.io/watch`

**Symptom:** Operator reports "Secret not found" (or ConfigMap not found) for objects that exist and RBAC allows.

**Cause:** Namespace-scoped informer only watches resources labeled `ogx.io/watch=true`.

**Fix:** `oc label secret <name> ogx.io/watch=true -n <ns>` (same for referenced ConfigMaps). Commit `392a059`; cascade Issue 2.

### OGX CrashLoopBackOff — empty API token or stripped Milvus config

**Symptom:** OGX pod CrashLoopBackOff with EnvVarError on empty `VLLM_*_API_TOKEN`, or pydantic errors missing Milvus `token` / `persistence.backend`.

**Cause:** Empty string env vars fail validation; CRD providers/`baseConfig` merge path strips runtime-required fields.

**Fix:** Use the toolkit `overrideConfig` + `rh-dev` path (no CRD providers; tokens set to literal `unused`). Re-run `demo/autorag-demo/deploy.sh`. Cascade Issues 3–4; commits `0ac7211`, `df8b5b4`.

### AutoRAG run fails at search-space-preparation — nomic offline

**Symptom:** Optimization run fails during search-space-preparation.

**Cause:** Base config registers nomic embedding models; OGX runs with `HF_HUB_OFFLINE=1` so they cannot download.

**Fix:** `deploy.sh` `_patch_ogx_config_remove_offline_models` strips nomic; use remote CPU `bge-m3` InferenceService. Also keep vLLM `base_url` on the internal service URL (not MaaS). Cascade Issue 5.

### AutoRAG/AutoML "S3 Connection must use HTTPS" when selecting files

**Symptom:** In Gen AI studio > AutoRAG (or AutoML), the "Select file or folder" dialog shows *"S3 Connection must use HTTPS. The connection aws-connection-autorag-docs is configured using HTTP."*

**Cause:** The dashboard UI rejects S3 connections with an `http://` endpoint. Older `demo/autorag-demo/deploy.sh` and `demo/automl-demo/deploy.sh` wrote the in-cluster endpoint (`http://seaweedfs-s3.<ns>.svc:8333`) into the connection secret.

**Fix:** Re-run `demo/autorag-demo/deploy.sh -n autorag-demo` (or the automl one). The connection now uses the backend's edge-TLS Route via `get_storage_external_endpoint` (`https://seaweedfs-s3-<ns>.apps.<cluster-domain>`); the DSPA keeps the in-cluster HTTP endpoint. Verified 2026-11-10 on RHOAI 3.5.1 and 3.4.6.

### AutoML/AutoRAG Pipelines Missing in a Project

**Symptom:** The dashboard AutoRAG or AutoML page has nothing to run, and the project's pipeline list has no AutoML/AutoRAG pipelines.

**Cause:** A DSPA created from YAML needs `spec.apiServer.managedPipelines: {}` (RHOAI 3.5 Working with AutoRAG ch.3 and Working with AutoML prerequisites). Without it no managed pipelines are registered. Older toolkit versions omitted it.

**Fix:** Re-run `demo/autorag-demo/deploy.sh` or `demo/automl-demo/deploy.sh`; it re-applies the DSPA when the field is missing. Or patch it:
```bash
oc patch dspa <name> -n <ns> --type merge -p '{"spec":{"apiServer":{"managedPipelines":{}}}}'
```
Verify from the pipeline list, not the DSPA condition: `ManagedPipelineValid` stays False ("no explicit pipeline list") even when it works. Expected pipelines: `documents-rag-optimization-pipeline`, `documents-indexing-pipeline`, `autogluon-tabular-training-pipeline`, `autogluon-timeseries-training-pipeline`. If runs fail with image pull errors, see RHOAIENG-64768 (TRK-034, needs confirmation on 3.5).

### OGXServer Phase Failed — ConfigMap Reference Not Found Despite Existing

**Symptom:** `OGXServer` phase `Failed` with `failed to find referenced ConfigMap <ns>/llama-stack-config` although the ConfigMap exists.

**Cause:** The operator informer only sees ConfigMaps labelled `ogx.io/watch=true`.

**Fix:** `oc label configmap llama-stack-config -n <ns> ogx.io/watch=true --overwrite` (`demo/autorag-demo/deploy.sh` now does this).

### autorag-ogx CrashLoop — MilvusVectorIOConfig Validation Error

**Symptom:** CrashLoop with `ValidationError: 2 validation errors for MilvusVectorIOConfig token / persistence Field required`.

**Cause:** `OGXServer` was created before the `overrideConfig` fix (distribution `rh` + `baseConfig` + inline providers).

**Fix:** Re-run `demo/autorag-demo/deploy.sh -n autorag-demo` (recreates it with `rh-dev` + `overrideConfig`); see `docs/bugs/autorag-ogx-3.5-cascade.md`.

### OGXServer landed in `default` namespace

**Symptom:** On idempotent re-run, OGXServer is applied to `default` instead of the demo namespace.

**Cause:** `NAMESPACE` was not exported when earlier resources already existed.

**Fix:** Unconditional `export NAMESPACE` at top of deploy path (`d31ca81`). Re-run `deploy.sh` with the intended `-n` / default namespace. Cascade Issue 6.

### DSC Not Ready: ogx degraded

**Symptom:** After a cluster stop/start, `oc get dsc` shows phase `Not Ready` with Ready condition message `Some modules are degraded: ogx` (`ModulesReady=False`). toolkit-ops `check-platform.sh` reports `platform/dsc-phase` FAIL. The DSC's own `OGXReady` condition is True. The OGX module CR (`default-ogx`) has `Degraded=True`, reason `UnhealthyOGXServers`, message like `Unhealthy OGXServer instances: ai-tenants/lsd-genai-playground, autorag-demo/autorag-ogx`, with `lastTransitionTime` at the time the cluster came back. Every listed OGXServer is `status.phase: Ready` and its pod is Running and serving.

**Cause:** The OGX module operator (`opendatahub-ogx-operator` Deployment in `redhat-ods-applications`) marks servers unhealthy while nodes and the API are coming back, and does not re-evaluate once they recover. Its logs show leader-election/API timeouts at resume time. Status only; nothing is broken. Verified 2026-12-07 on RHOAI 3.5 / OCP 4.22.22 (RHDP sandbox stopped overnight); also seen 2026-12-03.

**Diagnose (read-only):**

```bash
oc get ogx default-ogx -o jsonpath='{.status.conditions[?(@.type=="Degraded")].message}{"\n"}'
oc get ogxserver -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase
```

If every server listed in the message shows `PHASE` `Ready`, the status is stale. `check-platform.sh` detects this and appends `(stale: every OGXServer the module lists is Ready)` to the dsc-phase FAIL message.

**Fix:** Restart the module operator pod; its Deployment recreates it:

```bash
oc delete pod -n redhat-ods-applications -l app.kubernetes.io/name=opendatahub-ogx-operator
```

Within about 20 s `default-ogx` reports `Healthy: No unhealthy OGXServer instances detected` and the DSC goes `Ready`.

---

## Financial Loan Demo

### Web App Uses Mock Predictions Instead of the Real Model

**Symptom:** The financial-loan web app's `/api/predict` always works, but never seems to call a real model. Web app logs show `Using mock prediction` instead of `✓ Using API endpoint for prediction`.

**Cause:** `deploy.sh` does not deploy the scikit-learn predictive model (`InferenceService` `microloan-sklearn`) until a trained model artifact exists in S3; until then the app falls back to its mock/local prediction.

**Fix:**
1. In the `model-training` workbench, run `demo/financial-loan-demo/notebooks/predictive-model-development.ipynb`. It uploads `model.joblib` to `s3://models/microloan/model.joblib` via data connection `aws-connection-minio`.
2. Deploy the model: `./demo/financial-loan-demo/deploy.sh -n financial-loan-demo --deploy-model`. This creates `ServingRuntime` `mlserver-runtime` (from template `mlserver-runtime-template` in `redhat-ods-applications`), the `InferenceService` `microloan-sklearn`, sets `SKLEARN_API_URL` in `ConfigMap` `webapp-config`, and restarts `deployment/microloan-webapp`. A normal (non-`--deploy-model`) run also does this automatically, non-fatally, once the model exists in S3.
3. Confirm from the web app logs: `✓ Using API endpoint for prediction` means the real model is in use; `Using mock prediction` means it is still not deployed.

### `/api/explain` Returns Template Text Instead of an LLM Explanation

**Symptom:** `/api/explain` returns a short canned sentence (e.g. "Loan approved with 71.7% approval probability. DTI ratio ...") instead of an LLM-generated explanation. Web app log shows `LLM Response status: 404` and `LLM Error: {"error":{"message":"The model \`qwen3-8b\` does not exist." ...}}`.

**Cause:** `deploy.sh` put the `LLMInferenceService` resource name (e.g. `qwen3-8b`) into `webapp-config`'s `LLM_MODEL_NAME`, but vLLM serves the model under `LLMInferenceService.spec.model.name` (e.g. `RedHatAI/Qwen3-8B-FP8-dynamic`), not the resource name.

**Fix (already applied in toolkit):** `resolve_served_model_id <name> <namespace>` in `lib/functions/notebook-env.sh` resolves the actual served id (LLMInferenceService `spec.model.name`, else InferenceService `--served-model-name`, else the resource name); `demo/financial-loan-demo/deploy.sh` uses it for both `webapp-config` and the `demo-config-env` notebook config. To fix an already-affected cluster:
```bash
oc get llminferenceservice <name> -n <ns> -o jsonpath='{.spec.model.name}'
oc patch configmap webapp-config -n <ns> --type merge -p '{"data":{"LLM_MODEL_NAME":"<served-id>"}}'
oc rollout restart deployment/microloan-webapp -n <ns>
```

**Note:** `/api/explain` reads the last prediction from the Flask session cookie. Calling it without first calling `/api/predict` in the same session returns "No prediction data available. Please run a prediction first." — this is expected, not a bug.

### Model Registry API returns 401/403 or times out from a workbench

**Symptom:** Cell 26 of `predictive-model-development.ipynb` (or any REST call to the Model Registry from a project workbench) fails with HTTP 401/403, an SSL error, or a connection timeout. `check-notebooks.sh` reports `registry-auth` FAIL.

**Cause (RHOAI 3.5):** the registry only serves `https-api` (8443, kube-rbac-proxy). Older toolkit code called `http://model-registry.rhoai-model-registries.svc:8080` with no auth.
- Timeout: the operator-owned NetworkPolicy `<registry>-https-route` in `rhoai-model-registries` only admits ingress routers and namespaces labelled `opendatahub.io/generated-namespace=true` on 8443, so a normal project namespace cannot reach the Service.
- 401/403: the workbench ServiceAccount has no permission on the registry.
- SSL error: the client does not trust the CA of the endpoint.

**Fix (already applied for financial-loan-demo, 2026-12-07):**
1. Endpoint: `resolve_model_registry_endpoint` (`lib/functions/model-registry.sh`) detects `https-api` vs legacy `http-api` from the Service port names and, for https, uses the operator's HTTPS Route (`https://<route-host>`). `MODEL_REGISTRY_URL`, `MODEL_REGISTRY_NAME`, `MODEL_REGISTRY_NS` and `MODEL_REGISTRY_CA` are written to `notebook-env`. `MODEL_REGISTRY_USE_SERVICE=1` forces the in-cluster `.svc` URL with the service CA; you must then allow ingress to the Service yourself.
2. Permission: `grant_model_registry_access` creates RoleBinding `<registry>-<project>-sa-access` in `rhoai-model-registries` (Group `system:serviceaccounts:<project>` to Role `registry-user-<registry>`). Equivalent in the dashboard: Settings > AI registry settings > Manage permissions > Projects. The default `<registry>-users` group is deprecated since RHOAI 3.4.
3. CA: the notebook verifies TLS against `MODEL_REGISTRY_CA` (default `/etc/pki/tls/custom-certs/ca-bundle.crt` for the Route).
4. Re-run `./demo/financial-loan-demo/deploy.sh -n <ns>`, then `.claude/skills/toolkit-ops/checks/check-notebooks.sh --demo financial-loan-demo`.

Manual check:
```bash
oc get rolebinding -n rhoai-model-registries -l rhoai-toolkit/registry-access-for=<ns>
oc get networkpolicy -n rhoai-model-registries
```

**Also applies (fixed 2026-12-07, offline-verified only, not yet verified live):**
- `pipeline-demo` KFP `register-model` step fails with 401/403 or an SSL error: the project has no RoleBinding (re-run `demo/pipeline-demo/deploy.sh`, which also covers the `pipeline-runner-<dspa>` ServiceAccount). If the step prints that registration was skipped, `registry_url` is empty: set the run parameter to the Route URL `deploy.sh` printed (`KFP run parameter: registry_url=...`).
- Elyra `04-register.ipynb`: Elyra nodes do not get `notebook-env`, so add `MODEL_REGISTRY_URL` to the node's environment variables. It skips if unset.
- `lib/functions/model-catalog.sh` (`catalog_add_from_registry`): "empty token" means `oc whoami -t` returned nothing (certificate kubeconfig); log in with a token (`oc login`). On 401/403 it prints the hint: `oc create rolebinding ... --role=registry-user-<name> --user=<username>`, or use Manage permissions in the dashboard.
- Role name: the 3.5 Managing model registries guide spells it `registry-users-<name>`, a live cluster showed `registry-user-<name>`; the toolkit matches both. Check with `oc get role -n rhoai-model-registries`.

See `docs/COMPATIBILITY-TRACKER.md` TRK-029.

---

## Workbench Demo Deploys

### Demo deploy exits 1 after "environment changed, restarting"

**Symptom:** a demo `deploy.sh` (lmeval, pipeline, maas-ratelimit, financial-loan) prints "environment changed, restarting", then "pod not running -- skipping git clone", and exits 1, even though the workbench comes back Ready or the clone already exists.

**Cause (fixed 2026-12-07):** the restart did not wait for the new pod, `wait_for_workbench` could pick up the terminating pod, and a failed or skipped clone aborted `ensure_workbench`. Tokens/keys were also re-minted on every run, which changed the env and restarted the workbench each time.

**Fix (already applied):**
- The restart waits for the new pod to be Ready (new uid, no `deletionTimestamp`). Variables: `NOTEBOOK_ENV_RESTART_TIMEOUT` (default 300s), `NOTEBOOK_ENV_RESTART_POLL` (default 10s). `attach_secret_to_notebooks` waits quietly up to 60s.
- `wait_for_workbench` ignores terminating pods. `clone_repo_in_workbench` waits up to `CLONE_WAIT_TIMEOUT` (default 180s). `clone_if_missing` returns 0 when the pod is not running (only a failed clone returns 1). `ensure_workbench` no longer aborts on a clone failure.
- No restart on repeat runs: the EvalHub token in `notebook-env` is reused when its JWT matches the ServiceAccount name+uid and has more than `EVALHUB_TOKEN_MIN_REMAINING` seconds left (default 604800 = 7 days); `EVALHUB_TOKEN_ROTATE=1` forces a new one. `demo/maas-ratelimit-demo` reuses Secret `maas-api-keys` when annotations `toolkit.rhoai/maas-subscriptions` match, `toolkit.rhoai/maas-key-expires-at` is more than 24h away and each key still returns 200 on `/v1/models`; `MAAS_KEY_ROTATE=1` forces re-mint.
- `NOTEBOOK_ENV_NO_RESTART` still skips the restart entirely.

If it still fails, raise `NOTEBOOK_ENV_RESTART_TIMEOUT` / `CLONE_WAIT_TIMEOUT` (slow image pull or GPU scheduling) and check the workbench pod with `oc get pods -n <ns>`.

---

## EvalHub (lmeval-demo)

### Every EvalHub job fails: `400 ... mlflow_request_failed ... Workspace context is required for this request`

**Symptom:** `client.jobs.submit(...)` (SDK) or a new evaluation run in the dashboard fails with HTTP 400; the body says the MLflow request failed with `INVALID_PARAMETER_VALUE: Workspace context is required for this request`. EvalHub `/api/v1/health` is healthy and no job is ever created.

**Cause:** RHOAIENG-67534 (RHOAI 3.5 known issue): EvalHub runs with MLflow workspaces disabled, so it calls MLflow without a workspace. Documented trigger: the MLflow CR was created after the EvalHub CR. Seen 2026-11-11 on 3.5.1 even though MLflow existed first. Restarting the EvalHub pod does not help. MLflow itself accepts the tenant namespace as a workspace (`X-MLFLOW-WORKSPACE: lmeval-demo` returns 200).

**Fix:** With the MLflow CR present, recreate the EvalHub CR (back it up first; job history is lost):
```bash
oc get evalhub evalhub -n redhat-ods-applications -o yaml > evalhub-backup.yaml
oc delete evalhub evalhub -n redhat-ods-applications
oc apply -f evalhub-backup.yaml     # strip status/uid/resourceVersion first
```
`demo/lmeval-demo/deploy.sh` now creates the MLflow instance before EvalHub when none exists.

### EvalHub SDK errors: `'coroutine' object is not subscriptable`, `'AsyncEvalHubClient' object has no attribute 'list_providers'`

**Cause:** eval-hub-sdk 0.4 (`pip install "eval-hub-sdk[client]"`, unpinned per the docs): `EvalHubClient` is the async client and the API moved to resource sub-clients.

**Fix:** use `SyncEvalHubClient(base_url=..., auth_token=..., tenant=...)` and `client.providers.list()`, `client.benchmarks.list(provider_id=...)`, `client.jobs.submit(JobSubmissionRequest(...))`, `client.jobs.wait_for_completion(job_id)`. `evalhub-sdk-demo.ipynb` was rewritten accordingly.

### korean-mcq-benchmark: `ValidationError ... provider_id Input should be a valid string (input_value=None)`

**Cause:** the Korean MCQ provider was never registered: its `provider.yaml` lived only in the upstream repo and its adapter image was never built.

**Fix:** re-run `demo/lmeval-demo/deploy.sh -n lmeval-demo` (builds `korean-mcq-adapter` in-cluster) and update the workbench clone (`provider.yaml` is now vendored in `demo/lmeval-demo/adapters/korean-mcq/`).

### EvalHub SDK: `'dict' object has no attribute 'status'`; job submit 400 `resource_does_not_exist` for benchmark `mmlu`

**Symptom:** `health.status` raises `AttributeError: 'dict' object has no attribute 'status'`. Separately, `client.jobs.submit(...)` for benchmark id `mmlu` returns HTTP 400: `{"message_code":"resource_does_not_exist","message":"The benchmark with id 'mmlu' does not exist."}`.

**Cause:** In eval-hub-sdk 0.4, `client.health()` returns a plain dict (`{"status": "healthy", "timestamp": ...}`), not an object. Separately, the EvalHub `lm_evaluation_harness` provider on RHOAI 3.5.1 lists 188 benchmarks but no plain `mmlu`.

**Fix:** Read the health dict directly (`health["status"]`) instead of `.status`. List benchmarks first and use an id that exists (`evalhub-sdk-demo.ipynb` now checks `arc_easy` exists, uses it, and passes `tokenizer` (`TOKENIZER_HF_ID`) since the served name, e.g. `qwen3-8b-eval`, is not a Hugging Face id).

### EvalHub/LMEval "Gated HuggingFace tokenizer error; authentication required" (TRK-113)

**Cause:** This can mean the tokenizer ID does not exist, for example a served model name such as `qwen3-8b-eval`. Hugging Face answers 401 for unknown repos.

**Fix:** Check the tokenizer ID (`TOKENIZER_HF_ID`, or the `rhoai-toolkit/tokenizer-hf-id` annotation on the eval InferenceService) before adding an HF token. See TRK-113.

---

## OpenShift Lightspeed (lightspeed-demo)

### "[LLM Backend] An error occurred during LLM invocation" with vLLM 500 `'content'`, or empty answers after tool calls (gpt-oss-20b)

**Cause:** vLLM 0.13 bugs (TRK-120): the Responses API fails on a replayed `reasoning` item without `content`, and Chat Completions ignores `tool_choice: "none"`.

**Fix:** Use the RHOAI 3.6 bundled vLLM image (`lib/manifests/maas/models/gpt-oss-20b/llm/model.yaml` pins it). As a temporary workaround for the 500 only, set the OLS provider type to `rhoai_vllm`, which uses Chat Completions instead of the Responses API.

### Lightspeed app server 1/2 Ready, restarting with exit 137, logs "RHOKP MCP not ready (attempt N/36)"

**Cause:** Normal on first install while the RHOKP docs service loads.

**Fix:** Wait about 10 minutes.

### Lightspeed "Illegal header value b'Bearer \x1b[0;36mDetected RHOAI version'"

**Cause:** stdout pollution in `get_maas_api_key` (TRK-122): `detect_rhoai_version` printed to stdout, so the captured key included that line.

**Fix:** Fixed in `demo/lib/rhoai-detect.sh`. Re-run `demo/lightspeed-demo/deploy.sh deploy` to re-mint a clean key.

## GPU Nodes

### Model Pods Stay Pending After Starting Stopped GPU Nodes

**Symptom:** After starting stopped GPU nodes, model pods stay `Pending` with `Insufficient nvidia.com/gpu` while old pods show `ContainerStatusUnknown`.

**Cause:** Stale pods still hold the GPU requests.

**Fix:** `scripts/manage-gpu-nodes.sh cleanup` (also runs automatically at the end of `start`). Also check whether another workload (e.g. a GPU workbench) holds the GPU: `.claude/skills/toolkit-ops/checks/check-infra.sh` reports `gpu-contention` with the holders.

### GPU nodes stopped by an auto-stop policy / `manage-gpu-nodes.sh` "cannot see instance"

**Symptom:** GPU nodes are NotReady every morning (machines show `machine.openshift.io/instance-state: stopped`), and `scripts/manage-gpu-nodes.sh start` fails with *"AWS credentials for account X cannot see instance i-... of this cluster"*.

**Cause:** An external policy (e.g. company or sandbox auto-stop) stops the EC2 instances; nothing in the cluster restarts them. The script needs AWS credentials for the account that hosts *this* cluster. The cluster's Machine API credentials cannot be used: they lack `ec2:StartInstances` (UnauthorizedOperation).

**Fix:** Keep one AWS profile per cluster and pass it:
```bash
aws configure --profile rhoai-35          # keys for this cluster's AWS account, region us-east-2
./scripts/manage-gpu-nodes.sh start --profile rhoai-35
```
`start` waits for the nodes and then runs `cleanup` (deletes stale pods still holding GPU requests). Avoid deleting Machines to "replace" stopped nodes: it works but loses the instances and the policy stops the new ones too.

### `manage-gpu-nodes.sh start` Fails with InsufficientInstanceCapacity

**Symptom:** `scripts/manage-gpu-nodes.sh start` fails with `InsufficientInstanceCapacity`.

**Cause:** AWS has no capacity for that instance type in the AZ right now.

**Fix:** Retry later (capacity often frees within minutes), or scale a MachineSet of another type/AZ.

### vLLM "FA2 is only supported on devices with compute capability >= 8" (FP8 Model on T4 GPU)

**Symptom:** vLLM logs `FA2 is only supported on devices with compute capability >= 8` then `Engine core initialization failed` for an FP8 model.

**Cause:** Pod scheduled on a T4 (g4dn) GPU.

**Fix:** Add `nodeAffinity` `nvidia.com/gpu.compute.major` `Gt 7` to the model's template (`spec.template.affinity` for `LLMInferenceService`).

### DRA GPU demo (`demo/dra-gpu-demo`)

See [DRA-GPU-GUIDE.md](guides/DRA-GPU-GUIDE.md). Status: `./demo/dra-gpu-demo/deploy.sh --status`; toolkit check: `.claude/skills/toolkit-ops/checks/check-infra.sh` (`infra gpu-dra`).

#### Pod Pending: "cannot allocate all claims"

**Symptom:** A pod requesting a ResourceClaim stays `Pending` with `cannot allocate all claims`.

**Cause:** Either the single GPU is already claimed exclusively (expected in the exercise), or the CEL selector matches nothing (e.g. wrong `productName`).

**Fix:** Release the other claim, or pass the right product: `deploy.sh --gpu-product "<productName>"` (default: auto-detected from the ResourceSlice, fallback `NVIDIA L4`).

#### NVIDIADriver ready but no driver pod

**Symptom:** `NVIDIADriver` reports ready but no driver pod runs.

**Cause:** The NVIDIADriver runs no driver until a `GPUCluster` exists.

**Fix:** Create both together: `./demo/dra-gpu-demo/deploy.sh --setup-stack`.

#### GPUCluster notReady / PrerequisiteNotMet

**Symptom:** `GPUCluster` is `notReady` with `PrerequisiteNotMet`.

**Cause:** A `ClusterPolicy` exists. `GPUCluster` and `ClusterPolicy` cannot coexist in GPU Operator 26.7.x (TRK-020 in `docs/COMPATIBILITY-TRACKER.md`), so the demo needs a dedicated cluster and refuses to run if any ClusterPolicy exists.

**Fix:** Use a cluster without a ClusterPolicy. Create the DRA node with `./scripts/create-gpu-machineset.sh --dra` (it skips ClusterPolicy auto-create). The GPU Operator channel must be `v26.7`.

#### Hardware-profile / `nvidia.com/gpu` workloads won't schedule on the DRA node (expected)

**Symptom:** Workloads requesting `nvidia.com/gpu` (e.g. via a HardwareProfile) stay `Pending` on the DRA node.

**Cause:** `nvidia.com/gpu` requests never schedule on a DRA node on OCP 4.21/4.22 (DRAExtendedResource unavailable, TRK-108). The node also carries the taint `rhoai-toolkit.io/gpu-stack=dra`. Consuming claims from RHOAI 3.5 workloads is undocumented (TRK-019).

**Fix:** None; expected. Use ResourceClaims (the demo's `--with-model` does this on RHOAI 3.5+).

---

## Coding Demos (`demo/devspaces-claude-demo`, `demo/codeserver-opencode-workbench`)

Both demos were tested offline only; live tests are pending. Shared pieces: `demo/lib/coding-agents/`.

### 401 from the model route

**Cause:** The user's token is invalid or expired, the per-user Role/RoleBinding is missing, or the ServiceAccount has no `get` on the InferenceService.

**Fix:** Re-run `deploy.sh --users <user>`; `--rotate-tokens` recreates the tokens. Check `deploy.sh --status`.

### 404 on `/v1/messages`

**Cause:** The vLLM runtime is too old to serve the Anthropic Messages API (Red Hat vLLM 0.24 on RHOAI 3.5.4 was verified to serve it).

**Fix:** Use a newer serving runtime.

### 400 "context too long"

**Cause:** `RHOAI_MODEL_CONTEXT` is larger than the model's `--max-model-len`.

**Fix:** Set `RHOAI_MODEL_CONTEXT` <= `--max-model-len` (`deploy.sh --max-model-len N`).

### Tool-call XML or `<think>` text appears in replies

**Cause:** Wrong tool-call or reasoning parser for the Qwen family.

**Fix:** Qwen3: `hermes` + `qwen3`; Qwen3.5/3.6/3.8: `qwen3_coder` + `qwen3`; Qwen3-Coder: `qwen3_coder`. Override with `--tool-call-parser` / `--reasoning-parser`.

### TLS "unable to get local issuer certificate"

**Cause:** Node (Claude Code / opencode) does not trust the certificate chain of the model route.

**Fix:** Point `NODE_EXTRA_CA_CERTS` at a CA bundle that exists in the container. Dev Spaces demo: the automount Secret sets `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem` by default (override with `DEVSPACES_CA_PATH=... ./demo/devspaces-claude-demo/deploy.sh`). It is only set when the ingress certificate is not publicly trusted; on the 2026-12-03 live test the certificate was public, so no CA was needed and this path stayed untested. Workbench image: `/etc/pki/tls/custom-certs/ca-bundle.crt` (mounted by RHOAI). The wrapper unsets the variable if the file is missing; never set `NODE_TLS_REJECT_UNAUTHORIZED=0`.

### opencode returns 403

**Cause:** The model URL is missing `/v1`.

**Fix:** Use a URL ending in `/v1`.

### Workspaces restart after `--rotate-tokens`

**Cause:** Expected: new tokens are copied into each user's automount Secret.

**Fix:** None.

Live-tested 2026-12-03 on OCP 4.22.22 / RHOAI 3.5.4 / Dev Spaces 3.31. Entries below come from that run.

### Dev Spaces operator wait times out — unapproved shared InstallPlan (TRK-026)

**Cause:** The toolkit pins `servicemeshoperator3` to Manual install-plan approval in `openshift-operators`. OLM shares InstallPlans per namespace, so the Dev Spaces InstallPlan also needs manual approval. It bundled DevWorkspace 1.1.1 and a pending Service Mesh 3.5.0 to 3.5.1 upgrade.

**Fix:** `install_devspaces_operator` (`lib/functions/operators.sh`) detects an unapproved plan, prints the bundled CSVs and stops. Review the bundled CSV list first, then approve:

```bash
oc get installplan -n openshift-operators
oc patch installplan <name> -n openshift-operators --type merge -p '{"spec":{"approved":true}}'
```

Or re-run with `DEVSPACES_APPROVE_INSTALLPLAN=true`.

### New InferenceService pod stays Pending after a change, old pod keeps serving the old config (single GPU) (TRK-027)

**Cause:** KServe RawDeployment defaults to `RollingUpdate`. With no spare GPU, any ISVC change leaves a Pending surge pod while the old pod keeps serving. The coding-demo model already sets `deploymentStrategy: Recreate`.

**Fix:** For other ISVCs:

```bash
oc patch isvc <name> -n <ns> --type merge -p '{"spec":{"predictor":{"deploymentStrategy":{"type":"Recreate"}}}}'
```

### Claude Code answers contain raw `<think>` text after tool results (TRK-028)

**Cause:** Qwen3 on Red Hat vLLM emitted `<think>` text in the answer after tool results, even with `--reasoning-parser=qwen3`.

**Fix:** The demo now defaults the model to `--default-chat-template-kwargs={"enable_thinking": false}`. Pass `--enable-thinking` to `demo/devspaces-claude-demo/deploy.sh` to keep thinking on.

### Old token still works right after `--rotate-tokens`

**Cause:** `--rotate-tokens` recreates the per-user ServiceAccount (recreating only the legacy token Secret yields an identical token). The model's auth proxy caches results, so the old token keeps working for about 1-2 minutes.

**Fix:** Wait 1-2 minutes. Restart running workspaces to pick up the new token.

### No Route for the coding model (workspaces fall back to the internal URL)

**Cause:** `networking.kserve.io/visibility: exposed` was set as an annotation. It must be a label on the InferenceService; an annotation creates no Route.

**Fix:** Set it as a label: `oc label isvc <name> -n <ns> networking.kserve.io/visibility=exposed`.

### opencode via MaaS returns 429 immediately

**Cause:** The default `qwen3-8b-free` tier allows 100 tokens/min and opencode's first prompt is large.

**Fix:** Use a premium-tier subscription key. The toolkit's MaaS qwen3-8b has no reasoning parser, so `<think>` text appears in opencode output (TRK-028).

### OpenRouter external model returns 404 HTML through MaaS

**Cause:** The provider path is `/v1/chat/completions`. OpenRouter serves `/api/v1/chat/completions`, so a cluster configured with the former fails even with a valid key.

**Fix:** Use `--path /api/v1/chat/completions` (the `openrouter` preset value; verified through MaaS).

---

## n8n Demo

### n8n CrashLoop — "Mismatching encryption keys"

**Symptom:** n8n CrashLoop with `Mismatching encryption keys`.

**Cause:** Older `n8n-demo/deploy.sh` generated a new key per run.

**Fix:** Put the key from `/home/node/.n8n/config` on the PVC (read via `oc debug deploy/n8n -n n8n -- cat /home/node/.n8n/config`) into secret `n8n-secret` key `N8N_ENCRYPTION_KEY` and restart; current `deploy.sh` reuses the existing key.

---

## macOS Compatibility

### grep -P / awk Errors in Model Deployment

**Errors:** `grep: invalid option -- P` or `awk: syntax error at source line 1`

**Status:** Fixed in current scripts. The codebase now uses `lib/utils/os-compat.sh` for cross-platform support (portable `grep`, `sed`, `awk`, `base64` wrappers).

If you see these errors, you may be running an old version of the scripts.

### PyYAML missing: lightspeed / autorag / model catalog

**Error:** `ModuleNotFoundError: No module named 'yaml'` (Homebrew `python3` ships without PyYAML), or a silently skipped config patch in older checkouts.

**Cause (fixed 2026-12-07):** `lightspeed-demo/deploy.sh`, autorag's `_patch_ogx_config_remove_offline_models` and `model-catalog.sh` remove needed PyYAML on the workstation and did not check for it.

**Fix (already applied):**
- `demo/lightspeed-demo/deploy.sh` no longer needs PyYAML; it uses `envsubst | oc create --dry-run=client -o json | jq 'del(.spec.mcpServers,.spec.featureGates)' | oc apply`. `jq` is now checked in the prerequisites.
- `demo/autorag-demo/deploy.sh` fails fast in Step 0 if neither PyYAML nor mikefarah `yq` v4 is available, falls back to `yq`, and shows the interpreter error instead of hiding it.
- `lib/functions/model-catalog.sh` remove uses the same python/yq fallback (model name passed via env, patch body built with `jq`).
- Helpers in `lib/utils/os-compat.sh`: `find_python_yaml` tries `$TOOLKIT_PYTHON`, then `python3`, `/usr/bin/python3`, `/usr/libexec/platform-python` (override the list with `TOOLKIT_PYTHON_CANDIDATES`); `have_yq_v4` accepts mikefarah yq v4 only; `require_yaml_tool`.

**Remedy** (pick one):
```bash
python3 -m pip install --user pyyaml
# or a venv
python3 -m venv ~/.venvs/toolkit && ~/.venvs/toolkit/bin/pip install pyyaml
export TOOLKIT_PYTHON=~/.venvs/toolkit/bin/python
# or
brew install yq
```

---

## Cleanup

### Quick Cleanup
```bash
./cleanup-failed-install.sh
```

### Manual Cleanup
```bash
./openshift-install destroy cluster --dir=openshift-cluster-install
rm -rf openshift-cluster-install
```

---

## Verification Commands

```bash
# Cluster health
oc get nodes
oc get clusteroperators
oc get clusterversion

# RHOAI status
oc get datasciencecluster
oc get csv -A | grep -E "nfd|gpu|kueue|lws|rhcl|rhods"

# GPU nodes
oc get nodes -l nvidia.com/gpu.present=true

# Hardware profiles
oc get hardwareprofiles -n $(oc project -q)

# MaaS (3.3+)
oc get gateway -n openshift-ingress
oc get authpolicy -n openshift-ingress
oc get tokenratelimitpolicy -n openshift-ingress

# MaaS diagnostics and E2E verification (see scripts/ for all MaaS tooling)
./scripts/diagnose-maas.sh --fix     # BU guide's 10 post-upgrade issues, with safe auto-fixes
./scripts/verify-maas.sh             # 6-phase E2E: infra health, deploy, API, auth, rate limit, cleanup
./scripts/check-maas-security.sh     # audits models exposed via MaaS gateway with no AuthPolicy/Subscription
./scripts/cleanup-maas.sh --dry-run  # preview full MaaS teardown (reverse-order phases)
```
