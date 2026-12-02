#!/bin/bash
################################################################################
# DRA GPU Demo (Dynamic Resource Allocation with the NVIDIA GPUCluster stack)
################################################################################
# Adapted from hultzj/rhoai-3day-field-workshop (Apache-2.0); modified.
# See NOTICE and README.md in this directory.
#
# DEDICATED CLUSTER ONLY: GPUCluster and ClusterPolicy cannot coexist in GPU
# Operator 26.7.x. This script refuses to run if any ClusterPolicy exists, and it
# never modifies a ClusterPolicy or an existing Subscription.
#
# Usage:
#   ./deploy.sh                          # Run the exercises (default)
#   ./deploy.sh --install-operator       # Subscribe to gpu-operator-certified v26.7 (if none exists)
#   ./deploy.sh --setup-stack            # Apply GPUCluster + NVIDIADriver, wait for ready
#   ./deploy.sh --exercises              # Exclusive claim, negative control, shared claim
#   ./deploy.sh --with-model             # KServe InferenceService claiming a GPU via DRA
#   ./deploy.sh --status                 # Show state
#   ./deploy.sh --delete                 # Remove demo workloads (keeps namespace)
#   ./deploy.sh --purge                  # Delete the demo namespace
#   ./deploy.sh --delete-stack           # Delete GPUCluster + NVIDIADriver
#
# Create the DRA node first:
#   ./scripts/create-gpu-machineset.sh --dra --instance-type g6.xlarge --apply --replicas 1
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/utils/os-compat.sh"
source "$ROOT_DIR/lib/utils/rhoai-version.sh"

MANIFESTS_DIR="$SCRIPT_DIR/manifests"
DRA_MANIFESTS="$ROOT_DIR/lib/manifests/gpu-dra"
GPU_OPERATOR_NS="nvidia-gpu-operator"
DRA_NODE_LABEL="rhoai-toolkit.io/gpu-stack=dra"

################################################################################
# Configuration
################################################################################

NAMESPACE="dra-gpu-demo"
GPU_PRODUCT=""
GPU_DRIVER_VERSION="${GPU_DRIVER_VERSION:-}"
MODEL_NAME="granite-dra"
DO_INSTALL_OPERATOR=false
DO_SETUP_STACK=false
DO_EXERCISES=false
DO_MODEL=false
DO_STATUS=false
DO_DELETE=false
DO_PURGE=false
DO_DELETE_STACK=false

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

DRA GPU demo (dedicated cluster only: GPUCluster cannot coexist with ClusterPolicy).

Options:
  -n, --namespace NS      Demo namespace (default: dra-gpu-demo)
  --gpu-product STR       GPU productName for CEL selectors (default: auto-detect from
                          ResourceSlice, fallback 'NVIDIA L4')
  --driver-version STR    NVIDIADriver version/digest (default: read from CSV relatedImages)
  --install-operator      Subscribe to gpu-operator-certified channel v26.7 (only if no
                          GPU Operator Subscription exists)
  --setup-stack           Apply GPUCluster + NVIDIADriver and wait for ready
  --exercises             Run the DRA exercises (default when no other action is given)
  --with-model            Deploy a Granite InferenceService that claims a GPU (RHOAI 3.5+)
  --status                Show GPU stack, DRA node, claims and ISVC state
  --delete                Remove demo workloads, claims, templates, ISVC, ServingRuntime
  --purge                 Delete the demo namespace
  --delete-stack          Delete GPUCluster gpu-cluster and NVIDIADriver gpu-driver
  -h, --help              Show this help

Create the DRA node first:
  ./scripts/create-gpu-machineset.sh --dra --instance-type g6.xlarge --apply --replicas 1
EOF
}

################################################################################
# Parse Arguments
################################################################################

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --gpu-product) GPU_PRODUCT="$2"; shift 2 ;;
        --driver-version) GPU_DRIVER_VERSION="$2"; shift 2 ;;
        --install-operator) DO_INSTALL_OPERATOR=true; shift ;;
        --setup-stack) DO_SETUP_STACK=true; shift ;;
        --exercises) DO_EXERCISES=true; shift ;;
        --with-model) DO_MODEL=true; shift ;;
        --status) DO_STATUS=true; shift ;;
        --delete) DO_DELETE=true; shift ;;
        --purge) DO_PURGE=true; shift ;;
        --delete-stack) DO_DELETE_STACK=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

if [ "$DO_INSTALL_OPERATOR" = false ] && [ "$DO_SETUP_STACK" = false ] && [ "$DO_MODEL" = false ] \
   && [ "$DO_STATUS" = false ] && [ "$DO_DELETE" = false ] && [ "$DO_PURGE" = false ] \
   && [ "$DO_DELETE_STACK" = false ]; then
    DO_EXERCISES=true
fi

################################################################################
# Helpers
################################################################################

require_login() {
    if ! oc whoami &>/dev/null; then
        print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
        exit 1
    fi
}

# Refuse on any ClusterPolicy (never mutates it)
refuse_if_clusterpolicy() {
    local cps
    cps=$(oc get clusterpolicies.nvidia.com -o name 2>/dev/null || true)
    if [ -n "$cps" ]; then
        print_error "ClusterPolicy found: $cps"
        print_error "GPUCluster and ClusterPolicy cannot coexist in GPU Operator 26.7.x; use a dedicated cluster."
        print_info "This demo never modifies a ClusterPolicy. See README.md (dedicated-cluster requirement)."
        exit 1
    fi
}

require_dra_api() {
    if ! oc get --raw /apis/resource.k8s.io/v1 &>/dev/null; then
        print_error "resource.k8s.io/v1 is not served by this cluster (DRA GA needs OpenShift 4.21 or later)."
        exit 1
    fi
}

require_gpucluster_crd() {
    if ! oc get crd gpuclusters.nvidia.com &>/dev/null; then
        print_error "CRD gpuclusters.nvidia.com not found (GPU Operator v26.7 channel not installed)."
        print_info "Run: $0 --install-operator"
        exit 1
    fi
}

require_dra_nodes() {
    local n
    n=$(oc get nodes -l "$DRA_NODE_LABEL" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "$n" -eq 0 ]; then
        print_error "No node labelled $DRA_NODE_LABEL."
        print_info "Create one: ./scripts/create-gpu-machineset.sh --dra --instance-type g6.xlarge --apply --replicas 1"
        exit 1
    fi
    print_success "Found $n DRA node(s)"
}

wait_for_state() {
    # wait_for_state <kind> <name> <timeout>  (waits for .status.state == ready)
    local kind="$1" name="$2" timeout="${3:-600}" elapsed=0 interval=10 state
    while [ $elapsed -lt "$timeout" ]; do
        state=$(oc get "$kind" "$name" -o jsonpath='{.status.state}' 2>/dev/null || true)
        if [ "$state" = "ready" ]; then
            print_success "$kind/$name is ready"
            return 0
        fi
        sleep $interval
        elapsed=$((elapsed + interval))
        echo "Waiting for $kind/$name... state='${state:-<none>}' (${elapsed}s elapsed)"
    done
    print_warning "Timeout waiting for $kind/$name to become ready"
    return 1
}

wait_for_crd() {
    local crd="$1" timeout="${2:-600}" elapsed=0 interval=10
    while [ $elapsed -lt "$timeout" ]; do
        if oc get crd "$crd" &>/dev/null; then
            print_success "CRD $crd present"
            return 0
        fi
        sleep $interval
        elapsed=$((elapsed + interval))
        echo "Waiting for CRD $crd... (${elapsed}s elapsed)"
    done
    print_warning "Timeout waiting for CRD $crd"
    return 1
}

detect_gpu_product() {
    if [ -n "$GPU_PRODUCT" ]; then
        return 0
    fi
    GPU_PRODUCT=$(oc get resourceslices.resource.k8s.io --field-selector spec.driver=gpu.nvidia.com \
        -o jsonpath='{range .items[*]}{range .spec.devices[*]}{.attributes.productName.string}{"\n"}{end}{end}' 2>/dev/null \
        | grep -v '^$' | sort -u | head -1 || true)
    if [ -z "$GPU_PRODUCT" ]; then
        GPU_PRODUCT="NVIDIA L4"
        print_warning "No ResourceSlice productName found; falling back to '$GPU_PRODUCT'"
    else
        print_success "Detected GPU product from ResourceSlice: '$GPU_PRODUCT'"
    fi
}

ensure_demo_namespace() {
    if [ "$NAMESPACE" = "dra-gpu-demo" ]; then
        oc apply -f "$MANIFESTS_DIR/namespace.yaml" >/dev/null
    else
        ensure_namespace "$NAMESPACE"
        oc label namespace "$NAMESPACE" opendatahub.io/dashboard=true --overwrite >/dev/null
    fi
}

apply_templates() {
    export NAMESPACE GPU_PRODUCT
    envsubst '${NAMESPACE} ${GPU_PRODUCT}' < "$MANIFESTS_DIR/resourceclaimtemplate-one-gpu.yaml.tmpl" | oc apply -f - >/dev/null
    envsubst '${NAMESPACE}' < "$MANIFESTS_DIR/resourceclaimtemplate-impossible.yaml.tmpl" | oc apply -f - >/dev/null
}

# apply_pod <name> <template|shared> <claim-name>
apply_pod() {
    local file="pod-smi-template.yaml.tmpl"
    [ "$2" = "shared" ] && file="pod-smi-shared.yaml.tmpl"
    export POD_NAME="$1" NAMESPACE CLAIM_NAME="$3"
    envsubst '${POD_NAME} ${NAMESPACE} ${CLAIM_NAME}' < "$MANIFESTS_DIR/$file" | oc apply -f - >/dev/null
}

pod_phase() {
    oc get pod "$1" -n "$NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true
}

pending_reason() {
    oc get events -n "$NAMESPACE" --field-selector "involvedObject.name=$1,reason=FailedScheduling" \
        -o jsonpath='{.items[-1:].message}' 2>/dev/null || true
}

pod_uuid() {
    oc logs "$1" -n "$NAMESPACE" 2>/dev/null | grep -o 'UUID: GPU-[^)]*' | head -1 || true
}

delete_exercise_pods() {
    oc delete pod smi-a smi-b smi-impossible share-a share-b -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null 2>&1 || true
}

################################################################################
# Actions
################################################################################

install_operator() {
    print_header "Install GPU Operator (channel v26.7)"
    require_login
    refuse_if_clusterpolicy
    local existing
    existing=$(oc get subscriptions.operators.coreos.com -A \
        -o jsonpath='{range .items[?(@.spec.name=="gpu-operator-certified")]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.channel}{"\n"}{end}' 2>/dev/null || true)
    if [ -n "$existing" ]; then
        local sub_ns sub_name sub_channel
        read -r sub_ns sub_name sub_channel <<< "$existing"
        print_info "GPU Operator Subscription already exists: $sub_ns/$sub_name (channel: $sub_channel)"
        if [ "$sub_channel" != "v26.7" ]; then
            print_warning "Channel is '$sub_channel'; GPUCluster needs v26.7 (v25.10 and v26.3 do not ship it)."
            print_warning "Changing the channel upgrades the GPU Operator cluster-wide. NOT run by this script. To do it yourself:"
            echo "  oc patch subscription $sub_name -n $sub_ns --type merge -p '{\"spec\":{\"channel\":\"v26.7\"}}'"
        else
            print_success "Already on channel v26.7"
        fi
        return 0
    fi
    print_step "Applying Subscription gpu-operator-certified (channel v26.7)..."
    oc apply -f "$DRA_MANIFESTS/subscription-v26.7.yaml"
    wait_for_crd gpuclusters.nvidia.com 600 || {
        print_error "GPUCluster CRD did not appear: oc get csv,installplan -n $GPU_OPERATOR_NS"
        exit 1
    }
}

read_driver_version() {
    if [ -n "$GPU_DRIVER_VERSION" ]; then
        return 0
    fi
    local csv images
    csv=$(oc get csv -n "$GPU_OPERATOR_NS" -o name 2>/dev/null | grep gpu-operator-certified | head -1 || true)
    if [ -z "$csv" ]; then
        print_error "No gpu-operator-certified CSV in $GPU_OPERATOR_NS yet; wait for the operator or pass --driver-version"
        exit 1
    fi
    images=$(oc get "$csv" -n "$GPU_OPERATOR_NS" -o jsonpath='{range .spec.relatedImages[*]}{.image}{"\n"}{end}' 2>/dev/null || true)
    GPU_DRIVER_VERSION=$(echo "$images" | grep 'nvcr.io/nvidia/driver@sha256:' | head -1 | sed 's/.*@//' || true)
    if [ -z "$GPU_DRIVER_VERSION" ]; then
        print_error "Could not find an nvcr.io/nvidia/driver@sha256:... entry in $csv relatedImages"
        print_info "Pass it explicitly: $0 --setup-stack --driver-version sha256:<digest>"
        exit 1
    fi
    print_success "Driver version from CSV relatedImages: $GPU_DRIVER_VERSION"
}

setup_stack() {
    print_header "Setup GPUCluster + NVIDIADriver"
    require_login
    require_dra_api
    refuse_if_clusterpolicy
    require_gpucluster_crd
    require_dra_nodes
    read_driver_version
    print_step "Applying GPUCluster gpu-cluster and NVIDIADriver gpu-driver (together, so nodes get labelled)..."
    oc apply -k "$DRA_MANIFESTS"
    export GPU_DRIVER_VERSION
    envsubst '${GPU_DRIVER_VERSION}' < "$DRA_MANIFESTS/nvidiadriver.yaml.tmpl" | oc apply -f -
    wait_for_state nvidiadriver gpu-driver 900 || { print_info "Debug: oc get gpucluster,nvidiadriver; oc get pods -n $GPU_OPERATOR_NS -o wide"; exit 1; }
    wait_for_state gpucluster gpu-cluster 600 || { print_info "Debug: oc get gpucluster gpu-cluster -o yaml"; exit 1; }
    print_info "DeviceClasses:"
    oc get deviceclass 2>/dev/null | grep -E 'NAME|nvidia' || true
}

run_exercises() {
    print_header "DRA exercises"
    require_login
    require_dra_api
    refuse_if_clusterpolicy
    require_dra_nodes
    local state
    state=$(oc get gpucluster gpu-cluster -o jsonpath='{.status.state}' 2>/dev/null || true)
    if [ "$state" != "ready" ]; then
        print_error "GPUCluster gpu-cluster is not ready (state: '${state:-absent}'). Run: $0 --setup-stack"
        exit 1
    fi
    detect_gpu_product
    ensure_demo_namespace
    apply_templates
    delete_exercise_pods

    print_step "Exercise 1: exclusive claim (smi-a gets the GPU)"
    apply_pod smi-a template one-gpu
    if oc wait --for=condition=Ready pod/smi-a -n "$NAMESPACE" --timeout=300s >/dev/null 2>&1; then
        print_success "smi-a Running; $(oc logs smi-a -n "$NAMESPACE" 2>/dev/null | head -1)"
    else
        print_warning "smi-a not Ready after 300s: oc describe pod smi-a -n $NAMESPACE"
    fi

    print_step "Exercise 2: second exclusive claim (smi-b)"
    apply_pod smi-b template one-gpu
    sleep 20
    echo "  Expected (single-GPU node): smi-b Pending, 'cannot allocate all claims'"
    echo "  Actual: phase=$(pod_phase smi-b); $(pending_reason smi-b)"

    print_step "Exercise 3: negative control (impossible selector)"
    apply_pod smi-impossible template impossible
    sleep 20
    echo "  Expected: smi-impossible Pending (no device has productName 'NVIDIA DOES-NOT-EXIST')"
    echo "  Actual: phase=$(pod_phase smi-impossible); $(pending_reason smi-impossible)"

    print_step "Exercise 4: shared standalone claim (free the GPU first)"
    delete_exercise_pods
    export NAMESPACE GPU_PRODUCT
    envsubst '${NAMESPACE} ${GPU_PRODUCT}' < "$MANIFESTS_DIR/resourceclaim-shared.yaml.tmpl" | oc apply -f - >/dev/null
    apply_pod share-a shared shared-gpu
    apply_pod share-b shared shared-gpu
    if oc wait --for=condition=Ready pod/share-a pod/share-b -n "$NAMESPACE" --timeout=300s >/dev/null 2>&1; then
        local ua ub
        ua=$(pod_uuid share-a); ub=$(pod_uuid share-b)
        echo "  share-a: ${ua:-<no uuid>}"
        echo "  share-b: ${ub:-<no uuid>}"
        if [ -n "$ua" ] && [ "$ua" = "$ub" ]; then
            print_success "Both pods see the same GPU UUID (shared claim)"
        else
            print_warning "UUIDs differ or are missing"
        fi
    else
        print_warning "share-a/share-b not Ready after 300s: oc get pods,resourceclaims -n $NAMESPACE"
    fi
}

deploy_model() {
    print_header "Granite InferenceService on a DRA-claimed GPU"
    require_login
    require_dra_api
    refuse_if_clusterpolicy
    if ! is_rhoai_35_or_higher; then
        print_error "--with-model requires RHOAI 3.5 or higher"
        exit 1
    fi
    if ! oc get crd inferenceservices.serving.kserve.io &>/dev/null; then
        print_error "KServe CRD inferenceservices.serving.kserve.io not found"
        exit 1
    fi
    require_dra_nodes
    detect_gpu_product
    ensure_demo_namespace
    apply_templates
    print_info "Freeing the GPU: removing exercise pods (single-GPU node)"
    delete_exercise_pods
    oc delete resourceclaim shared-gpu -n "$NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
    if ! oc get servingruntime vllm-cuda-runtime -n "$NAMESPACE" &>/dev/null; then
        if ! oc get template vllm-cuda-runtime-template -n redhat-ods-applications &>/dev/null; then
            print_error "Template vllm-cuda-runtime-template not found in redhat-ods-applications"
            exit 1
        fi
        print_step "Installing vLLM CUDA ServingRuntime from the RHOAI template..."
        oc process vllm-cuda-runtime-template -n redhat-ods-applications | oc apply -n "$NAMESPACE" -f - >/dev/null
    fi
    export NAMESPACE MODEL_NAME
    envsubst '${NAMESPACE} ${MODEL_NAME}' < "$MANIFESTS_DIR/inferenceservice-granite.yaml.tmpl" | oc apply -f -
    print_step "Waiting for $MODEL_NAME Ready (modelcar pull + vLLM start; up to 900s)..."
    if oc wait --for=condition=Ready "inferenceservice/$MODEL_NAME" -n "$NAMESPACE" --timeout=900s >/dev/null 2>&1; then
        print_success "InferenceService Ready: $(oc get inferenceservice "$MODEL_NAME" -n "$NAMESPACE" -o jsonpath='{.status.url}')"
        oc get resourceclaims -n "$NAMESPACE" \
            -o custom-columns=CLAIM:.metadata.name,DEVICE:.status.allocation.devices.results[0].device,RESERVED_FOR:.status.reservedFor[*].name
    else
        print_warning "Not Ready after 900s: oc describe isvc $MODEL_NAME -n $NAMESPACE; oc get resourceclaims -n $NAMESPACE"
        exit 1
    fi
}

show_status() {
    print_header "DRA GPU demo status"
    require_login
    echo "ClusterPolicy:"; oc get clusterpolicies.nvidia.com 2>&1 | head -3 || true
    echo; echo "GPUCluster / NVIDIADriver:"; oc get gpucluster,nvidiadriver 2>&1 | head -5 || true
    echo; echo "DRA nodes:"; oc get nodes -l "$DRA_NODE_LABEL" 2>&1 || true
    echo; echo "DeviceClasses:"; oc get deviceclass 2>&1 | grep -E 'NAME|nvidia' || true
    echo; echo "ResourceSlices (gpu.nvidia.com):"
    oc get resourceslices.resource.k8s.io --field-selector spec.driver=gpu.nvidia.com 2>&1 || true
    echo; echo "Operator pods:"; oc get pods -n "$GPU_OPERATOR_NS" -o wide 2>&1 || true
    echo; echo "Namespace $NAMESPACE:"
    oc get pods,resourceclaims,resourceclaimtemplates,inferenceservice -n "$NAMESPACE" 2>&1 || true
}

delete_demo() {
    print_header "Removing DRA GPU demo workloads from $NAMESPACE"
    require_login
    oc delete inferenceservice "$MODEL_NAME" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    oc delete servingruntime vllm-cuda-runtime -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    oc delete pod smi-a smi-b smi-impossible share-a share-b -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    oc delete resourceclaim shared-gpu -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    oc delete resourceclaimtemplate one-gpu impossible -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
    print_success "Demo workloads removed (namespace $NAMESPACE kept; use --purge to delete it)"
}

purge_demo() {
    print_header "Deleting namespace $NAMESPACE"
    require_login
    oc delete namespace "$NAMESPACE" --ignore-not-found
}

delete_stack() {
    print_header "Deleting GPUCluster + NVIDIADriver"
    require_login
    print_warning "Delete demo workloads first ($0 --delete); claims on these devices will be orphaned."
    oc delete gpucluster gpu-cluster --ignore-not-found
    oc delete nvidiadriver gpu-driver --ignore-not-found
    local elapsed=0 timeout=180 interval=10 left
    while [ $elapsed -lt $timeout ]; do
        left=$(oc get deviceclass -o name 2>/dev/null | grep 'nvidia.com' || true)
        if [ -z "$left" ]; then
            print_success "No nvidia DeviceClass remains"
            return 0
        fi
        sleep $interval
        elapsed=$((elapsed + interval))
        echo "Waiting for DeviceClasses to be removed... (${elapsed}s elapsed)"
    done
    print_warning "DeviceClasses still present: $left"
    return 1
}

################################################################################
# Main
################################################################################

[ "$DO_STATUS" = true ] && show_status
[ "$DO_DELETE" = true ] && delete_demo
[ "$DO_PURGE" = true ] && purge_demo
[ "$DO_DELETE_STACK" = true ] && delete_stack
[ "$DO_INSTALL_OPERATOR" = true ] && install_operator
[ "$DO_SETUP_STACK" = true ] && setup_stack
[ "$DO_EXERCISES" = true ] && run_exercises
[ "$DO_MODEL" = true ] && deploy_model
exit 0
