#!/bin/bash
################################################################################
# Deploy AI Pipeline Demo
################################################################################
# Sets up infrastructure for AI Pipelines: MinIO, DSPA, Model Registry.
# Provides KFP SDK + Elyra notebook pipelines as files.
#
# Workbench: Create via RHOAI dashboard, then upload/clone notebooks.
#
# Usage:
#   ./deploy.sh                    # Deploy to pipeline-demo namespace
#   ./deploy.sh -n my-namespace    # Custom namespace
#   ./deploy.sh --delete           # Remove deployment
#   ./deploy.sh --no-run           # Upload the pipeline but do not start a run
#   ./deploy.sh --no-pipeline      # Do not upload the pipeline or start a run
#
# Environment:
#   PIPELINE_DEMO_UPLOAD=false     # same as --no-pipeline
#   PIPELINE_DEMO_RUN=false        # same as --no-run
#   PIPELINE_RAW_DATA_URL=<url>    # training data URL for the run (default: sample-loans.csv on GitHub)
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/functions/storage-backend.sh"
source "$ROOT_DIR/lib/functions/model-registry.sh"
source "$ROOT_DIR/lib/functions/pipeline-server.sh"

NAMESPACE="pipeline-demo"
# Positional namespace still works (./deploy.sh my-ns); a leading flag (e.g. --delete) is not a namespace
[[ -n "${1:-}" && "${1:-}" != -* ]] && NAMESPACE="$1"
DELETE_MODE=false
DO_UPLOAD=true
DO_RUN=true
[ "${PIPELINE_DEMO_UPLOAD:-true}" = "false" ] && DO_UPLOAD=false
[ "${PIPELINE_DEMO_RUN:-true}" = "false" ] && DO_RUN=false

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --delete) DELETE_MODE=true; shift ;;
        --no-run) DO_RUN=false; shift ;;
        --no-pipeline) DO_UPLOAD=false; shift ;;
        -h|--help)
            echo "Usage: $0 [-n namespace] [--delete] [--no-run] [--no-pipeline]"
            echo "  --no-run       upload the KFP pipeline but do not start a run (PIPELINE_DEMO_RUN=false)"
            echo "  --no-pipeline  skip pipeline upload and run (PIPELINE_DEMO_UPLOAD=false)"
            exit 0
            ;;
        *) shift ;;
    esac
done

print_header "AI Pipeline Demo"

if [ "$DELETE_MODE" = true ]; then
    print_step "Removing pipeline demo from $NAMESPACE..."
    oc delete datasciencepipelineapplication pipelines-definition -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete notebooks.kubeflow.org ai-pipelines -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete configmap notebook-env -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    # Registry access RoleBinding lives in the registry namespace (label selector only)
    oc delete rolebinding -n rhoai-model-registries -l "rhoai-toolkit/registry-access-for=$NAMESPACE" --ignore-not-found 2>/dev/null || true
    print_success "Pipeline demo removed (DSPA, workbench, notebook-env, registry RoleBinding). Storage and PVCs kept: delete the namespace to remove everything."
    exit 0
fi

if ! oc whoami &>/dev/null; then
    print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
    exit 1
fi

ensure_namespace "$NAMESPACE"
oc label namespace "$NAMESPACE" opendatahub.io/dashboard=true --overwrite 2>/dev/null || true

# Grant workbench SAs edit access (needed for Elyra pipeline submission)
for WB_SA in $(oc get sa -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    case "$WB_SA" in builder|default|deployer|ds-pipeline-*|pipeline-runner-*|mariadb-*) continue ;; esac
    oc adm policy add-role-to-user edit "system:serviceaccount:${NAMESPACE}:${WB_SA}" -n "$NAMESPACE" 2>/dev/null || true
done

# --- Step 1: S3 storage for pipeline artifacts ---
print_step "Setting up S3 storage for pipeline artifacts (${S3_BACKEND:-seaweedfs})..."
detect_or_select_storage_backend "$NAMESPACE"
deploy_storage_backend "$NAMESPACE"
wait_for_storage "$NAMESPACE"

# --- Step 2: Pipeline Server (DSPA) ---
if [ -f "$ROOT_DIR/lib/functions/rhoai.sh" ]; then
    source "$ROOT_DIR/lib/functions/rhoai.sh" 2>/dev/null || true
fi

if type setup_pipeline_server &>/dev/null; then
    print_step "Setting up Pipeline Server via toolkit function..."
    setup_pipeline_server "$NAMESPACE"
else
    print_step "Pipeline Server..."
    if oc get crd datasciencepipelinesapplications.datasciencepipelinesapplications.opendatahub.io &>/dev/null 2>&1; then
        print_info "DSPA CRD available. Create pipeline server from RHOAI dashboard > Data Science Pipelines."
    else
        print_info "DSPA CRD not found. Ensure 'aipipelines' is enabled in your DataScienceCluster."
    fi
fi

# --- Step 3: Model Registry ---
print_step "Model Registry..."
if type setup_model_registry &>/dev/null; then
    setup_model_registry 2>/dev/null || true
else
    print_info "Model Registry can be set up via RHOAI dashboard."
fi

# --- Step 4: Compile KFP pipeline if SDK is available ---
print_step "KFP pipeline..."
if command -v python3 &>/dev/null && python3 -c "import kfp" 2>/dev/null; then
    (cd "$SCRIPT_DIR" && env -u MODEL_REGISTRY_URL -u REGISTRY_URL python3 pipeline-kfp.py)
    print_success "Pipeline compiled to loan-pipeline.yaml"
    print_info "Pipeline YAML compiled; it is uploaded to the pipeline server below"
else
    print_info "KFP SDK not installed locally. Compile inside the workbench:"
    echo "    pip install kfp"
    echo "    python pipeline-kfp.py"
fi

echo ""
print_success "AI Pipeline Demo infrastructure ready"
print_info "Namespace: $NAMESPACE"

# --- Create workbench + clone repo ---
source "$ROOT_DIR/lib/functions/workbench.sh"
ensure_workbench "$NAMESPACE" "ai-pipelines"

# --- Grant workbench SA access to the DSPA pipeline API ---
# The KFP SDK client connects to the ds-pipeline DSPA proxy endpoint which
# requires the ds-pipeline-user-access-dspa ClusterRole. Without this, the
# workbench SA gets 403 Forbidden when calling client.upload_pipeline() etc.
print_step "Granting pipeline API access to workbench SA..."
oc create rolebinding pipeline-api-access-ai-pipelines \
    --clusterrole=ds-pipeline-user-access-dspa \
    --serviceaccount="${NAMESPACE}:ai-pipelines" \
    -n "$NAMESPACE" 2>/dev/null || true
# Also grant edit so the SA can create Argo workflows for pipeline runs
oc adm policy add-role-to-user edit \
    "system:serviceaccount:${NAMESPACE}:ai-pipelines" \
    -n "$NAMESPACE" 2>/dev/null || true

# --- Buckets + sample data for the Elyra notebooks (01 reads s3://datasets/sample-loans.csv) ---
S3_EP="$(get_storage_endpoint "$NAMESPACE")"
for _b in datasets artifacts models; do create_storage_bucket "$NAMESPACE" "$_b" >/dev/null 2>&1 || true; done
if [ -f "$SCRIPT_DIR/data/sample-loans.csv" ]; then
    oc run s3-upload-loans --rm -i --restart=Never \
        --image=docker.io/amazon/aws-cli:latest \
        -n "$NAMESPACE" \
        --env="AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY:-admin}" \
        --env="AWS_SECRET_ACCESS_KEY=${S3_SECRET_KEY:-admin123}" \
        --env="AWS_DEFAULT_REGION=us-east-1" \
        -- s3 cp - "s3://datasets/sample-loans.csv" --endpoint-url "$S3_EP" \
        < "$SCRIPT_DIR/data/sample-loans.csv" >/dev/null 2>&1 \
    && print_success "Sample data uploaded to s3://datasets/sample-loans.csv" \
    || print_warning "Could not upload sample data (notebook 01 needs s3://datasets/sample-loans.csv)"
fi

# Resolve the Model Registry endpoint (resolve_model_registry_endpoint), same as
# financial-loan-demo. RHOAI 3.5: https-api (kube-rbac-proxy) needs a ServiceAccount
# token plus a RoleBinding to the registry-user Role; clients use the registry's
# HTTPS Route because the operator NetworkPolicy blocks project namespaces from
# the Service. Legacy http-api (8080) needs no auth.
NOTEBOOK_ENV_UNSET=""
if resolve_model_registry_endpoint "rhoai-model-registries"; then
    if [ "$MODEL_REGISTRY_AUTH" = "token" ]; then
        grant_model_registry_access "$NAMESPACE" "$MODEL_REGISTRY_NAME" "$MODEL_REGISTRY_NS" \
            || print_warning "Could not grant Model Registry access; 04-register / KFP register-model may return 403"
    fi
    print_info "Model Registry: ${MODEL_REGISTRY_URL} (auth: ${MODEL_REGISTRY_AUTH})"
else
    print_info "No Model Registry found; model registration will be skipped"
    # Drop stale registry keys that the notebook-env merge would otherwise keep
    NOTEBOOK_ENV_UNSET="REGISTRY_URL MODEL_REGISTRY_URL MODEL_REGISTRY_NAME MODEL_REGISTRY_NS MODEL_REGISTRY_CA"
fi

# --- Inject notebook environment variables into workbench ---
source "$ROOT_DIR/lib/functions/notebook-env.sh"
inject_notebook_env "$NAMESPACE" \
    "S3_ENDPOINT=${S3_EP}" \
    "AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY:-admin}" \
    "AWS_SECRET_ACCESS_KEY=${S3_SECRET_KEY:-admin123}" \
    "S3_BUCKET=models" \
    "DATA_BUCKET=datasets" \
    "ARTIFACTS_BUCKET=artifacts" \
    "REGISTRY_URL=${MODEL_REGISTRY_URL:-}" \
    "MODEL_REGISTRY_URL=${MODEL_REGISTRY_URL:-}" \
    "MODEL_REGISTRY_NAME=${MODEL_REGISTRY_NAME:-}" \
    "MODEL_REGISTRY_NS=${MODEL_REGISTRY_NS:-}" \
    "MODEL_REGISTRY_CA=${MODEL_REGISTRY_CA:-}"
print_success "notebook-env ConfigMap created (auto-injected into workbenches)"

# --- Retry the repo clone in case the workbench wasn't Running yet when
# ensure_workbench's wait_for_workbench call ran above -- cheap no-op
# otherwise (already cloned, or still not Running).
clone_if_missing "$NAMESPACE" "ai-pipelines"

# --- Step 5: Upload the KFP pipeline and start a first run (non-fatal) ---
PIPELINE_RESULT=""
PIPELINE_STATUS_CMD=""
pipeline_demo_autostart() {
    local pipeline_name="loan-approval-training" pid vid params run_out
    local raw_url="${PIPELINE_RAW_DATA_URL:-https://raw.githubusercontent.com/gymnatics/RHOAI-Toolkit/main/demo/pipeline-demo/data/sample-loans.csv}"

    if [ -z "$(oc whoami -t 2>/dev/null || true)" ]; then
        print_warning "oc whoami -t returned no token (certificate kubeconfig?); skipping pipeline upload/run"
        PIPELINE_RESULT="skipped (no token): upload loan-pipeline.yaml from the dashboard"
        return 0
    fi

    print_step "Waiting for the pipeline server API..."
    wait_for_dspa_ready "$NAMESPACE" || return 1

    print_step "Uploading pipeline ${pipeline_name}..."
    pid=$(dspa_upload_pipeline "$NAMESPACE" "$SCRIPT_DIR/loan-pipeline.yaml" "$pipeline_name"         "Loan approval: data_prep, train, evaluate, register (RHOAI toolkit pipeline-demo)") || return 1
    print_success "Pipeline ${pipeline_name} present (id: ${pid})"
    PIPELINE_RESULT="uploaded as ${pipeline_name}"
    PIPELINE_STATUS_CMD="oc get pods -n ${NAMESPACE} | grep loan-approval"

    if [ "$DO_RUN" != true ]; then
        PIPELINE_RESULT="${PIPELINE_RESULT}; run not started (--no-run)"
        return 0
    fi

    # The run uses the demo's default object-store credentials; skip when they were customised
    if ! get_storage_credentials "$NAMESPACE" || [ "${S3_ACCESS_KEY:-}" != "admin" ] || [ "${S3_SECRET_KEY:-}" != "admin123" ]; then
        print_warning "Object-store credentials are not the demo defaults; not starting a run (register step would fail)"
        PIPELINE_RESULT="${PIPELINE_RESULT}; run skipped (non-default S3 credentials): start it from the dashboard"
        return 0
    fi

    vid=$(dspa_latest_version_id "$NAMESPACE" "$pid") || return 1
    params=$(jq -n --arg raw "$raw_url" --arg s3 "$S3_EP" --arg reg "${MODEL_REGISTRY_URL:-}" \
        '{raw_data_path:$raw, model_name:"loan-approval-kfp", model_version:"v1",
          s3_bucket:"models", s3_endpoint:$s3, registry_url:$reg}') || return 1
    run_out=$(dspa_ensure_run "$NAMESPACE" "$pid" "$vid" "loan-approval-run-1" "$params") || return 1
    case "$run_out" in
        existing*) print_info "A run of ${pipeline_name} already exists (${run_out#existing }); not starting another"
                   PIPELINE_RESULT="${PIPELINE_RESULT}; run already exists" ;;
        *)         print_success "Run loan-approval-run-1 started (${run_out})"
                   PIPELINE_RESULT="${PIPELINE_RESULT}; run loan-approval-run-1 started" ;;
    esac
    return 0
}

if [ "$DO_UPLOAD" = true ]; then
    pipeline_demo_autostart || {
        print_warning "Automatic pipeline upload/run did not complete; upload loan-pipeline.yaml from the dashboard (Pipelines > Import pipeline)"
        PIPELINE_RESULT="not completed: upload loan-pipeline.yaml from the dashboard"
    }
else
    PIPELINE_RESULT="skipped (--no-pipeline): upload loan-pipeline.yaml from the dashboard"
fi

echo ""
echo "  Next steps:"
echo "  1. The 'ai-pipelines' workbench + RHOAI-Toolkit clone are created"
echo "     automatically above. If it wasn't Running in time, run:"
echo "       ./scripts/clone-toolkit-in-workbenches.sh -n $NAMESPACE"
echo "  2. In the workbench terminal, navigate:"
echo "     cd RHOAI-Toolkit/demo/pipeline-demo"
echo ""
echo "  Included pipelines:"
echo ""
echo "  KFP SDK pipeline:"
echo "     pipeline-kfp.py"
echo "     - data_prep -> train -> evaluate -> register"
echo "     - Compile: python pipeline-kfp.py"
echo "     - Pipeline: ${PIPELINE_RESULT:-not uploaded}"
if [ -n "${PIPELINE_STATUS_CMD:-}" ]; then
    echo "       Status: ${PIPELINE_STATUS_CMD}  (or dashboard > Pipelines > Runs)"
fi
if [ -n "${MODEL_REGISTRY_URL:-}" ]; then
    echo "     - KFP run parameter: registry_url=${MODEL_REGISTRY_URL}"
    echo "       (Elyra nodes: add MODEL_REGISTRY_URL=${MODEL_REGISTRY_URL} to the 04-register node environment variables)"
fi
echo ""
echo "  Elyra notebook pipeline (pipeline-elyra/):"
echo "     01-data-prep.ipynb -> 02-train.ipynb -> 03-evaluate.ipynb -> 04-register.ipynb"
echo "     Setup: configure Elyra runtime manually (see README.md)"
echo ""
echo "  Sample data: data/sample-loans.csv"
echo ""
