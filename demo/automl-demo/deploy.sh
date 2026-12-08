#!/bin/bash
################################################################################
# Deploy AutoML Demo
################################################################################
# Sets up infrastructure for AutoML (Technology Preview):
#   - MinIO for pipeline artifacts and sample data
#   - Pipeline Server (DSPA) for Kubeflow Pipelines
#   - AutoGluon ServingRuntime for deploying trained models
#   - S3 data connection for CSV training data
#
# AutoML itself is a dashboard-native feature -- after infrastructure is ready,
# use the RHOAI dashboard: Develop and train > AutoML
#
# Usage:
#   ./deploy.sh                    # Deploy to automl-demo namespace
#   ./deploy.sh -n my-namespace    # Custom namespace
#   ./deploy.sh --delete           # Remove deployment
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/functions/storage-backend.sh"

NAMESPACE="automl-demo"
# Positional namespace still works (./deploy.sh my-ns); a leading flag (e.g. --delete) is not a namespace
[[ -n "${1:-}" && "${1:-}" != -* ]] && NAMESPACE="$1"
DELETE_MODE=false

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --delete) DELETE_MODE=true; shift ;;
        -h|--help)
            echo "Usage: $0 [-n namespace] [--delete]"
            exit 0
            ;;
        *) shift ;;
    esac
done

print_header "AutoML Demo (Technology Preview)"

if [ "$DELETE_MODE" = true ]; then
    print_step "Removing AutoML infrastructure from $NAMESPACE..."
    oc delete servingruntime kserve-autogluonserver -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete datasciencepipelineapplication pipelines-definition -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    export NAMESPACE
    envsubst < "$SCRIPT_DIR/manifests/minio.yaml" | oc delete -f - --ignore-not-found 2>/dev/null
    print_success "AutoML infrastructure removed from $NAMESPACE"
    exit 0
fi

if ! oc whoami &>/dev/null; then
    print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
    exit 1
fi

# Verify AI Pipelines CRD
if ! oc get crd datasciencepipelinesapplications.datasciencepipelinesapplications.opendatahub.io &>/dev/null 2>&1; then
    print_error "DSPA CRD not found. Ensure 'aipipelines: Managed' in your DataScienceCluster."
    exit 1
fi

ensure_namespace "$NAMESPACE"
oc label namespace "$NAMESPACE" opendatahub.io/dashboard=true --overwrite 2>/dev/null || true

# Enable AutoML in dashboard
oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications \
    --type=merge -p '{"spec":{"dashboardConfig":{"automl":true}}}' 2>/dev/null || true

# --- Step 1: S3 storage for pipeline artifacts + sample data ---
print_step "Deploying S3 storage backend (${S3_BACKEND:-seaweedfs})..."
detect_or_select_storage_backend "$NAMESPACE"
deploy_storage_backend "$NAMESPACE" "20Gi"
wait_for_storage "$NAMESPACE"

# --- Step 2: Create buckets and upload sample data ---
print_step "Creating S3 buckets and uploading sample data..."
create_storage_bucket "$NAMESPACE" "pipeline-artifacts"
create_storage_bucket "$NAMESPACE" "automl-data"

S3_EP="$(get_storage_endpoint "$NAMESPACE")"
if [ -f "$SCRIPT_DIR/sample-data/loan-approval.csv" ]; then
    oc run s3-upload-csv --rm -i --restart=Never \
        --image=docker.io/amazon/aws-cli:latest \
        -n "$NAMESPACE" \
        --env="AWS_ACCESS_KEY_ID=${S3_ACCESS_KEY:-admin}" \
        --env="AWS_SECRET_ACCESS_KEY=${S3_SECRET_KEY:-admin123}" \
        --env="AWS_DEFAULT_REGION=us-east-1" \
        -- s3 cp - "s3://automl-data/loan-approval.csv" --endpoint-url "$S3_EP" \
        < "$SCRIPT_DIR/sample-data/loan-approval.csv" 2>/dev/null \
    && print_success "Sample CSV uploaded to s3://automl-data/loan-approval.csv" \
    || print_warning "Could not upload sample data"
fi

# --- Step 3: Create S3 data connection ---
print_step "Creating S3 data connection for AutoML..."
# Dashboard AutoRAG/AutoML UI requires an HTTPS S3 endpoint for connections
S3_EXT_EP="$(get_storage_external_endpoint "$NAMESPACE")"
DATA_CONNECTION_NAME=aws-connection-automl-data DATA_CONNECTION_ENDPOINT="$S3_EXT_EP" DATA_CONNECTION_COMPAT=false \
    create_data_connection "$NAMESPACE" automl-data "$NAMESPACE" "AutoML Training Data" >/dev/null

# --- Step 4: Pipeline Server (DSPA) ---
print_step "Deploying Pipeline Server (DSPA)..."
# Object storage comes from the active backend (SeaweedFS by default), never a hard-coded MinIO host.
_s3_ep="$(get_storage_endpoint "$NAMESPACE")"
export NAMESPACE S3_SCHEME="${_s3_ep%%://*}"
_s3_hostport="${_s3_ep#*://}"
export S3_HOST="${_s3_hostport%%:*}" S3_PORT="${_s3_hostport##*:}"
oc create secret generic pipelines-s3-credentials -n "$NAMESPACE" \
    --from-literal=AWS_ACCESS_KEY_ID="${S3_ACCESS_KEY:-admin}" \
    --from-literal=AWS_SECRET_ACCESS_KEY="${S3_SECRET_KEY:-admin123}" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
_dspa_host=$(oc get datasciencepipelinesapplication pipelines-definition -n "$NAMESPACE" \
    -o jsonpath='{.spec.objectStorage.externalStorage.host}' 2>/dev/null || true)
# An existing DSPA is only left alone when it also has managedPipelines set (older runs of this script did not set it)
_dspa_mp=no
if oc get dspa pipelines-definition -n "$NAMESPACE" -o json 2>/dev/null | jq -e '.spec.apiServer.managedPipelines != null' >/dev/null 2>&1; then
    _dspa_mp=yes
fi
if [ -n "$_dspa_host" ] && [ "$_dspa_host" = "$S3_HOST" ] && [ "$_dspa_mp" = yes ]; then
    print_info "Pipeline server already exists in $NAMESPACE (storage: $S3_HOST:$S3_PORT)"
else
    if [ -n "$_dspa_host" ] && [ "$_dspa_host" != "$S3_HOST" ]; then
        print_warning "Pipeline server points at '$_dspa_host'; re-pointing to $S3_HOST:$S3_PORT"
    elif [ -n "$_dspa_host" ]; then
        print_info "Pipeline server exists without managedPipelines; re-applying to enable managed pipelines"
    fi
    envsubst '${NAMESPACE} ${S3_HOST} ${S3_PORT} ${S3_SCHEME}' < "$SCRIPT_DIR/manifests/pipeline-server.yaml" | oc apply -f -
    print_info "Pipeline server deploying (takes 1-2 minutes)..."
fi

# --- Step 5: AutoGluon ServingRuntime ---
print_step "Deploying AutoGluon ServingRuntime..."
oc apply -n "$NAMESPACE" -f "$SCRIPT_DIR/manifests/autogluon-servingruntime.yaml"

echo ""
print_success "AutoML Demo infrastructure deployed"
print_info "Namespace: $NAMESPACE"
echo ""
echo "  AutoML is a dashboard UI feature. To use it:"
echo ""
echo "  1. Open RHOAI Dashboard"
echo "  2. Go to: Develop and train > AutoML"
echo "  3. Create an optimization run:"
echo "     - S3 Connection: 'AutoML Training Data'"
echo "     - Select: loan-approval.csv"
echo "     - Task type: Binary Classification"
echo "     - Label column: loan_status"
echo "  4. Wait for training to complete (~5-10 minutes)"
echo "  5. View leaderboard and compare models"
echo "  6. Register the best model to Model Registry"
echo "  7. Deploy using AutoGluon ServingRuntime for KServe"
echo ""
echo "  Sample data: s3://automl-data/loan-approval.csv"
echo "  Task types: Binary Classification, Multiclass, Regression, Time Series"
echo ""
echo "  Requirements:"
echo "  - At least 4 CPUs and 16 GiB memory available for scheduling"
echo "  - CSV file: UTF-8, comma-delimited, with header row"
echo ""
