#!/bin/bash
################################################################################
# Platform Detection Utility (self-managed OCP vs ROSA / hosted control planes)
################################################################################
# Read-only: the only cluster call is `oc get infrastructure cluster`.
# Safe under `set -euo pipefail` and bash 3.2.
#
# Platforms: rosa-hcp | rosa-classic | hcp-other | ocp-aws | ocp-other | unknown
#
# Usage:
#   source "$SCRIPT_DIR/lib/utils/platform-detect.sh"
#   detect_platform >/dev/null     # once, in the parent shell (fills the cache)
#   if is_rosa_cluster; then
#       # ROSA-specific behaviour
#   fi
#
# Override: TOOLKIT_PLATFORM=<platform> (or `ocp` as alias for ocp-other), or
#   platform_set_override <platform|auto>
################################################################################

# One oc call returns: topology|platform type|red-hat-clustertype tag
PLATFORM_INFRA_JSONPATH='{.status.controlPlaneTopology}|{.status.platformStatus.type}|{.status.platformStatus.aws.resourceTags[?(@.key=="red-hat-clustertype")].value}'
export PLATFORM_INFRA_JSONPATH

TOOLKIT_PLATFORM_DETECTED="${TOOLKIT_PLATFORM_DETECTED:-}"

# UNVERIFIED placeholder: treats the AWS resource tag red-hat-clustertype=rosa
# as the ROSA Classic signal. Replace once a reliable in-cluster signal is confirmed.
_rosa_classic_signal() {
    [ "${1:-}" = "rosa" ]
}

# Pure function: platform_from_fields <topology> <type> <tag>
platform_from_fields() {
    local topology="${1:-}"
    local ptype="${2:-}"
    local tag="${3:-}"

    if [ "$topology" = "External" ]; then
        if [ "$ptype" = "AWS" ]; then
            echo "rosa-hcp"
        else
            echo "hcp-other"
        fi
    elif _rosa_classic_signal "$tag"; then
        echo "rosa-classic"
    elif [ "$ptype" = "AWS" ]; then
        echo "ocp-aws"
    elif [ -n "$ptype" ]; then
        echo "ocp-other"
    else
        echo "unknown"
    fi
}

_platform_valid() {
    case "${1:-}" in
        rosa-hcp|rosa-classic|hcp-other|ocp-aws|ocp-other|unknown) return 0 ;;
        *) return 1 ;;
    esac
}

# Echo the platform. Honours TOOLKIT_PLATFORM, otherwise detects once and caches.
detect_platform() {
    if [ -n "${TOOLKIT_PLATFORM:-}" ]; then
        local ov="$TOOLKIT_PLATFORM"
        [ "$ov" = "ocp" ] && ov="ocp-other"
        if _platform_valid "$ov"; then
            echo "$ov"
            return 0
        fi
        echo "Invalid TOOLKIT_PLATFORM='${TOOLKIT_PLATFORM}' (valid: rosa-hcp, rosa-classic, hcp-other, ocp-aws, ocp, ocp-other, unknown)" >&2
        return 1
    fi

    if [ -n "${TOOLKIT_PLATFORM_DETECTED:-}" ]; then
        echo "$TOOLKIT_PLATFORM_DETECTED"
        return 0
    fi

    local raw="" topology="" ptype="" tag=""
    raw=$(oc get infrastructure cluster -o jsonpath="$PLATFORM_INFRA_JSONPATH" 2>/dev/null) || true
    IFS='|' read -r topology ptype tag <<EOF_FIELDS || true
$raw
EOF_FIELDS

    TOOLKIT_PLATFORM_DETECTED=$(platform_from_fields "$topology" "$ptype" "$tag")
    export TOOLKIT_PLATFORM_DETECTED
    echo "$TOOLKIT_PLATFORM_DETECTED"
}

# Predicates (all false for unknown)
is_hcp_cluster() {
    local p
    p=$(detect_platform 2>/dev/null) || return 1
    case "$p" in rosa-hcp|hcp-other) return 0 ;; *) return 1 ;; esac
}

is_rosa_cluster() {
    local p
    p=$(detect_platform 2>/dev/null) || return 1
    case "$p" in rosa-*) return 0 ;; *) return 1 ;; esac
}

is_rosa_hcp_cluster() {
    local p
    p=$(detect_platform 2>/dev/null) || return 1
    [ "$p" = "rosa-hcp" ]
}

# platform_set_override <platform|auto>
platform_set_override() {
    local v="${1:-}"
    if [ "$v" = "auto" ]; then
        unset TOOLKIT_PLATFORM
        return 0
    fi
    [ "$v" = "ocp" ] && v="ocp-other"
    if _platform_valid "$v"; then
        TOOLKIT_PLATFORM="$v"
        export TOOLKIT_PLATFORM
        return 0
    fi
    echo "Invalid platform '${1:-}' (valid: rosa-hcp, rosa-classic, hcp-other, ocp-aws, ocp, ocp-other, unknown, auto)" >&2
    return 1
}

# One human-readable line
platform_describe() {
    local p src="detected"
    p=$(detect_platform 2>/dev/null) || p="invalid override"
    [ -n "${TOOLKIT_PLATFORM:-}" ] && src="override"
    case "$p" in
        rosa-hcp)     echo "ROSA with hosted control planes (HCP) [$src]" ;;
        rosa-classic) echo "ROSA Classic [$src]" ;;
        hcp-other)    echo "Hosted control plane cluster (non-AWS) [$src]" ;;
        ocp-aws)      echo "Self-managed OpenShift on AWS [$src]" ;;
        ocp-other)    echo "Self-managed OpenShift (non-AWS) [$src]" ;;
        *)            echo "Unknown platform [$src]" ;;
    esac
}
