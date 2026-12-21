#!/bin/bash
################################################################################
# run-tests.sh -- offline tests for toolkit-ops checks (fake oc + fake curl + fixture cluster)
# Usage: .claude/skills/toolkit-ops/tests/run-tests.sh
################################################################################
set -u
T="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
C="$T/../checks"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/toolkit-ops-test.XXXXXX")"
python3 -I "$T/make-fixture.py" "$WORK/fixture.json" >/dev/null

mkdir -p "$WORK/bin"
printf '#!/bin/bash\nexec python3 -I "%s" "$@"\n' "$T/mock-oc.py" > "$WORK/bin/oc"
# fake curl: hosts containing ".ok.test" or rh-ai answer 200, maas answers 401, everything else fails
cat > "$WORK/bin/curl" <<'EOF'
#!/bin/bash
url="${@: -1}"
for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; esac; done
# functional probes (check-demos.sh "probe" rows) read response bodies
case "$url" in
  *open-webui.ok.test/api/v1/auths/signin) echo '{"token":"t"}'; exit 0 ;;
  *open-webui.ok.test/api/models) echo '{"data":[{"id":"qwen3-8b"},{"id":"arena-model"}]}'; exit 0 ;;
  *nemo*.ok.test/v1/guardrail/checks)  # auth proxy: 401 without an Authorization header
    if ! printf '%s\n' "$@" | grep -q '^Authorization'; then echo -n 401; exit 0; fi
    echo '{"status":"blocked"}'; exit 0 ;;
  *lemonade.ok.test/api/chat) printf 'data: {"type": "error", "message": "Backend error (401)"}\n\n'; exit 0 ;;
esac
case "$url" in
  *.ok.test*|*rh-ai.*) echo -n 200 ;;
  *maas.*) echo -n 401 ;;
  *) echo -n 000; exit 7 ;;
esac
EOF
chmod +x "$WORK/bin/oc" "$WORK/bin/curl"
export PATH="$WORK/bin:$PATH" MOCK_OC_FIXTURE="$WORK/fixture.json" MOCK_OC_LOG="$WORK/oc.log"

pass=0; fail=0
expect() {  # results-file area id status
    if awk -F'\t' -v a="$2" -v i="$3" -v s="$4" '$1==a && $2==i && $3==s {f=1} END{exit !f}' "$1"; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "  FAIL: expected $2/$3 = $4; got: $(awk -F'\t' -v a="$2" -v i="$3" '$1==a && $2==i {print $3": "$4}' "$1" | head -1)"
    fi
}
run() {  # name script args...
    local name="$1"; shift
    export TOOLKIT_OPS_RESULTS="$WORK/$name.tsv"; : > "$TOOLKIT_OPS_RESULTS"
    bash "$C/$@" --quiet > "$WORK/$name.out" 2>&1
    echo "$name: exit=$? ($(wc -l < "$TOOLKIT_OPS_RESULTS" | tr -d ' ') results)"
}

run infra check-infra.sh
expect "$WORK/infra.tsv" infra cluster-admin PASS
expect "$WORK/infra.tsv" infra ocp-version PASS
expect "$WORK/infra.tsv" infra capacity PASS
expect "$WORK/infra.tsv" infra gpu-allocatable PASS
expect "$WORK/infra.tsv" infra gpu-taint PASS
expect "$WORK/infra.tsv" infra gpu-dra PASS
expect "$WORK/infra.tsv" infra default-storageclass PASS
expect "$WORK/infra.tsv" infra gpu-dcgm-metrics PASS
expect "$WORK/infra.tsv" infra ocp-mcp-lco INFO
expect "$WORK/infra.tsv" infra user-workload-monitoring PASS

expect "$WORK/infra.tsv" infra nodes-ready FAIL
expect "$WORK/infra.tsv" infra gpu-contention WARN
expect "$WORK/infra.tsv" infra stale-pods WARN
grep -q 'GPUs held by: financial-loan-demo/model-training-0' "$WORK/infra.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: GPU holder not named"; }
grep -q 'cloud instances are STOPPED: gpu-1' "$WORK/infra.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: stopped-instance cause not named"; }

# dcgm-exporter 4.9 metric rename (RHAI-139289): GPU Operator 26.7.3 default exporter 4.9.0 + RHOAI 3.5.2
python3 -I - "$WORK/fixture.json" "$WORK/fixture-dcgm.json" "$WORK/fixture-dcgm-pinned.json" "$WORK/fixture-dcgm-pinned-new.json" "$WORK/fixture-dcgm-36.json" <<'PY'
import copy, json, sys
base = json.load(open(sys.argv[1]))
NEW = "nvcr.io/nvidia/k8s/dcgm-exporter:4.7.0-4.9.0-distroless@sha256:abc"
PIN = "nvcr.io/nvidia/k8s/dcgm-exporter:4.6.1-4.8.4-distroless"
def mk(csv_ver, ds_img, pinned=False, rhoai=None):
    f = copy.deepcopy(base)
    for r in f["resources"]:
        if r["kind"] == "ClusterServiceVersion" and r["metadata"]["name"].startswith("gpu-operator-certified"):
            r["metadata"]["name"] = "gpu-operator-certified.v" + csv_ver
            r["spec"]["version"] = csv_ver
            r["spec"]["relatedImages"] = [{"name": "dcgm-exporter-image", "image": NEW}]
        if rhoai and r["kind"] == "ClusterServiceVersion" and r["metadata"]["name"].startswith("rhods-operator"):
            r["metadata"]["name"] = "rhods-operator.v" + rhoai
            r["spec"]["version"] = rhoai
    cp = {"kind": "ClusterPolicy", "metadata": {"name": "gpu-cluster-policy"}, "spec": {}}
    if pinned:
        cp["metadata"]["annotations"] = {"rhoai-toolkit.io/dcgm-exporter-pin": "RHAI-139289"}
        cp["spec"]["dcgmExporter"] = {"repository": "nvcr.io/nvidia/k8s", "image": "dcgm-exporter", "version": "4.6.1-4.8.4-distroless"}
    f["resources"].append(cp)
    f["resources"].append({"kind": "DaemonSet", "metadata": {"name": "nvidia-dcgm-exporter", "namespace": "nvidia-gpu-operator"},
                           "spec": {"template": {"spec": {"containers": [{"name": "dcgm-exporter", "image": ds_img}]}}}})
    return f
json.dump(mk("26.7.3", NEW), open(sys.argv[2], "w"))
json.dump(mk("26.7.3", PIN, pinned=True), open(sys.argv[3], "w"))
json.dump(mk("26.10.0", PIN, pinned=True), open(sys.argv[4], "w"))
json.dump(mk("26.7.3", NEW, rhoai="3.6.0"), open(sys.argv[5], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-dcgm.json" run infra-dcgm check-infra.sh
expect "$WORK/infra-dcgm.tsv" infra gpu-dcgm-metrics WARN
grep -q 'fix-dcgm-exporter-metrics.sh' "$WORK/infra-dcgm.tsv" && grep -q 'RHAI-139289' "$WORK/infra-dcgm.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: dcgm WARN lacks fix script / RHAI-139289"; }
MOCK_OC_FIXTURE="$WORK/fixture-dcgm-pinned.json" run infra-dcgm-pinned check-infra.sh
expect "$WORK/infra-dcgm-pinned.tsv" infra gpu-dcgm-metrics PASS
grep -q 'dcgm-exporter pinned' "$WORK/infra-dcgm-pinned.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: dcgm pinned PASS message missing"; }
MOCK_OC_FIXTURE="$WORK/fixture-dcgm-pinned-new.json" run infra-dcgm-pinned-new check-infra.sh
expect "$WORK/infra-dcgm-pinned-new.tsv" infra gpu-dcgm-metrics WARN
grep -q 're-validate' "$WORK/infra-dcgm-pinned-new.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: dcgm re-validate WARN missing"; }
MOCK_OC_FIXTURE="$WORK/fixture-dcgm-36.json" run infra-dcgm-36 check-infra.sh
# RHAI-139289 is NOT fixed in 3.6.0 (DCGM_FIXED_IN unset): still WARN on 3.6
expect "$WORK/infra-dcgm-36.tsv" infra gpu-dcgm-metrics WARN

run platform check-platform.sh
expect "$WORK/platform.tsv" operators rhods-operator PASS
expect "$WORK/platform.tsv" operators rhcl-version PASS
expect "$WORK/platform.tsv" operators jobset-operator SKIP
expect "$WORK/platform.tsv" platform dsc-phase PASS

# Stale OGX module status: DSC says "modules are degraded: ogx" but the listed OGXServer is Ready
python3 -I - "$WORK/fixture.json" "$WORK/fixture-ogx-stale.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
for r in f["resources"]:
    if r["kind"] == "DataScienceCluster":
        r["status"]["phase"] = "Not Ready"
        for c in r["status"]["conditions"]:
            if c["type"] == "Ready":
                c.update(status="False", reason="Degraded", message="Some modules are degraded: ogx")
f["resources"] += [
    {"kind": "OGX", "metadata": {"name": "default-ogx"}, "status": {"conditions": [
        {"type": "Degraded", "status": "True", "reason": "UnhealthyOGXServers",
         "message": "Unhealthy OGXServer instances: autorag-demo/autorag-ogx"}]}},
    {"kind": "OGXServer", "metadata": {"name": "autorag-ogx", "namespace": "autorag-demo"}, "status": {"phase": "Ready"}},
]
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-ogx-stale.json" run platform-ogx-stale check-platform.sh
expect "$WORK/platform-ogx-stale.tsv" platform dsc-phase FAIL
grep -q 'stale: every OGXServer the module lists is Ready' "$WORK/platform-ogx-stale.tsv" && grep -q 'opendatahub-ogx-operator' "$WORK/platform-ogx-stale.tsv" \
    && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: stale OGX module status not detected"; }
expect "$WORK/platform.tsv" dsc ogx FAIL
expect "$WORK/platform.tsv" dsc dashboard PASS
expect "$WORK/platform.tsv" dsc kueue INFO
expect "$WORK/platform.tsv" dsc mcplifecycleoperator-ocp FAIL
expect "$WORK/platform.tsv" dashboard flag-agentsCatalog WARN
expect "$WORK/platform.tsv" dashboard flags PASS
expect "$WORK/platform.tsv" hwprofile gpu-tolerations FAIL
expect "$WORK/platform.tsv" storage s3-backend PASS
expect "$WORK/platform.tsv" hwprofile kueue-namespaces INFO
expect "$WORK/platform.tsv" pods redhat-ods-applications PASS
expect "$WORK/platform.tsv" pods redhat-ods-applications-restarts WARN
expect "$WORK/platform.tsv" gateway gateways PASS

run maas check-maas.sh --no-diagnose
expect "$WORK/maas.tsv" maas enabled PASS
expect "$WORK/maas.tsv" maas AIGatewayReady PASS
expect "$WORK/maas.tsv" maas maas-api PASS
expect "$WORK/maas.tsv" maas kuadrant PASS
expect "$WORK/maas.tsv" maas authorino-tls PASS
expect "$WORK/maas.tsv" maas db-config PASS
expect "$WORK/maas.tsv" maas tenant PASS
expect "$WORK/maas.tsv" maas gateway PASS
expect "$WORK/maas.tsv" maas models PASS

# Variant: the MaaS model is stopped on purpose -> its not-Ready MaaSModelRef is WARN, not FAIL
python3 -I - "$WORK/fixture.json" "$WORK/fixture-stopped.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
for r in f["resources"]:
    if r["metadata"].get("name") == "simulator" and r["kind"] in ("MaaSModelRef", "LLMInferenceService"):
        r["status"]["conditions"] = [{"type": "Ready", "status": "False", "reason": "Stopped"}]
        r.setdefault("spec", {})
        if r["kind"] == "MaaSModelRef":
            r["spec"]["modelRef"] = {"kind": "LLMInferenceService", "name": "simulator"}
        else:
            r["metadata"].setdefault("annotations", {})["serving.kserve.io/stop"] = "true"
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-stopped.json" run maas-stopped check-maas.sh --no-diagnose
expect "$WORK/maas-stopped.tsv" maas models WARN

# Variant: a not-Ready MaaSModelRef backed by an ExternalModel -> FAIL with the ExternalProvider/secret-label hint
python3 -I - "$WORK/fixture.json" "$WORK/fixture-external.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
for r in f["resources"]:
    if r["metadata"].get("name") == "simulator" and r["kind"] == "MaaSModelRef":
        r["status"]["conditions"] = [{"type": "Ready", "status": "False", "reason": "ExternalProviderNotReady"}]
        r.setdefault("spec", {})["modelRef"] = {"kind": "ExternalModel", "name": "simulator"}
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-external.json" run maas-external check-maas.sh --no-diagnose
expect "$WORK/maas-external.tsv" maas models FAIL
grep -q 'provider secret label (ipp-managed' "$WORK/maas-external.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: ExternalModel hint missing"; }

run serving check-serving.sh --probe
expect "$WORK/serving.tsv" serving "llmisvc:maas-models/simulator" PASS
expect "$WORK/serving.tsv" serving "llmisvc:maas-models/simulator-probe" PASS
expect "$WORK/serving.tsv" serving "llmisvc:maas-models/simulator-hwprofile" INFO
expect "$WORK/serving.tsv" serving "llmisvc:maas-models/hwp-partial-hwprofile" WARN
expect "$WORK/serving.tsv" serving "isvc:maas-models/bge-m3" INFO
expect "$WORK/serving.tsv" serving "vllm-image:maas-models/vllm-ok-predictor-0" PASS
expect "$WORK/serving.tsv" serving "vllm-image:maas-models/vllm-drift-predictor-0" WARN

run demos check-demos.sh
expect "$WORK/demos.tsv" demo:open-webui-demo deploy:open-webui PASS
expect "$WORK/demos.tsv" demo:open-webui-demo route:open-webui PASS
expect "$WORK/demos.tsv" demo:open-webui-demo probe:open-webui:openwebui PASS
expect "$WORK/demos.tsv" demo:nemo-guardrails-demo probe:nemo-quickstart:nemo PASS
expect "$WORK/demos.tsv" demo:nemo-guardrails-demo probe:nemo-quickstart:nemo-auth PASS
expect "$WORK/demos.tsv" demo:nemo-guardrails-eval probe:nemo-eval:nemo-auth PASS
expect "$WORK/demos.tsv" demo:lemonade-stand-demo probe:lemonade-stand:lemonade-chat FAIL
grep -q 'chat error: Backend error (401)' "$WORK/demos.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: lemonade 401 not reported"; }
expect "$WORK/demos.tsv" demo:n8n-demo deployed SKIP
grep -q 'pipelines-definition .status.conditions\[?(@.type=="Ready")\].status=False (want True)' "$WORK/demos.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: DSPA jsonpath condition not parsed"; }
expect "$WORK/demos.tsv" demo:maas-ratelimit-demo notebook:rate-limit-testing PASS

# External demos: registration ConfigMap rows + TOOLKIT_OPS_EXTRA_SPECS dirs
expect "$WORK/demos.tsv" demo:extdemo deploy:extdemo-app PASS
mkdir -p "$WORK/extra"
printf '# extra specs\nextra-demo | extdemo | exists | deploy/extdemo-app |\nopen-webui-demo | open-webui | exists | deploy/open-webui |\n' > "$WORK/extra/demo-specs.conf"
TOOLKIT_OPS_EXTRA_SPECS="$WORK/extra:$WORK/nonexistent" run demos-extra check-demos.sh
expect "$WORK/demos-extra.tsv" demo:extra-demo exists:deploy/extdemo-app PASS
expect "$WORK/demos-extra.tsv" demo:open-webui-demo exists:deploy/open-webui PASS
expect "$WORK/demos-extra.tsv" demo:extdemo deploy:extdemo-app PASS
if awk -F'\t' '$1=="demo:open-webui-demo" && $2 ~ /^(route|probe):/' "$WORK/demos-extra.tsv" | grep -q .; then
    fail=$((fail+1)); echo "  FAIL: extra spec did not replace the base rows of open-webui-demo"; else pass=$((pass+1)); fi
if [ "$(bash "$C/check-demos.sh" --list | grep -c '^extdemo$')" = "1" ] && ! MOCK_OC_UNREACHABLE=1 bash "$C/check-demos.sh" --list | grep -q '^extdemo$' \
   && MOCK_OC_UNREACHABLE=1 bash "$C/check-demos.sh" --list | grep -q '^open-webui-demo$'; then
    pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: check-demos.sh --list (registration present online, base list offline)"; fi

run demos-explicit check-demos.sh --demo n8n-demo
expect "$WORK/demos-explicit.tsv" demo:n8n-demo deploy:n8n FAIL

# "optional" rows: lightspeed deployed without the custom MCP server (no 0-test namespace) -> WARN, not FAIL
python3 -I - "$WORK/fixture.json" "$WORK/fixture-lightspeed.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
f["resources"] += [
    {"kind": "Namespace", "metadata": {"name": "lightspeed-demo", "labels": {}}},
    {"kind": "OLSConfig", "metadata": {"name": "cluster"}, "status": {"overallStatus": "Ready"}},
    {"kind": "Deployment", "metadata": {"name": "customer-portal", "namespace": "lightspeed-demo"},
     "spec": {"replicas": 1}, "status": {"readyReplicas": 1}},
]
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-lightspeed.json" run demos-optional check-demos.sh --demo lightspeed-demo
expect "$WORK/demos-optional.tsv" demo:lightspeed-demo field:olsconfig/cluster PASS
expect "$WORK/demos-optional.tsv" demo:lightspeed-demo deploy:oc-mcp-server WARN

run notebooks check-notebooks.sh --demo maas-ratelimit-demo
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo wb:rate-limit-testing PASS
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo wb:rate-limit-testing-image WARN
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo wb:rate-limit-testing-env-drift FAIL
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo maas-ratelimit-test-env FAIL
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo url:MAAS_ENDPOINT PASS
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo maas-ratelimit-test-exec INFO
expect "$WORK/notebooks.tsv" nb:maas-ratelimit-demo maas-traffic-generator-exec INFO

# External demo workbenches: pod HEAD must equal the registered pinned commit
run notebooks-ext check-notebooks.sh --demo extdemo
expect "$WORK/notebooks-ext.tsv" nb:extdemo wb:extwb-repo PASS
expect "$WORK/notebooks-ext.tsv" nb:extdemo wb:extwb-repo-pin PASS
expect "$WORK/notebooks-ext.tsv" nb:extdemo wb:extwb-bad-repo-pin FAIL
expect "$WORK/notebooks-ext.tsv" nb:extdemo ok-env PASS
grep -qE 'pod at [0-9a-f]{12}, pinned [0-9a-f]{12}' "$WORK/notebooks-ext.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: repo-pin FAIL message missing pod/pinned commits"; }

# financial-loan workbench: Model Registry over HTTPS 8443 with ServiceAccount token (RHOAI 3.5)
python3 -I - "$WORK/fixture.json" "$WORK/fixture-fl.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
ready = {"type": "Ready", "status": "True", "reason": "PodReady", "message": ""}
for r in f["resources"]:
    if r["kind"] == "Pod" and r["metadata"]["name"] == "model-training-0":
        r["status"]["conditions"] = [ready]
f["resources"] += [
    {"kind": "Namespace", "metadata": {"name": "financial-loan-demo", "labels": {"opendatahub.io/dashboard": "true"}}},
    {"kind": "Notebook", "metadata": {"name": "model-training", "namespace": "financial-loan-demo"},
     "spec": {"template": {"spec": {"containers": [{"image": "x/pytorch:2025.2"}]}}}},
    {"kind": "ConfigMap", "metadata": {"name": "notebook-env", "namespace": "financial-loan-demo"},
     "data": {"S3_ENDPOINT": "http://s3.test:8333", "AWS_ACCESS_KEY_ID": "ak", "AWS_SECRET_ACCESS_KEY": "sk",
              "S3_BUCKET_DATA": "datasets", "S3_BUCKET_MODELS": "models",
              "MODEL_REGISTRY_URL": "https://model-registry.rhoai-model-registries.svc:8443"}},
]
f["exec"]["financial-loan-demo/model-training-0"] = {
    "env": "S3_ENDPOINT=http://s3.test:8333\nAWS_ACCESS_KEY_ID=ak\nAWS_SECRET_ACCESS_KEY=sk\nS3_BUCKET_DATA=datasets\nS3_BUCKET_MODELS=models\nMODEL_REGISTRY_URL=https://model-registry.rhoai-model-registries.svc:8443",
    "git": "4de6f4a 2026-10-20", "missing_modules": [], "missing_files": [], "url_code": "401", "auth_url_code": "200"}
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-fl.json" run notebooks-fl check-notebooks.sh --demo financial-loan-demo
expect "$WORK/notebooks-fl.tsv" nb:financial-loan-demo url:MODEL_REGISTRY_URL PASS
expect "$WORK/notebooks-fl.tsv" nb:financial-loan-demo registry-auth PASS
MOCK_AUTH_CODE=403 MOCK_OC_FIXTURE="$WORK/fixture-fl.json" run notebooks-fl-403 check-notebooks.sh --demo financial-loan-demo
expect "$WORK/notebooks-fl-403.tsv" nb:financial-loan-demo registry-auth FAIL

# pipeline-demo workbench: same registry auth path (RHOAI 3.5), MODEL_REGISTRY_URL via notebook-env
python3 -I - "$WORK/fixture.json" "$WORK/fixture-pd.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
ready = {"type": "Ready", "status": "True", "reason": "PodReady", "message": ""}
f["resources"] += [
    {"kind": "Namespace", "metadata": {"name": "pipeline-demo", "labels": {"opendatahub.io/dashboard": "true"}}},
    {"kind": "Notebook", "metadata": {"name": "ai-pipelines", "namespace": "pipeline-demo"},
     "spec": {"template": {"spec": {"containers": [{"image": "x/pytorch:2025.2"}]}}}},
    {"kind": "Pod", "metadata": {"name": "ai-pipelines-0", "namespace": "pipeline-demo",
                                 "labels": {"notebook-name": "ai-pipelines"}},
     "status": {"phase": "Running", "conditions": [ready]}},
    {"kind": "ConfigMap", "metadata": {"name": "notebook-env", "namespace": "pipeline-demo"},
     "data": {"S3_ENDPOINT": "http://s3.test:8333", "ARTIFACTS_BUCKET": "artifacts",
              "MODEL_REGISTRY_URL": "https://model-registry-https.apps.test"}},
]
f["exec"]["pipeline-demo/ai-pipelines-0"] = {
    "env": "S3_ENDPOINT=http://s3.test:8333\nARTIFACTS_BUCKET=artifacts\nMODEL_REGISTRY_URL=https://model-registry-https.apps.test",
    "git": "4de6f4a 2026-10-20", "missing_modules": [], "missing_files": [], "url_code": "401", "auth_url_code": "200"}
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-pd.json" run notebooks-pd check-notebooks.sh --demo pipeline-demo
expect "$WORK/notebooks-pd.tsv" nb:pipeline-demo registry-auth PASS
MOCK_AUTH_CODE=403 MOCK_OC_FIXTURE="$WORK/fixture-pd.json" run notebooks-pd-403 check-notebooks.sh --demo pipeline-demo
expect "$WORK/notebooks-pd-403.tsv" nb:pipeline-demo registry-auth FAIL

run notebooks-exec check-notebooks.sh --demo feast-demo,maas-ratelimit-demo --execute
expect "$WORK/notebooks-exec.tsv" nb:feast-demo feast-online-retrieval-exec PASS
expect "$WORK/notebooks-exec.tsv" nb:feast-demo wb:feature-store-env-drift PASS
expect "$WORK/notebooks-exec.tsv" nb:maas-ratelimit-demo maas-ratelimit-test-exec INFO
# --allow-errors exits 0 even when a cell raised: error cells must fail the run
run notebooks-ext-exec check-notebooks.sh --demo extdemo --execute
expect "$WORK/notebooks-ext-exec.tsv" nb:extdemo ok-exec PASS
expect "$WORK/notebooks-ext-exec.tsv" nb:extdemo bad-exec FAIL
awk -F'\t' '$2=="bad-exec" && $4 ~ /2 cell\(s\) raised errors \(output \/tmp\/toolkit-ops\/bad\.out\.ipynb/' "$WORK/notebooks-ext-exec.tsv" | grep -q . \
    && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: error-cell message missing count/output path"; }
run demos-feast check-demos.sh --demo feast-demo
expect "$WORK/demos-feast.tsv" demo:feast-demo "field:featurestore/banking" PASS
expect "$WORK/demos-feast.tsv" demo:feast-demo "field:namespace/feast-demo" PASS
expect "$WORK/demos-feast.tsv" demo:feast-demo "feastperms:banking" PASS
# Feast pod restarted (emptyDir): upstream permissions.py back / online store empty
MOCK_FEAST_PERMS="perms=upstream rows=0" run demos-feast-reset check-demos.sh --demo feast-demo
expect "$WORK/demos-feast-reset.tsv" demo:feast-demo "feastperms:banking" FAIL
MOCK_FEAST_PERMS="perms=toolkit rows=0" run demos-feast-empty check-demos.sh --demo feast-demo
expect "$WORK/demos-feast-empty.tsv" demo:feast-demo "feastperms:banking" FAIL

run json check-infra.sh --json
jq -e '.totals.PASS > 0 and (.results | length) > 5' "$WORK/json.out" >/dev/null && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: --json output not valid"; }

# --- RHOAI 3.6.0 fixture (make-fixture.py --version 3.6) -----------------------------------------
python3 -I "$T/make-fixture.py" "$WORK/fixture-36.json" --version 3.6 >/dev/null
python3 -I - "$WORK/fixture-36.json" "$WORK/fixture-36-missingdep.json" "$WORK/fixture-36-extmodels.json" "$WORK/fixture-36-old-rhcl.json" <<'PY'
import copy, json, sys
base = json.load(open(sys.argv[1]))
def variant(path, fn):
    f = copy.deepcopy(base)
    fn(f["resources"])
    json.dump(f, open(path, "w"))
def missingdep(rs):
    for r in rs:
        if r["kind"] == "Kuadrant":
            r["status"]["conditions"] = [{"type": "Ready", "status": "False", "reason": "MissingDependency", "message": "x"}]
def extmodels(rs):
    for r in rs:
        if r["kind"] == "OdhDashboardConfig":
            r["spec"]["dashboardConfig"]["externalModels"] = True
            r["spec"]["dashboardConfig"]["connectionTest"] = False
def oldrhcl(rs):
    for r in rs:
        if r["kind"] == "ClusterServiceVersion" and r["metadata"]["name"].startswith("rhcl-operator"):
            r["metadata"]["name"] = "rhcl-operator.v1.4.2"; r["spec"]["version"] = "1.4.2"
        if r["kind"] == "Subscription" and r["metadata"]["name"] == "rhcl-operator":
            r["status"]["installedCSV"] = "rhcl-operator.v1.4.2"
variant(sys.argv[2], missingdep); variant(sys.argv[3], extmodels); variant(sys.argv[4], oldrhcl)
PY
MOCK_OC_FIXTURE="$WORK/fixture-36.json" run platform-36 check-platform.sh
expect "$WORK/platform-36.tsv" platform rhoai-lifecycle PASS
expect "$WORK/platform-36.tsv" platform dsc-phase PASS
expect "$WORK/platform-36.tsv" operators rhcl-version-36 PASS
expect "$WORK/platform-36.tsv" dsc dashboard PASS
expect "$WORK/platform-36.tsv" dsc data PASS
expect "$WORK/platform-36.tsv" dsc aiHub PASS
expect "$WORK/platform-36.tsv" dsc ogx FAIL
expect "$WORK/platform-36.tsv" dashboard flags PASS
expect "$WORK/platform-36.tsv" dashboard flag-agentsCatalog WARN
grep -q 'datasciencecluster-v3-36.yaml' "$WORK/platform-36.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: 3.6 DSC drift not compared to datasciencecluster-v3-36.yaml"; }
if awk -F'\t' '$1=="dsc" && $3=="WARN" && $4 ~ /but toolkit manifest/ && $2 != "mcplifecycleoperator"' "$WORK/platform-36.tsv" | grep -q .; then
    fail=$((fail+1)); echo "  FAIL: unexpected 3.6 DSC drift: $(awk -F'\t' '$1=="dsc" && $3=="WARN"' "$WORK/platform-36.tsv")"; else pass=$((pass+1)); fi
MOCK_OC_FIXTURE="$WORK/fixture-36-extmodels.json" run platform-36-ext check-platform.sh
expect "$WORK/platform-36-ext.tsv" dashboard flag-externalModels FAIL
expect "$WORK/platform-36-ext.tsv" dashboard flag-connectionTest FAIL
MOCK_OC_FIXTURE="$WORK/fixture-36-old-rhcl.json" run platform-36-rhcl check-platform.sh
expect "$WORK/platform-36-rhcl.tsv" operators rhcl-version-36 WARN
MOCK_OC_FIXTURE="$WORK/fixture-36.json" run maas-36 check-maas.sh --no-diagnose
expect "$WORK/maas-36.tsv" maas enabled PASS
expect "$WORK/maas-36.tsv" maas kuadrant PASS
expect "$WORK/maas-36.tsv" maas payload-processing INFO
MOCK_OC_FIXTURE="$WORK/fixture-36-missingdep.json" run maas-36-missingdep check-maas.sh --no-diagnose
expect "$WORK/maas-36-missingdep.tsv" maas kuadrant FAIL
grep -q 'app=kuadrant,control-plane=controller-manager' "$WORK/maas-36-missingdep.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: MissingDependency hint lacks the app=kuadrant selector"; }
MOCK_OC_FIXTURE="$WORK/fixture-36.json" run infra-36 check-infra.sh
expect "$WORK/infra-36.tsv" infra ocp-version PASS
grep -q 'RHOAI 3.6 SC' "$WORK/infra-36.tsv" && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL: infra ocp-version not evaluated against the 3.6 window"; }

# Lifecycle: 3.5 = PASS (EUS), 3.4 = FAIL (EOL 2026-11-16)
expect "$WORK/platform.tsv" platform rhoai-lifecycle PASS
python3 -I - "$WORK/fixture.json" "$WORK/fixture-34.json" <<'PY'
import json, sys
f = json.load(open(sys.argv[1]))
for r in f["resources"]:
    if r["kind"] == "ClusterServiceVersion" and r["metadata"]["name"].startswith("rhods-operator"):
        r["metadata"]["name"] = "rhods-operator.v3.4.1"; r["spec"]["version"] = "3.4.1"
    if r["kind"] == "Subscription" and r["metadata"]["name"] == "rhods-operator":
        r["status"]["installedCSV"] = "rhods-operator.v3.4.1"
json.dump(f, open(sys.argv[2], "w"))
PY
MOCK_OC_FIXTURE="$WORK/fixture-34.json" run platform-34 check-platform.sh
expect "$WORK/platform-34.tsv" platform rhoai-lifecycle FAIL

# End to end: run-all with report
export TOOLKIT_OPS_RESULTS="$WORK/all.tsv"; : > "$TOOLKIT_OPS_RESULTS"
bash "$C/run-all.sh" --quiet --report "$WORK/report.md" > "$WORK/all.out" 2>&1
if grep -q '^| FAIL | dsc | mcplifecycleoperator-ocp' "$WORK/report.md" && [ "$(awk -F'\t' '$1=="infra"' "$WORK/all.tsv" | wc -l)" -gt 5 ] \
   && awk -F'\t' '$1 ~ /^nb:/' "$WORK/all.tsv" | grep -q .; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: run-all report/phases incomplete"; fi
echo "run-all: $(wc -l < "$WORK/all.tsv" | tr -d ' ') results, report $(wc -l < "$WORK/report.md" | tr -d ' ') lines"

# Unreachable cluster: stops after first phase with a clear FAIL
export TOOLKIT_OPS_RESULTS="$WORK/down.tsv"; : > "$TOOLKIT_OPS_RESULTS"
MOCK_OC_UNREACHABLE=1 bash "$C/run-all.sh" --quiet > "$WORK/down.out" 2>&1
if [ "$(awk -F'\t' '$2=="cluster-reachable" && $3=="FAIL"' "$WORK/down.tsv" | wc -l | tr -d ' ')" = "1" ] && ! awk -F'\t' '$1=="operators"' "$WORK/down.tsv" | grep -q .; then
    pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: unreachable cluster not handled (see $WORK/down.tsv)"; fi

# Safety: no mutating oc verbs were attempted by any check
if grep -E '^(apply|create|delete|patch|label|annotate|scale|rollout|set|adm|replace|edit) ' "$WORK/oc.log"; then
    fail=$((fail+1)); echo "  FAIL: mutating oc command attempted (see above)"
else
    pass=$((pass+1))
fi

echo ""
echo "Assertions: $pass passed, $fail failed   (work dir: $WORK)"
[ "$fail" -eq 0 ]
