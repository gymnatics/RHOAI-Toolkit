#!/bin/bash
################################################################################
# manage-gpu-nodes.sh
#
# Stop/start the underlying AWS EC2 instances behind GPU MachineSets directly,
# instead of scaling the MachineSet to 0/N (which DELETES the Machine and
# EC2 instance, then provisions a brand-new one from scratch on scale-up).
#
# Why this matters: `oc scale machineset --replicas=0` (what
# setup-node-scheduler.sh and the node-scheduler CronJobs do) is fine for
# regular virtualized workers, but for GPU nodes -- especially bare metal
# types like g4dn.metal -- scaling back up means a full fresh boot: PXE/
# hardware allocation, RHCOS ignition, cluster join, NFD discovery, GPU
# Operator driver/toolkit reinitialization, etc. That can take 15-30+
# minutes and, if the node belongs to a custom MachineConfigPool, can
# trigger unrelated MCO churn.
#
# AWS EC2 stop/start instead preserves the EBS root volume, instance ID,
# and node identity -- on start, the same node rejoins in a couple of
# minutes with all prior state (kubelet certs, GPU driver install, etc.)
# intact. No Machine deletion/recreation, no MCO involvement at all.
#
# CAVEATS:
#   - Any LOCAL INSTANCE-STORE (ephemeral NVMe) data is wiped on stop --
#     this only affects ephemeral scratch storage, not the EBS root volume.
#   - Some older/specialized bare metal instance types historically could
#     not be stopped (only rebooted or terminated) due to Nitro hardware
#     allocation guarantees. This script surfaces the AWS API error
#     verbatim if a stop/start call is rejected for that reason.
#   - This script talks to AWS directly (via the `aws` CLI you already
#     have configured), NOT through the OpenShift Machine API. The Machine
#     object is left completely alone -- only the EC2 instance's power
#     state changes.
#
# Usage:
#   ./scripts/manage-gpu-nodes.sh status                       # show state of all GPU nodes
#   ./scripts/manage-gpu-nodes.sh stop                          # stop all GPU instances (all *gpu* MachineSets)
#   ./scripts/manage-gpu-nodes.sh start                         # start all GPU instances, wait for Ready
#   ./scripts/manage-gpu-nodes.sh start --machineset <name>      # only that MachineSet's machines
#   ./scripts/manage-gpu-nodes.sh stop --no-wait                 # fire-and-forget, don't block
#   ./scripts/manage-gpu-nodes.sh start --timeout 900             # cap the Ready-wait at 900s
#   ./scripts/manage-gpu-nodes.sh cleanup                       # delete stale pods holding GPUs after a restart
#   ./scripts/manage-gpu-nodes.sh start --profile rhoai-35       # use the AWS profile for THIS cluster's account
#   ./scripts/manage-gpu-nodes.sh start --retry-minutes 30       # keep retrying InsufficientInstanceCapacity
#
# AWS credentials must belong to the account that hosts the cluster (sandbox/RHDP
# clusters each have their own). Keep one named profile per cluster
# (`aws configure --profile <name>`) and pass --profile (or set AWS_PROFILE).
# The cluster's Machine API credentials cannot be used: they lack ec2:StartInstances.
#
# ROSA MODE (--rosa-cluster <name>, or auto when a ROSA cluster is detected):
#   ROSA has no hibernation or shut-down feature for nodes (ROSA classic
#   architecture 4 - Tutorials, section 15.1.1.8.4), so the EC2 stop/start path above
#   must NOT be used; aws is not called at all. GPU "stop" and "start" are machine
#   pool replica changes through `rosa edit machinepool --replicas N`, which DELETES and
#   re-creates nodes (ROSA docs, Cluster administration, Ch.5: nodes may be replaced
#   at any time). Autoscaling pools are refused (change --min-replicas/--max-replicas).
#   Target pools: --machinepool <name>, else pools with an nvidia.com/gpu taint or
#   "gpu" in the name. stop remembers each pool's replica count in
#   ${XDG_STATE_HOME:-$HOME/.local/state}/rhoai-toolkit/rosa-gpu-pools-<cluster>.tsv
#   and start restores it (--replicas N overrides; default 1 if nothing was saved).
#   ./scripts/manage-gpu-nodes.sh status --rosa-cluster my-cluster
#   ./scripts/manage-gpu-nodes.sh stop   --rosa-cluster my-cluster
#   ./scripts/manage-gpu-nodes.sh start  --rosa-cluster my-cluster [--machinepool gpu-g6e-2xlarge] [--replicas 2]
################################################################################

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh" 2>/dev/null || {
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
}
print_header()  { echo ""; echo -e "${BLUE}== $1 ==${NC}"; }
print_step()    { echo -e "${YELLOW}-> $*${NC}"; }
print_success() { echo -e "${GREEN}[OK] $*${NC}"; }
print_info()    { echo -e "${CYAN}[INFO] $*${NC}"; }
print_warning() { echo -e "${YELLOW}[WARN] $*${NC}"; }
print_error()   { echo -e "${RED}[ERROR] $*${NC}"; }

usage() {
    sed -n '2,/^####/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

ACTION="${1:-}"
shift || true

MACHINESET_FILTER=""
WAIT=true
TIMEOUT=1800
RETRY_MINUTES=0
ROSA_CLUSTER_ARG=""
MACHINEPOOL_FILTER=""
REPLICAS_OVERRIDE=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --machineset)  MACHINESET_FILTER="$2"; shift 2 ;;
        --no-wait)     WAIT=false; shift ;;
        --timeout)     TIMEOUT="$2"; shift 2 ;;
        --profile)     export AWS_PROFILE="$2"; shift 2 ;;
        --retry-minutes) RETRY_MINUTES="$2"; shift 2 ;;
        --rosa-cluster)  ROSA_CLUSTER_ARG="$2"; shift 2 ;;
        --machinepool)   MACHINEPOOL_FILTER="$2"; shift 2 ;;
        --replicas)      REPLICAS_OVERRIDE="$2"; shift 2 ;;
        -h|--help)     usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

if [[ "$ACTION" != "status" && "$ACTION" != "stop" && "$ACTION" != "start" && "$ACTION" != "cleanup" ]]; then
    usage
    exit 1
fi

for bin in oc jq; do
    if ! command -v "$bin" &>/dev/null; then
        print_error "'$bin' CLI not found. Please install it first."
        exit 1
    fi
done
if ! oc whoami &>/dev/null; then
    print_error "Not logged in to OpenShift. Run 'oc login' first."
    exit 1
fi

# Platform: ROSA clusters use machine pool replicas, never EC2 stop/start
ROSA_MODE=false
if [ -f "$ROOT_DIR/lib/utils/platform-detect.sh" ]; then
    source "$ROOT_DIR/lib/utils/platform-detect.sh"
    detect_platform >/dev/null || true
    is_rosa_cluster && ROSA_MODE=true
fi
[ -n "$ROSA_CLUSTER_ARG" ] && ROSA_MODE=true

if [ "$ROSA_MODE" = true ]; then
    source "$ROOT_DIR/lib/utils/rosa-cli.sh"
    source "$ROOT_DIR/lib/functions/rosa.sh"
    if [ "$ACTION" != "cleanup" ]; then
        require_rosa_cli >/dev/null || exit 1
        rosa_resolve_cluster "$ROSA_CLUSTER_ARG" || exit 1
    fi
else
    if ! command -v aws &>/dev/null; then
        print_error "'aws' CLI not found. Please install it first."
        exit 1
    fi
    if [ "$ACTION" != "cleanup" ] && ! aws sts get-caller-identity &>/dev/null; then
        print_error "AWS CLI is not authenticated${AWS_PROFILE:+ (profile $AWS_PROFILE)}. Configure credentials for the account hosting this cluster: aws configure --profile <name>, then --profile <name>."
        exit 1
    fi
fi

################################################################################
# Discover target Machines: those in MachineSets matching the filter
# (default: any MachineSet with "gpu" in its name -- same convention used
# by lib/manifests/node-scheduler/scale-script-configmap.yaml).
################################################################################
get_target_machinesets() {
    if [ -n "$MACHINESET_FILTER" ]; then
        echo "$MACHINESET_FILTER"
    else
        oc get machinesets -n openshift-machine-api -o jsonpath='{.items[*].metadata.name}' 2>/dev/null \
            | tr ' ' '\n' | grep -i gpu || true
    fi
}

# Returns TSV: machineset<TAB>machine<TAB>instanceId<TAB>az<TAB>region
get_target_machines() {
    local ms
    for ms in $(get_target_machinesets); do
        oc get machines -n openshift-machine-api \
            -l "machine.openshift.io/cluster-api-machineset=${ms}" \
            -o json 2>/dev/null | jq -r --arg ms "$ms" '
                .items[] | select(.spec.providerID != null) |
                (.spec.providerID | split("/")) as $p |
                [$ms, .metadata.name, $p[-1], $p[-2], .spec.providerSpec.value.placement.region] | @tsv
            '
    done
}

get_region() {
    oc get machines -n openshift-machine-api -o jsonpath='{.items[0].spec.providerSpec.value.placement.region}' 2>/dev/null
}

instance_state() {
    local instance_id="$1" region="$2"
    aws ec2 describe-instances --region "$region" --instance-ids "$instance_id" \
        --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null
}

node_for_instance() {
    local instance_id="$1"
    oc get nodes -o json 2>/dev/null | jq -r --arg id "$instance_id" \
        '.items[] | select(.spec.providerID | endswith($id)) | .metadata.name'
}

################################################################################
# status
################################################################################
do_status() {
    print_header "GPU Node Status (AWS instance power state, not just OpenShift)"
    local region
    region=$(get_region)
    printf "%-45s %-22s %-20s %-14s %-10s\n" "MACHINESET" "MACHINE" "NODE" "INSTANCE" "AWS-STATE"
    local found=false
    while IFS=$'\t' read -r ms machine instance_id az mregion; do
        [ -z "$machine" ] && continue
        found=true
        local r="${mregion:-$region}"
        local state node ready
        state=$(instance_state "$instance_id" "$r")
        node=$(node_for_instance "$instance_id")
        if [ -n "$node" ]; then
            ready=$(oc get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
            [ "$ready" = "True" ] && node="$node (Ready)" || node="$node (NotReady)"
        else
            node="(no Node - not joined)"
        fi
        printf "%-45s %-22s %-20s %-14s %-10s\n" "$ms" "$machine" "$node" "$instance_id" "${state:-unknown}"
    done < <(get_target_machines)
    if [ "$found" = false ]; then
        print_warning "No GPU MachineSets found (looked for MachineSets with 'gpu' in the name; use --machineset to target a specific one)"
    fi
}

################################################################################
# stop
################################################################################
do_stop() {
    print_header "Stopping GPU EC2 instances (Machine objects are left intact)"
    local any=false
    while IFS=$'\t' read -r ms machine instance_id az mregion; do
        [ -z "$machine" ] && continue
        any=true
        local r="${mregion:-$(get_region)}"
        local state
        state=$(instance_state "$instance_id" "$r")
        if [ "$state" = "stopped" ] || [ "$state" = "stopping" ]; then
            print_info "$machine ($instance_id) already $state, skipping"
            continue
        fi
        if [ "$state" != "running" ]; then
            print_warning "$machine ($instance_id) is '$state' (not running), skipping"
            continue
        fi
        print_step "Stopping $machine ($instance_id) in $r..."
        if aws ec2 stop-instances --region "$r" --instance-ids "$instance_id" --output text 2>&1 | sed 's/^/    /'; then
            print_success "Stop requested for $instance_id"
        else
            print_error "Failed to stop $instance_id -- see AWS error above (some bare metal types cannot be stopped, only terminated)"
        fi
    done < <(get_target_machines)

    if [ "$any" = false ]; then
        print_warning "No matching GPU machines found."
        return
    fi

    if [ "$WAIT" = true ]; then
        print_step "Waiting for instances to report 'stopped' (timeout ${TIMEOUT}s)..."
        local elapsed=0
        while [ $elapsed -lt "$TIMEOUT" ]; do
            local all_stopped=true
            while IFS=$'\t' read -r ms machine instance_id az mregion; do
                [ -z "$machine" ] && continue
                local r="${mregion:-$(get_region)}"
                local state
                state=$(instance_state "$instance_id" "$r")
                [ "$state" != "stopped" ] && all_stopped=false
            done < <(get_target_machines)
            [ "$all_stopped" = true ] && { print_success "All targeted instances are stopped"; return; }
            sleep 15
            elapsed=$((elapsed + 15))
            echo "   ...waited ${elapsed}s"
        done
        print_warning "Timeout waiting for all instances to stop (check 'status')"
    fi
}

################################################################################
# cleanup: pods left behind by the stop (ContainerStatusUnknown / Unknown / Failed)
# on GPU nodes keep their nvidia.com/gpu request, so the replacement pods stay
# Pending with "Insufficient nvidia.com/gpu". Their controllers recreate them.
################################################################################
cleanup_stale_gpu_pods() {
    local nodes
    nodes=$(oc get nodes -l nvidia.com/gpu.present=true -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
    [ -z "$nodes" ] && return 0
    local stale
    stale=$(oc get pods -A -o json 2>/dev/null | jq -r --arg nodes " $nodes " '
        .items[] | select(.spec.nodeName != null) | .spec.nodeName as $n
        | select($nodes | contains(" " + $n + " "))
        | select(.status.phase == "Unknown" or .status.phase == "Failed"
                 or any(.status.containerStatuses[]?, .status.initContainerStatuses[]?;
                        .state.terminated.reason == "ContainerStatusUnknown"))
        | select(.metadata.ownerReferences != null)
        | "\(.metadata.namespace) \(.metadata.name)"')
    if [ -z "$stale" ]; then
        print_info "No stale pods on GPU nodes"
        return 0
    fi
    print_step "Deleting stale pods on GPU nodes (they still hold GPU requests; controllers recreate them)..."
    while read -r ns pod; do
        [ -z "$pod" ] && continue
        oc delete pod "$pod" -n "$ns" --wait=false 2>/dev/null && echo "    deleted $ns/$pod"
    done <<< "$stale"
}

################################################################################
# start
################################################################################
do_start() {
    print_header "Starting GPU EC2 instances (same Machine/Node identity as before stop)"
    local any=false
    declare -a started_ids=()
    declare -a failed_ids=()
    while IFS=$'\t' read -r ms machine instance_id az mregion; do
        [ -z "$machine" ] && continue
        any=true
        local r="${mregion:-$(get_region)}"
        local state
        state=$(instance_state "$instance_id" "$r")
        if [ "$state" = "running" ] || [ "$state" = "pending" ]; then
            print_info "$machine ($instance_id) already $state, skipping"
            continue
        fi
        if [ "$state" != "stopped" ]; then
            print_warning "$machine ($instance_id) is '$state' (not stopped) -- if this is 'terminated' or the instance is missing entirely, the Machine was deleted and needs a fresh MachineSet scale-up instead (see scripts/create-gpu-machineset.sh), not start-instances."
            continue
        fi
        print_step "Starting $machine ($instance_id) in $r..."
        if aws ec2 start-instances --region "$r" --instance-ids "$instance_id" --output text 2>&1 | sed 's/^/    /'; then
            print_success "Start requested for $instance_id"
            started_ids+=("$instance_id:$r")
        else
            print_error "Failed to start $instance_id -- see AWS error above"
            failed_ids+=("$instance_id:$r:$machine")
        fi
    done < <(get_target_machines)

    # AWS often has no capacity for an instance type in one AZ for a while; retry if asked
    if [ ${#failed_ids[@]} -gt 0 ] && [ "${RETRY_MINUTES:-0}" -gt 0 ]; then
        local deadline=$(( $(date +%s) + RETRY_MINUTES * 60 )) entry
        print_step "Retrying ${#failed_ids[@]} instance(s) every 60s for up to ${RETRY_MINUTES} min..."
        while [ ${#failed_ids[@]} -gt 0 ] && [ "$(date +%s)" -lt "$deadline" ]; do
            sleep 60
            local still=()
            for entry in "${failed_ids[@]}"; do
                local fid="${entry%%:*}" rest="${entry#*:}"; local fr="${rest%%:*}"
                if aws ec2 start-instances --region "$fr" --instance-ids "$fid" >/dev/null 2>&1; then
                    print_success "Start requested for $fid (retry)"; started_ids+=("$fid:$fr")
                else
                    still+=("$entry")
                fi
            done
            failed_ids=("${still[@]+"${still[@]}"}")
        done
    fi
    if [ ${#failed_ids[@]} -gt 0 ]; then
        print_warning "${#failed_ids[@]} instance(s) could NOT be started (usually InsufficientInstanceCapacity in that AZ):"
        for entry in "${failed_ids[@]}"; do echo "    ${entry##*:} (${entry%%:*})"; done
        print_info "Retry later, or rerun with --retry-minutes 30"
    fi

    if [ "$any" = false ]; then
        print_warning "No matching GPU machines found."
        return
    fi

    if [ "$WAIT" = true ] && [ ${#started_ids[@]} -gt 0 ]; then
        print_step "Waiting for instances to report AWS state 'running' (timeout ${TIMEOUT}s)..."
        local elapsed=0
        while [ $elapsed -lt "$TIMEOUT" ]; do
            local all_running=true
            local pair
            for pair in "${started_ids[@]}"; do
                local id="${pair%%:*}" r="${pair##*:}"
                local state
                state=$(instance_state "$id" "$r")
                [ "$state" != "running" ] && all_running=false
            done
            [ "$all_running" = true ] && break
            sleep 15
            elapsed=$((elapsed + 15))
            echo "   ...waited ${elapsed}s (AWS instance state)"
        done

        print_step "Waiting for the corresponding Node(s) to report Ready (timeout ${TIMEOUT}s)..."
        elapsed=0
        while [ $elapsed -lt "$TIMEOUT" ]; do
            local all_ready=true
            local pair
            for pair in "${started_ids[@]}"; do
                local id="${pair%%:*}"
                local node ready
                node=$(node_for_instance "$id")
                if [ -z "$node" ]; then
                    all_ready=false
                    continue
                fi
                ready=$(oc get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
                [ "$ready" != "True" ] && all_ready=false
            done
            if [ "$all_ready" = true ]; then
                print_success "All started nodes are Ready"
                cleanup_stale_gpu_pods
                return
            fi
            sleep 15
            elapsed=$((elapsed + 15))
            echo "   ...waited ${elapsed}s (Node Ready)"
        done
        print_warning "Timeout waiting for Nodes to become Ready (check 'status'; this can take longer for bare metal on first boot after a long stop)"
    fi
}

# The AWS credentials must belong to the cluster's account, or every instance looks missing.
verify_aws_account() {
    local first id region
    first=$(get_target_machines | head -1)
    [ -z "$first" ] && return 0
    id=$(echo "$first" | cut -f3); region=$(echo "$first" | cut -f5); region="${region:-$(get_region)}"
    if ! aws ec2 describe-instances --region "$region" --instance-ids "$id" &>/dev/null; then
        print_error "AWS credentials${AWS_PROFILE:+ (profile $AWS_PROFILE)} for account $(aws sts get-caller-identity --query Account --output text 2>/dev/null) cannot see instance $id of this cluster."
        print_error "Use credentials for the cluster's own AWS account: aws configure --profile <name>; then rerun with --profile <name>."
        exit 1
    fi
}

################################################################################
# ROSA mode: machine pool replicas (no aws calls, no EC2 stop/start)
################################################################################
ROSA_STATE_FILE=""
rosa_state_file() {
    [ -n "$ROSA_STATE_FILE" ] && return 0
    ROSA_STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/rhoai-toolkit/rosa-gpu-pools-${ROSA_CLUSTER_NAME}.tsv"
}

# TSV: pool<TAB>replicas<TAB>autoscaling(true|false)<TAB>toolkit-label(true|false)
rosa_target_pools() {
    local json
    json=$(rosa_list_machinepools_json) || json=""
    if [ -z "$json" ]; then
        print_error "Could not list machine pools for '$ROSA_CLUSTER_NAME'"
        return 1
    fi
    echo "$json" | jq -r --arg want "$MACHINEPOOL_FILTER" '.[]
        | select(if $want != "" then .id == $want
                 else ((((.taints // []) | map(select(.key == "nvidia.com/gpu")) | length) > 0) or (.id | test("gpu"; "i"))) end)
        | [.id, ((.replicas // 0) | tostring), (if .autoscaling then "true" else "false" end),
           (if (((.labels // {})["rhoai-toolkit/machinepool"] // "") == .id) then "true" else "false" end)]
        | @tsv'
}

rosa_saved_replicas() {
    rosa_state_file
    [ -f "$ROSA_STATE_FILE" ] || return 0
    awk -F'\t' -v p="$1" '$1 == p { print $2 }' "$ROSA_STATE_FILE" | tail -1
}

rosa_save_replicas() {
    local pool="$1" n="$2" dir tmp
    rosa_state_file
    dir=$(dirname "$ROSA_STATE_FILE")
    (umask 077; mkdir -p "$dir") || return 1
    tmp="${ROSA_STATE_FILE}.tmp.$$"
    if [ -f "$ROSA_STATE_FILE" ]; then
        awk -F'\t' -v p="$pool" '$1 != p' "$ROSA_STATE_FILE" > "$tmp" || true
    else
        : > "$tmp"
    fi
    printf '%s\t%s\n' "$pool" "$n" >> "$tmp"
    mv "$tmp" "$ROSA_STATE_FILE"
}

rosa_do_status() {
    print_header "GPU machine pools on ROSA cluster $ROSA_CLUSTER_NAME"
    echo "Pools (name, instance type, replicas, autoscaling, taints, gpu taint):"
    rosa_mp_tsv | sed 's/^/  /'
    local pools pool replicas auto labeled
    pools=$(rosa_target_pools) || return 1
    if [ -z "$pools" ]; then
        print_warning "No GPU machine pools found (nvidia.com/gpu taint or 'gpu' in the name; use --machinepool <name>)"
        return 0
    fi
    while IFS=$'\t' read -r pool replicas auto labeled; do
        [ -z "$pool" ] && continue
        echo ""
        print_info "Pool $pool: replicas=$replicas autoscaling=$auto"
        oc get nodes -l "rhoai-toolkit/machinepool=${pool}" 2>/dev/null || true
    done <<< "$pools"
}

rosa_do_stop() {
    print_header "Scaling GPU machine pools to 0 on $ROSA_CLUSTER_NAME (ROSA has no node hibernation; nodes are deleted)"
    local pools pool replicas auto labeled failed=0
    pools=$(rosa_target_pools) || return 1
    if [ -z "$pools" ]; then
        print_warning "No GPU machine pools found."
        return 0
    fi
    while IFS=$'\t' read -r pool replicas auto labeled; do
        [ -z "$pool" ] && continue
        if [ "$auto" = "true" ]; then
            print_error "Pool '$pool' uses autoscaling; refusing. Change the range: rosa edit machinepool -c $ROSA_CLUSTER_NAME $pool --min-replicas N --max-replicas M"
            failed=1
            continue
        fi
        if [ "$replicas" -gt 0 ] 2>/dev/null; then
            rosa_save_replicas "$pool" "$replicas" || print_warning "Could not save replica count for '$pool'"
        fi
        rosa_scale_machinepool "$pool" 0 || failed=1
    done <<< "$pools"
    rosa_state_file
    [ -f "$ROSA_STATE_FILE" ] && print_info "Saved replica counts: $ROSA_STATE_FILE"
    return $failed
}

# Poll until the pool has $2 replicas. Labelled pools: Ready nodes via oc; others: rosa describe.
rosa_wait_pool() {
    local pool="$1" want="$2" labeled="$3" elapsed=0 have
    print_step "Waiting for pool $pool to reach $want replica(s) (timeout ${TIMEOUT}s)..."
    while [ $elapsed -lt "$TIMEOUT" ]; do
        if [ "$labeled" = "true" ]; then
            have=$(oc get nodes -l "rhoai-toolkit/machinepool=${pool}" -o json 2>/dev/null \
                | jq -r '[.items[] | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length' 2>/dev/null) || have=0
        else
            have=$(timeout_cmd "${ROSA_TIMEOUT:-60}" rosa describe machinepool -c "$ROSA_CLUSTER_NAME" "$pool" -o json 2>/dev/null \
                | jq -r '(.status.current_replicas // .current_replicas // 0)' 2>/dev/null) || have=0
        fi
        [ -z "$have" ] && have=0
        if [ "$have" -ge "$want" ] 2>/dev/null; then
            print_success "Pool $pool has $have of $want replica(s)"
            return 0
        fi
        sleep 15
        elapsed=$((elapsed + 15))
        echo "   ...waited ${elapsed}s ($have of $want)"
    done
    print_warning "Timeout waiting for pool $pool (check 'status')"
    return 1
}

rosa_do_start() {
    print_header "Scaling GPU machine pools up on $ROSA_CLUSTER_NAME (new nodes are provisioned; GPU driver init takes a while)"
    if [ -n "$REPLICAS_OVERRIDE" ] && ! echo "$REPLICAS_OVERRIDE" | grep -Eq '^[0-9]+$'; then
        print_error "--replicas must be a non-negative integer"
        return 1
    fi
    local pools pool replicas auto labeled n saved failed=0
    local waits=""
    pools=$(rosa_target_pools) || return 1
    if [ -z "$pools" ]; then
        print_warning "No GPU machine pools found."
        return 0
    fi
    while IFS=$'\t' read -r pool replicas auto labeled; do
        [ -z "$pool" ] && continue
        if [ "$auto" = "true" ]; then
            print_error "Pool '$pool' uses autoscaling; refusing. Change the range: rosa edit machinepool -c $ROSA_CLUSTER_NAME $pool --min-replicas N --max-replicas M"
            failed=1
            continue
        fi
        if [ -n "$REPLICAS_OVERRIDE" ]; then
            n="$REPLICAS_OVERRIDE"
        else
            saved=$(rosa_saved_replicas "$pool")
            n="${saved:-1}"
        fi
        if rosa_scale_machinepool "$pool" "$n"; then
            waits="${waits}${pool}"$'\t'"${n}"$'\t'"${labeled}"$'\n'
        else
            failed=1
        fi
    done <<< "$pools"

    if [ "$WAIT" = true ] && [ -n "$waits" ]; then
        local wpool wn wl
        while IFS=$'\t' read -r wpool wn wl; do
            [ -z "$wpool" ] && continue
            [ "$wn" -gt 0 ] 2>/dev/null || continue
            rosa_wait_pool "$wpool" "$wn" "$wl" || failed=1
        done <<< "$waits"
    fi
    return $failed
}

if [ "$ROSA_MODE" = true ]; then
    case "$ACTION" in
        status)  rosa_do_status; exit $? ;;
        stop)    rosa_do_stop; exit $? ;;
        start)   rosa_do_start; exit $? ;;
        cleanup) cleanup_stale_gpu_pods; exit 0 ;;
    esac
fi

[ "$ACTION" != "cleanup" ] && verify_aws_account

case "$ACTION" in
    status) do_status ;;
    stop)   do_stop ;;
    start)  do_start ;;
    cleanup) cleanup_stale_gpu_pods ;;
esac
