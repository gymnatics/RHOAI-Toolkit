#!/bin/bash
################################################################################
# hardware-profile.sh — HardwareProfile helpers for model deployments
################################################################################
# Provides:
#   ensure_hardware_profile <name>              — create default-profile / gpu-profile in
#                                                 redhat-ods-applications if missing
#   hardware_profile_rv <name>                  — echo the profile resourceVersion (or nothing)
#   resolve_model_hardware_profile <cpu|gpu> <target_ns>
#                                               — ensure the profile and export HW_PROFILE_NAME,
#                                                 HW_PROFILE_NS, HW_PROFILE_RV
#
# Models carry three annotations (name, namespace, resource-version); render the third from
# ${HW_PROFILE_RV}. Use default-profile for CPU models and gpu-profile for GPU models: the
# RHOAI webhook adds the profile's nodeSelector/tolerations and missing resources, so a GPU
# profile on a CPU model would pull it onto GPU scheduling.
#
# Usage:
#   source "$ROOT_DIR/lib/functions/hardware-profile.sh"
#   ensure_hardware_profile default-profile
#   export HW_PROFILE_RV="$(hardware_profile_rv default-profile)"
################################################################################

_HWP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$_HWP_LIB_DIR/lib/utils/colors.sh" 2>/dev/null || true
source "$_HWP_LIB_DIR/lib/utils/common.sh" 2>/dev/null || true

HW_PROFILE_NAMESPACE="redhat-ods-applications"

# Create the profile if it does not exist. Returns 0 when it exists or was created.
# Usage: ensure_hardware_profile <default-profile|gpu-profile>
ensure_hardware_profile() {
    local name="${1:?profile name required}" manifest
    if oc get hardwareprofile "$name" -n "$HW_PROFILE_NAMESPACE" &>/dev/null; then
        return 0
    fi
    case "$name" in
        gpu-profile)     manifest="$_HWP_LIB_DIR/lib/manifests/rhoai/hardware-profile-gpu.yaml" ;;
        default-profile) manifest="$_HWP_LIB_DIR/lib/manifests/rhoai/hardware-profile-default.yaml" ;;
        *)
            print_warning "HardwareProfile '$name' not found in $HW_PROFILE_NAMESPACE and the toolkit has no manifest for it" 2>/dev/null || true
            return 1
            ;;
    esac
    print_step "Creating HardwareProfile '$name' in $HW_PROFILE_NAMESPACE..." 2>/dev/null || true
    if ! oc apply -f "$manifest" >/dev/null; then
        print_warning "Could not create HardwareProfile '$name'" 2>/dev/null || true
        return 1
    fi
    return 0
}

# Echo the resourceVersion of a profile (empty when it does not exist).
# Usage: hardware_profile_rv <name>
hardware_profile_rv() {
    local name="${1:?profile name required}"
    oc get hardwareprofile "$name" -n "$HW_PROFILE_NAMESPACE" \
        -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true
}

# Pick the profile for a model class, make sure it exists, and export its coordinates.
# Usage: resolve_model_hardware_profile <cpu|gpu> <target_ns>
resolve_model_hardware_profile() {
    local kind="${1:?cpu or gpu required}" target_ns="${2:-}" name sched kueue
    case "$kind" in
        cpu) name="default-profile" ;;
        gpu) name="gpu-profile" ;;
        *) echo "resolve_model_hardware_profile: expected cpu or gpu, got '$kind'" >&2; return 1 ;;
    esac
    ensure_hardware_profile "$name" || return 1
    export HW_PROFILE_NAME="$name"
    export HW_PROFILE_NS="$HW_PROFILE_NAMESPACE"
    export HW_PROFILE_RV
    HW_PROFILE_RV="$(hardware_profile_rv "$name")"

    if [ -n "$target_ns" ]; then
        kueue=$(oc get namespace "$target_ns" -o jsonpath='{.metadata.labels.kueue\.openshift\.io/managed}' 2>/dev/null || true)
        sched=$(oc get hardwareprofile "$name" -n "$HW_PROFILE_NAMESPACE" -o jsonpath='{.spec.scheduling.type}' 2>/dev/null || true)
        if [ "$kueue" = "true" ] && [ -n "$sched" ]; then
            print_warning "Namespace $target_ns is Kueue-managed and '$name' has scheduling ($sched); the webhook adds its nodeSelector/tolerations on top of Kueue" 2>/dev/null || true
        fi
    fi
    return 0
}
