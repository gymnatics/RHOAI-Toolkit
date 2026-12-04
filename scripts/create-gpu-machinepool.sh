#!/bin/bash
################################################################################
# Create a GPU machine pool on ROSA (HCP or Classic)
#
# ROSA counterpart of create-gpu-machineset.sh. ROSA machine sets are managed by
# the service and cannot be modified directly; capacity is changed through machine
# pools (ROSA docs: Cluster administration, Ch.5 "Managing compute nodes using
# machine pools"). The instance type is fixed at creation, so an existing pool is
# never edited.
#
# Usage:
#   ./create-gpu-machinepool.sh --cluster rosa-hcp-test --instance-type g6e.2xlarge --replicas 1 --apply
#   ./create-gpu-machinepool.sh                     # interactive instance-type menu
#
# Options:
#   --cluster NAME         ROSA cluster name (default: ROSA_CLUSTER_NAME, else auto-detect)
#   --name NAME            Pool name (default: gpu-<instance type with . replaced by ->)
#   --instance-type TYPE   GPU instance type (e.g. g6e.2xlarge)
#   --replicas N           Fixed replica count (default: 0)
#   --autoscaling          Use autoscaling instead of --replicas
#   --min-replicas N       Autoscaling minimum
#   --max-replicas N       Autoscaling maximum
#   --no-taint             Do not add the nvidia.com/gpu=:NoSchedule taint
#   --labels k=v,k=v       Extra node labels (rhoai-toolkit/machinepool=<name> is always added)
#   --disk-size SIZE       Root disk size (passed to rosa as given)
#   --availability-zone AZ Availability zone
#   --subnet ID            Subnet ID
#   --spot                 Use spot instances (support on HCP is unconfirmed)
#   --apply                Run the rosa command without asking
#   -h, --help             Show this help
#
# Without --apply the command is printed; on a terminal you are asked to confirm,
# otherwise nothing is run.
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/utils/os-compat.sh"
source "$ROOT_DIR/lib/utils/platform-detect.sh"
source "$ROOT_DIR/lib/utils/rosa-cli.sh"
source "$ROOT_DIR/lib/functions/rosa.sh"

usage() {
    sed -n '/^# Usage:/,/^# otherwise nothing is run\./p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

CLI_CLUSTER=""
POOL_NAME=""
INSTANCE_TYPE=""
REPLICAS="0"
AUTOSCALE="no"
MIN_REPLICAS=""
MAX_REPLICAS=""
TAINT="yes"
LABELS=""
DISK_SIZE=""
AZ=""
SUBNET=""
SPOT=false
APPLY=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --cluster)           CLI_CLUSTER="${2:-}"; shift 2 ;;
        --name)              POOL_NAME="${2:-}"; shift 2 ;;
        --instance-type)     INSTANCE_TYPE="${2:-}"; shift 2 ;;
        --replicas)          REPLICAS="${2:-}"; shift 2 ;;
        --autoscaling)       AUTOSCALE="yes"; shift ;;
        --min-replicas)      MIN_REPLICAS="${2:-}"; shift 2 ;;
        --max-replicas)      MAX_REPLICAS="${2:-}"; shift 2 ;;
        --no-taint)          TAINT="no"; shift ;;
        --labels)            LABELS="${2:-}"; shift 2 ;;
        --disk-size)         DISK_SIZE="${2:-}"; shift 2 ;;
        --availability-zone) AZ="${2:-}"; shift 2 ;;
        --subnet)            SUBNET="${2:-}"; shift 2 ;;
        --spot)              SPOT=true; shift ;;
        --apply)             APPLY=true; shift ;;
        -h|--help)           usage; exit 0 ;;
        *)
            print_error "Unknown option: $1"
            echo "Use --help for usage information"
            exit 1
            ;;
    esac
done

# Instance types (same list as create-gpu-machineset.sh; kept here because that script runs on load)
GPU_TYPES=(
    "g6.xlarge|1x NVIDIA L4   | 4 vCPU  | 16 GB RAM"
    "g6.2xlarge|1x NVIDIA L4   | 8 vCPU  | 32 GB RAM"
    "g6.4xlarge|1x NVIDIA L4   | 16 vCPU | 64 GB RAM"
    "g6e.xlarge|1x NVIDIA L40S | 4 vCPU  | 16 GB RAM"
    "g6e.2xlarge|1x NVIDIA L40S | 8 vCPU  | 32 GB RAM"
    "g6e.4xlarge|1x NVIDIA L40S | 16 vCPU | 64 GB RAM"
    "p5.4xlarge|1x NVIDIA H100 | 16 vCPU | 256 GB RAM"
    "p5.48xlarge|8x NVIDIA H100 | 192 vCPU| 2048 GB RAM"
    "p5en.48xlarge|8x NVIDIA H200 | 192 vCPU| 2048 GB RAM"
)

print_header "Create GPU machine pool (ROSA)"

if [ -n "$CLI_CLUSTER" ]; then
    ROSA_CLUSTER_NAME="$CLI_CLUSTER"
fi

if [ -z "$INSTANCE_TYPE" ]; then
    echo "Select GPU instance type:"
    echo ""
    idx=1
    for entry in "${GPU_TYPES[@]}"; do
        printf "  %d) %-14s - %s\n" "$idx" "${entry%%|*}" "${entry#*|}"
        idx=$((idx + 1))
    done
    echo ""
    choice=""
    read -r -p "Enter choice [1-${#GPU_TYPES[@]}]: " choice || choice=""
    if ! echo "$choice" | grep -Eq '^[0-9]+$' || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#GPU_TYPES[@]}" ]; then
        print_error "Invalid choice"
        exit 1
    fi
    entry="${GPU_TYPES[$((choice - 1))]}"
    INSTANCE_TYPE="${entry%%|*}"
fi

if [ -z "$POOL_NAME" ]; then
    POOL_NAME="gpu-$(echo "$INSTANCE_TYPE" | tr '.' '-')"
fi

if ! echo "$REPLICAS" | grep -Eq '^[0-9]+$'; then
    print_error "--replicas must be a non-negative integer"
    exit 1
fi
if [ "$AUTOSCALE" = "yes" ]; then
    if ! echo "$MIN_REPLICAS" | grep -Eq '^[0-9]+$' || ! echo "$MAX_REPLICAS" | grep -Eq '^[0-9]+$'; then
        print_error "--autoscaling needs --min-replicas and --max-replicas (integers)"
        exit 1
    fi
fi

require_rosa_cli >/dev/null || exit 1
rosa_resolve_cluster "${CLI_CLUSTER:-}" || exit 1

print_info "ROSA cluster: $ROSA_CLUSTER_NAME (HCP: ${ROSA_CLUSTER_IS_HCP:-unknown})"
echo ""
echo "Existing machine pools (name, instance type, replicas, autoscaling, taints, gpu taint):"
rosa_mp_tsv | sed 's/^/  /'
echo ""

if [ "$TAINT" = "yes" ]; then
    rosa_preflight_new_tainted_pool || exit 1
fi

EXTRA=()
[ -n "$DISK_SIZE" ] && EXTRA+=(--disk-size "$DISK_SIZE")
[ -n "$AZ" ]        && EXTRA+=(--availability-zone "$AZ")
[ -n "$SUBNET" ]    && EXTRA+=(--subnet "$SUBNET")
if [ "$SPOT" = true ]; then
    print_warning "Spot instances on ROSA HCP machine pools are unconfirmed; passing --use-spot-instances to rosa as requested."
    EXTRA+=(--use-spot-instances)
fi

if [ "$APPLY" = true ]; then
    export ROSA_ASSUME_YES=true
fi

if [ "${#EXTRA[@]}" -gt 0 ]; then
    rosa_create_gpu_machinepool "$POOL_NAME" "$INSTANCE_TYPE" "$REPLICAS" "$AUTOSCALE" "$MIN_REPLICAS" "$MAX_REPLICAS" "$TAINT" "$LABELS" "${EXTRA[@]}" || exit 1
else
    rosa_create_gpu_machinepool "$POOL_NAME" "$INSTANCE_TYPE" "$REPLICAS" "$AUTOSCALE" "$MIN_REPLICAS" "$MAX_REPLICAS" "$TAINT" "$LABELS" || exit 1
fi

echo ""
print_header "Next steps"
echo "  1. Wait for the nodes (new pools start at the replica count you chose):"
echo "       oc get nodes -l rhoai-toolkit/machinepool=$POOL_NAME"
echo "  2. Create the GPU ClusterPolicy once GPU nodes exist (NVIDIA GPU operator):"
echo "       oc apply -f $ROOT_DIR/lib/manifests/operators/gpu-clusterpolicy.yaml"
echo "  3. Expose the GPU product to the dashboard with a hardware profile:"
echo "       $ROOT_DIR/lib/manifests/templates/hardwareprofile-gpu-product.yaml.tmpl"
echo "  Scale later: scripts/manage-gpu-nodes.sh start|stop --rosa-cluster $ROSA_CLUSTER_NAME"
