#!/bin/bash
################################################################################
# ROSA CLI helpers (read-only)
################################################################################
# Only runs: rosa whoami | list | describe | version. Every call is wrapped in
# timeout_cmd. Requires: rosa, jq.
#
# Usage:
#   source "$SCRIPT_DIR/lib/utils/rosa-cli.sh"
#   require_rosa_cli || exit 1
#   rosa_resolve_cluster [name]     # sets ROSA_CLUSTER_NAME, ROSA_CLUSTER_IS_HCP
#   rosa_mp_tsv                     # name, type, replicas, autoscaling, taints, gpu
################################################################################

_ROSA_CLI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! type timeout_cmd >/dev/null 2>&1; then
    # os-compat.sh reads QUIET / OS_COMPAT_LOADED without defaults (breaks under set -u)
    QUIET="${QUIET:-}"
    OS_COMPAT_LOADED="${OS_COMPAT_LOADED:-}"
    # shellcheck disable=SC1091
    source "$_ROSA_CLI_DIR/os-compat.sh"
fi

ROSA_CLUSTER_NAME="${ROSA_CLUSTER_NAME:-}"
ROSA_CLUSTER_IS_HCP="${ROSA_CLUSTER_IS_HCP:-}"

# Verify rosa + jq are present and logged in. Prints whoami on success.
require_rosa_cli() {
    if ! command -v rosa >/dev/null 2>&1; then
        echo "rosa CLI not found. Install it from https://console.redhat.com/openshift/downloads" >&2
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo "jq not found. Install jq (brew install jq / dnf install jq)." >&2
        return 1
    fi
    local out
    if ! out=$(timeout_cmd "${ROSA_TIMEOUT:-60}" rosa whoami 2>&1); then
        echo "rosa is not logged in. Run: rosa login --use-auth-code" >&2
        return 1
    fi
    echo "$out"
}

# Normalise a URL for comparison: strip trailing "/" and ":443"
_rosa_norm_url() {
    local u="${1:-}"
    u="${u%/}"
    u="${u%:443}"
    echo "$u"
}

# rosa_resolve_cluster [name]
rosa_resolve_cluster() {
    local name="${1:-${ROSA_CLUSTER_NAME:-}}"

    if [ -z "$name" ]; then
        local list_json
        list_json=$(timeout_cmd "${ROSA_TIMEOUT:-60}" rosa list clusters --all -o json 2>/dev/null) || list_json=""
        if [ -z "$list_json" ]; then
            list_json=$(timeout_cmd "${ROSA_TIMEOUT:-60}" rosa list clusters -o json 2>/dev/null) || list_json=""
        fi
        if [ -z "$list_json" ]; then
            echo "Could not list ROSA clusters. Pass the cluster name (--cluster <name> or ROSA_CLUSTER_NAME)." >&2
            return 1
        fi

        local cid matches count
        cid=$(oc get clusterversion version -o jsonpath='{.spec.clusterID}' 2>/dev/null) || cid=""
        matches=""
        if [ -n "$cid" ]; then
            matches=$(echo "$list_json" | jq -r --arg id "$cid" '.[] | select(.external_id == $id) | .name' 2>/dev/null) || matches=""
        fi
        if [ -z "$matches" ]; then
            local server
            server=$(_rosa_norm_url "$(oc whoami --show-server 2>/dev/null)") || server=""
            if [ -n "$server" ]; then
                matches=$(echo "$list_json" | jq -r '.[] | [(.api.url // ""), .name] | @tsv' 2>/dev/null | while IFS="$(printf '\t')" read -r url n; do
                    url="${url%/}"
                    url="${url%:443}"
                    [ "$url" = "$server" ] && echo "$n"
                done) || matches=""
            fi
        fi
        count=0
        [ -n "$matches" ] && count=$(echo "$matches" | grep -c .)
        if [ "$count" -ne 1 ]; then
            echo "Could not uniquely identify the ROSA cluster ($count matches). Pass the cluster name (--cluster <name> or ROSA_CLUSTER_NAME)." >&2
            return 1
        fi
        name="$matches"
    fi

    ROSA_CLUSTER_NAME="$name"
    export ROSA_CLUSTER_NAME

    local desc hcp
    desc=$(timeout_cmd "${ROSA_TIMEOUT:-60}" rosa describe cluster -c "$name" -o json 2>/dev/null) || desc=""
    hcp=$(echo "$desc" | jq -r '.hypershift.enabled // false' 2>/dev/null) || hcp=""
    [ -z "$hcp" ] && hcp="false"
    ROSA_CLUSTER_IS_HCP="$hcp"
    export ROSA_CLUSTER_IS_HCP

    if type is_rosa_hcp_cluster >/dev/null 2>&1; then
        if [ "$hcp" = "true" ] && ! is_rosa_hcp_cluster; then
            echo "Warning: rosa reports an HCP cluster but in-cluster detection disagrees (TOOLKIT_PLATFORM override?)" >&2
        elif [ "$hcp" != "true" ] && is_rosa_hcp_cluster; then
            echo "Warning: in-cluster detection reports ROSA HCP but rosa describe says it is not" >&2
        fi
    fi
    return 0
}

rosa_list_machinepools_json() {
    local name="${1:-${ROSA_CLUSTER_NAME:-}}"
    timeout_cmd "${ROSA_TIMEOUT:-60}" rosa list machinepools -c "$name" -o json 2>/dev/null
}

# TSV: name, instance_type, replicas, autoscaling(min-max or -), taint_count, has_gpu_taint
# Handles classic (.instance_type, .autoscaling.min_replicas) and HCP
# (.aws_node_pool.instance_type, .autoscaling.min_replica) JSON.
rosa_mp_tsv() {
    local json="${1:-}"
    [ -z "$json" ] && json=$(rosa_list_machinepools_json "${2:-}") || true
    [ -z "$json" ] && return 0
    echo "$json" | jq -r '.[] | [
        .id,
        (.instance_type // .aws_node_pool.instance_type // "-"),
        ((.replicas // 0) | tostring),
        (if .autoscaling then
            (((.autoscaling.min_replicas // .autoscaling.min_replica // 0) | tostring) + "-" + ((.autoscaling.max_replicas // .autoscaling.max_replica // 0) | tostring))
         else "-" end),
        ((.taints // []) | length | tostring),
        (if ((.taints // []) | map(select((.key // "") | test("nvidia|gpu"; "i"))) | length) > 0 then "true" else "false" end)
    ] | @tsv'
}

# Number of machine pools without taints
rosa_untainted_pool_count() {
    local json="${1:-}"
    [ -z "$json" ] && json=$(rosa_list_machinepools_json) || true
    [ -z "$json" ] && { echo 0; return 0; }
    echo "$json" | jq -r '[.[] | select(((.taints // []) | length) == 0)] | length'
}

# Succeeds if some untainted pool has min replicas (or fixed replicas) >= n
rosa_untainted_pool_with_min_replicas() {
    local n="${1:-1}" json="${2:-}"
    [ -z "$json" ] && json=$(rosa_list_machinepools_json) || true
    [ -z "$json" ] && return 1
    echo "$json" | jq -e --argjson n "$n" '[.[]
        | select(((.taints // []) | length) == 0)
        | select(((.autoscaling.min_replicas // .autoscaling.min_replica // .replicas // 0)) >= $n)] | length > 0' >/dev/null 2>&1
}

# Succeeds if an identity provider with the given name exists
rosa_idp_exists() {
    local idp="${1:-}" name="${2:-${ROSA_CLUSTER_NAME:-}}"
    [ -z "$idp" ] && return 1
    timeout_cmd "${ROSA_TIMEOUT:-60}" rosa list idps -c "$name" -o json 2>/dev/null \
        | jq -e --arg n "$idp" '[.[] | select(.name == $n)] | length > 0' >/dev/null 2>&1
}
