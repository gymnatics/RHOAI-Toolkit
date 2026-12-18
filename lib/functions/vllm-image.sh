#!/bin/bash
################################################################################
# RHOAI-bundled vLLM image resolver (TRK-121)
#
# Resolution order for resolve_rhoai_vllm_image <accel> [variant]:
#   1. RHOAI_VLLM_IMAGE_<ACCEL> env override
#   2. RHOAI_VLLM_IMAGE (cuda only)
#   3. relatedImages of the Succeeded rhods-operator CSV
#   4. image of the RHOAI-shipped ServingRuntime Template
#   5. defaults in lib/manifests/defaults/vllm-images.conf
# Functions always return 0; diagnostics go to stderr.
################################################################################

_VLLM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$_VLLM_LIB_DIR/lib/utils/colors.sh"
source "$_VLLM_LIB_DIR/lib/utils/os-compat.sh" 2>/dev/null || true
source "$_VLLM_LIB_DIR/lib/utils/rhoai-version.sh" 2>/dev/null || true

VLLM_DEFAULTS_FILE="$_VLLM_LIB_DIR/lib/manifests/defaults/vllm-images.conf"
VLLM_FALLBACK_DISPLAY="Red Hat vLLM (RHOAI-bundled)"

_vllm_upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

# Value of a KEY from the defaults file
_vllm_default_value() {
    [ -f "$VLLM_DEFAULTS_FILE" ] || return 0
    grep "^$1=" "$VLLM_DEFAULTS_FILE" 2>/dev/null | head -n 1 | cut -d= -f2-
}

_vllm_template_name() {
    case "$1" in
        cuda) echo vllm-cuda-runtime-template ;;
        cpu) echo vllm-cpu-x86-runtime-template ;;
        cpu_pz) echo vllm-cpu-runtime-template ;;
        rocm) echo vllm-rocm-runtime-template ;;
        gaudi) echo vllm-gaudi-runtime-template ;;
        spyre) echo vllm-spyre-x86-runtime-template ;;
        omni_cuda) echo vllm-omni-cuda-runtime-template ;;
        *) echo "" ;;
    esac
}

_vllm_have_cluster_tools() { command -v oc >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; }

_vllm_csv_image() {  # <accel> <variant>
    local accel="$1" variant="${2:-}" keyre pathre
    _vllm_have_cluster_tools || return 0
    keyre="^rhaii?s?_vllm_${accel}"
    [ -n "$variant" ] && keyre="${keyre}_${variant}"
    keyre="${keyre}_image\$"
    pathre="/vllm-$(printf '%s' "$accel" | tr '_' '-')-rhel9[@:]"
    oc get csv -n redhat-ods-operator -o json --request-timeout=10s 2>/dev/null | \
        jq -r --arg k "$keyre" --arg p "$pathre" '
            [.items[]? | select((.metadata.name // "") | startswith("rhods-operator"))
                       | select(.status.phase == "Succeeded")
                       | (.spec.relatedImages // [])] | add // []
            | (map(select(.name | test($k))) | .[0].image) //
              (map(select(.image // "" | test($p))) | .[0].image) // empty' 2>/dev/null | head -n 1
}

_vllm_template_json() {  # <accel>
    local tpl
    tpl="$(_vllm_template_name "$1")"
    [ -n "$tpl" ] && _vllm_have_cluster_tools || return 0
    oc get template "$tpl" -n redhat-ods-applications -o json --request-timeout=10s 2>/dev/null || true
}

# resolve_rhoai_vllm_image <accel> [variant]
# Sets RHOAI_VLLM_RESOLVED_IMAGE and RHOAI_VLLM_IMAGE_SOURCE (env|csv|template|default)
resolve_rhoai_vllm_image() {
    local accel="${1:-cuda}" variant="${2:-}" up ov img
    up="$(_vllm_upper "$accel")"
    RHOAI_VLLM_RESOLVED_IMAGE=""
    RHOAI_VLLM_IMAGE_SOURCE=""
    eval "ov=\"\${RHOAI_VLLM_IMAGE_${up}:-}\""
    if [ -z "$ov" ] && [ "$accel" = "cuda" ]; then ov="${RHOAI_VLLM_IMAGE:-}"; fi
    if [ -n "$ov" ]; then
        RHOAI_VLLM_RESOLVED_IMAGE="$ov"; RHOAI_VLLM_IMAGE_SOURCE="env"; return 0
    fi
    img="$(_vllm_csv_image "$accel" "$variant" 2>/dev/null)"
    if [ -n "$img" ]; then
        RHOAI_VLLM_RESOLVED_IMAGE="$img"; RHOAI_VLLM_IMAGE_SOURCE="csv"; return 0
    fi
    img="$(_vllm_template_json "$accel" 2>/dev/null | jq -r '.objects[0].spec.containers[0].image // empty' 2>/dev/null | head -n 1)"
    if [ -n "$img" ]; then
        RHOAI_VLLM_RESOLVED_IMAGE="$img"; RHOAI_VLLM_IMAGE_SOURCE="template"; return 0
    fi
    RHOAI_VLLM_RESOLVED_IMAGE="$(_vllm_default_value "RHOAI_VLLM_DEFAULT_${up}")"
    RHOAI_VLLM_IMAGE_SOURCE="default"
    return 0
}

# get_rhoai_vllm_image <accel> [variant] -> exactly one line on stdout
get_rhoai_vllm_image() {
    resolve_rhoai_vllm_image "$@" >/dev/null 2>&1
    printf '%s\n' "$RHOAI_VLLM_RESOLVED_IMAGE"
    return 0
}

# resolve_rhoai_vllm_runtime_labels <accel>
# Exports VLLM_TEMPLATE_NAME, VLLM_TEMPLATE_DISPLAY_NAME, VLLM_RUNTIME_DISPLAY_NAME, VLLM_RUNTIME_VERSION
resolve_rhoai_vllm_runtime_labels() {
    local accel="${1:-cuda}" json tn td rd rv
    tn="$(_vllm_template_name "$accel")"
    td="$VLLM_FALLBACK_DISPLAY"; rd="$VLLM_FALLBACK_DISPLAY"; rv=""
    json="$(_vllm_template_json "$accel" 2>/dev/null)"
    if [ -n "$json" ]; then
        local v
        v="$(printf '%s' "$json" | jq -r '.metadata.annotations["openshift.io/display-name"] // empty' 2>/dev/null | head -n 1)"
        [ -n "$v" ] && td="$v"
        v="$(printf '%s' "$json" | jq -r '.objects[0].metadata.annotations["openshift.io/display-name"] // empty' 2>/dev/null | head -n 1)"
        [ -n "$v" ] && rd="$v"
        v="$(printf '%s' "$json" | jq -r '.objects[0].metadata.annotations["opendatahub.io/runtime-version"] // empty' 2>/dev/null | head -n 1)"
        [ -n "$v" ] && rv="$v"
    fi
    export VLLM_TEMPLATE_NAME="$tn" VLLM_TEMPLATE_DISPLAY_NAME="$td" \
           VLLM_RUNTIME_DISPLAY_NAME="$rd" VLLM_RUNTIME_VERSION="$rv"
    return 0
}

# rhoai_vllm_prepare_render <accel>: export VLLM_IMAGE + label vars for envsubst
rhoai_vllm_prepare_render() {
    local accel="${1:-cuda}"
    resolve_rhoai_vllm_image "$accel" >/dev/null 2>&1
    resolve_rhoai_vllm_runtime_labels "$accel" >/dev/null 2>&1
    export VLLM_IMAGE="$RHOAI_VLLM_RESOLVED_IMAGE"
    echo "vLLM image: $VLLM_IMAGE (source: $RHOAI_VLLM_IMAGE_SOURCE)" >&2
    return 0
}

# rhoai_vllm_community_or_bundled <accel> <community_var_name> [mode]
# mode "available" (default): bundled on RHOAI 3.6+ or when RHOAI ships the image
#   (source env|csv|template) - e.g. omni.
# mode "version": bundled only on RHOAI 3.6+ or with an explicit env override - e.g.
#   gemma4, whose 3.5 bundled cuda image exists but cannot serve the model.
# Otherwise the community image named by <community_var_name> in the defaults file.
rhoai_vllm_community_or_bundled() {
    local accel="${1:-cuda}" cvar="${2:-}" mode="${3:-available}" use_bundled=false
    resolve_rhoai_vllm_image "$accel" >/dev/null 2>&1
    if type is_rhoai_36_or_higher >/dev/null 2>&1 && is_rhoai_36_or_higher 2>/dev/null; then
        use_bundled=true
    fi
    case "$mode:$RHOAI_VLLM_IMAGE_SOURCE" in
        *:env|available:csv|available:template) use_bundled=true ;;
    esac
    if [ "$use_bundled" = true ]; then
        rhoai_vllm_prepare_render "$accel"
        return 0
    fi
    export VLLM_IMAGE
    VLLM_IMAGE="$(_vllm_default_value "$cvar")"
    export VLLM_TEMPLATE_NAME="" VLLM_TEMPLATE_DISPLAY_NAME="vLLM Community Runtime" \
           VLLM_RUNTIME_DISPLAY_NAME="vLLM Community Runtime" VLLM_RUNTIME_VERSION=""
    echo "vLLM image: $VLLM_IMAGE (source: community)" >&2
    return 0
}

# apply_vllm_image_component <kustomize_dir> <model.yaml>
# Adds the vllm-image kustomize Component (image JSON patch) to a working copy of a
# MaaS model dir when the model needs an explicit image: CPU models always, CUDA models
# only with RHOAI_VLLM_IMAGE[_CUDA] set (otherwise RHOAI's LLMInferenceServiceConfig
# supplies the image). Models without the accelerator annotation (simulators) are untouched.
apply_vllm_image_component() {
    local dir="$1" model="$2" accel ov
    [ -f "$model" ] && [ -f "$dir/kustomization.yaml" ] || return 0
    accel="$(grep -E '^[[:space:]]+rhoai-toolkit/vllm-accelerator:' "$model" 2>/dev/null | head -n 1 | awk '{print $2}')"
    [ -n "$accel" ] || return 0
    ov="${RHOAI_VLLM_IMAGE_CUDA:-${RHOAI_VLLM_IMAGE:-}}"
    if [ "$accel" = "cuda" ] && [ -z "$ov" ]; then
        print_info "vLLM image: supplied by RHOAI LLMInferenceServiceConfig" >&2
        return 0
    fi
    resolve_rhoai_vllm_image "$accel" >/dev/null 2>&1
    export VLLM_IMAGE="$RHOAI_VLLM_RESOLVED_IMAGE"
    mkdir -p "$dir/components"
    cp -r "$_VLLM_LIB_DIR/lib/manifests/maas/components/vllm-image" "$dir/components/vllm-image"
    envsubst '${VLLM_IMAGE}' < "$dir/components/vllm-image/image-patch.yaml.tmpl" \
        > "$dir/components/vllm-image/image-patch.yaml"
    rm -f "$dir/components/vllm-image/image-patch.yaml.tmpl"
    printf '\ncomponents:\n  - components/vllm-image\n' >> "$dir/kustomization.yaml"
    print_info "vLLM image: $VLLM_IMAGE (source: $RHOAI_VLLM_IMAGE_SOURCE)" >&2
    return 0
}

# apply_rhoai_vllm_runtime <name> <namespace> <accel>
# Renders the RHOAI-bundled vLLM ServingRuntime with the resolved image and applies it
# in place (oc apply; never deletes, so running workloads keep their runtime).
apply_rhoai_vllm_runtime() {
    local name="$1" ns="$2" accel="${3:-cuda}"
    rhoai_vllm_prepare_render "$accel"
    NAME="$name" SHM_SIZE=2Gi DISPLAY="$VLLM_RUNTIME_DISPLAY_NAME" \
        envsubst '${NAME} ${DISPLAY} ${SHM_SIZE} ${VLLM_IMAGE} ${VLLM_TEMPLATE_NAME} ${VLLM_TEMPLATE_DISPLAY_NAME} ${VLLM_RUNTIME_DISPLAY_NAME} ${VLLM_RUNTIME_VERSION}' \
        < "$_VLLM_LIB_DIR/lib/manifests/templates/servingruntime-vllm-redhat.yaml.tmpl" \
        | oc apply -n "$ns" -f -
}

# Print RHOAI_VLLM_DEFAULT_* lines from the live CSV (to refresh the defaults file)
print_rhoai_vllm_defaults() {
    local pair accel up img
    for pair in cuda omni_cuda rocm spyre cpu cpu_pz gaudi; do
        accel="$pair"; up="$(_vllm_upper "$accel")"
        img="$(_vllm_csv_image "$accel" "" 2>/dev/null)"
        [ -n "$img" ] && printf 'RHOAI_VLLM_DEFAULT_%s=%s\n' "$up" "$img"
    done
    return 0
}
