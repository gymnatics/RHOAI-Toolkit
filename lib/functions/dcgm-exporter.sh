#!/bin/bash
################################################################################
# dcgm-exporter pin helpers (RHAI-139289 / TRK-036)
#
# GPU Operator 26.7.x ships dcgm-exporter 4.9.x, which renames DCGM metrics.
# RHOAI 3.5 and 3.6 GPU dashboards still query the old names and show no data
# (RHAI-139289 is not fixed in 3.6.0).
# Workaround: pin spec.dcgmExporter on the ClusterPolicy to a 4.8.x exporter.
#
# The pin is OPT-IN for installers (ensure_dcgm_exporter_pin only warns unless
# DCGM_EXPORTER_PIN=true). scripts/fix-dcgm-exporter-metrics.sh applies it.
################################################################################

_DCGM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$_DCGM_LIB_DIR/lib/utils/colors.sh"

DCGM_EXPORTER_PIN="${DCGM_EXPORTER_PIN:-false}"
DCGM_EXPORTER_PIN_REPOSITORY="${DCGM_EXPORTER_PIN_REPOSITORY:-nvcr.io/nvidia/k8s}"
DCGM_EXPORTER_PIN_IMAGE="${DCGM_EXPORTER_PIN_IMAGE:-dcgm-exporter}"
DCGM_EXPORTER_PIN_VERSION="${DCGM_EXPORTER_PIN_VERSION:-4.6.1-4.8.4-distroless}"
DCGM_EXPORTER_PIN_MIN_EXPORTER="${DCGM_EXPORTER_PIN_MIN_EXPORTER:-4.9.0}"
DCGM_EXPORTER_DRY_RUN="${DCGM_EXPORTER_DRY_RUN:-false}"
DCGM_GPU_OPERATOR_NS="${DCGM_GPU_OPERATOR_NS:-nvidia-gpu-operator}"

# Exporter version from an image ref: repo/dcgm-exporter:<dcgm>-<exporter>-<flavour>[@sha256:...]
dcgm_exporter_version_from_image() {
    local img="${1%%@*}" tag
    case "$img" in *:*) ;; *) return 0 ;; esac
    tag="${img##*:}"
    case "$tag" in */*) return 0 ;; esac
    echo "$tag" | cut -d- -f2
}

# True when $1 >= $2 (version sort)
dcgm_ver_ge() {
    [ -n "$1" ] && [ -n "$2" ] || return 1
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" = "$2" ]
}

# dcgm-exporter image the installed GPU Operator CSV deploys by default
dcgm_operator_default_image() {
    oc get csv -n "$DCGM_GPU_OPERATOR_NS" -o json 2>/dev/null | jq -r '
        [.items[] | select(.metadata.name | startswith("gpu-operator-certified"))][0]
        | .spec.relatedImages[]? | select(.name == "dcgm-exporter-image") | .image' 2>/dev/null | head -n 1
}

dcgm_list_clusterpolicies() {
    oc get clusterpolicies.nvidia.com \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null
}

# repository|image|version currently set on the ClusterPolicy ("||" when unset)
dcgm_current_override() {
    oc get clusterpolicies.nvidia.com "$1" \
        -o jsonpath='{.spec.dcgmExporter.repository}|{.spec.dcgmExporter.image}|{.spec.dcgmExporter.version}' 2>/dev/null
}

_dcgm_pin_value() {
    echo "${DCGM_EXPORTER_PIN_REPOSITORY}|${DCGM_EXPORTER_PIN_IMAGE}|${DCGM_EXPORTER_PIN_VERSION}"
}

# rc 0 when the operator default exporter is >= DCGM_EXPORTER_PIN_MIN_EXPORTER
dcgm_pin_needed() {
    local img ver
    img=$(dcgm_operator_default_image)
    ver=$(dcgm_exporter_version_from_image "$img")
    dcgm_ver_ge "$ver" "$DCGM_EXPORTER_PIN_MIN_EXPORTER"
}

_dcgm_gpucluster_hint() {
    local gc
    gc=$(oc get gpuclusters.nvidia.com -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    if [ -n "$gc" ]; then
        print_warning "GPUCluster found ($(echo "$gc" | tr '\n' ' ')): patch spec.dcgmExporter (repository, image, version) manually with oc patch gpucluster <name>"
    fi
}

_dcgm_patch() {
    # $1 = ClusterPolicy name, $2 = patch file
    if [ "$DCGM_EXPORTER_DRY_RUN" = "true" ]; then
        print_info "[dry-run] would patch clusterpolicies.nvidia.com/$1 with:"
        cat "$2"
        return 0
    fi
    oc patch clusterpolicies.nvidia.com "$1" --type merge --patch-file "$2"
}

_dcgm_followup() {
    [ "$DCGM_EXPORTER_DRY_RUN" = "true" ] && return 0
    echo ""
    print_info "Follow-up:"
    echo "  oc get pods -n $DCGM_GPU_OPERATOR_NS -l app=nvidia-dcgm-exporter"
    echo "  scripts/deploy-dashboards.sh --dashboard dcgm"
}

# dcgm_exporter_pin_apply [--force]
dcgm_exporter_pin_apply() {
    local force=false cps cp cur rc=0 tmp changed=false needed=false img ver
    [ "${1:-}" = "--force" ] && force=true

    cps=$(dcgm_list_clusterpolicies)
    if [ -z "$cps" ]; then
        print_info "No ClusterPolicy found; nothing to do"
        _dcgm_gpucluster_hint
        return 0
    fi

    img=$(dcgm_operator_default_image)
    ver=$(dcgm_exporter_version_from_image "$img")
    dcgm_ver_ge "$ver" "$DCGM_EXPORTER_PIN_MIN_EXPORTER" && needed=true

    for cp in $cps; do
        cur=$(dcgm_current_override "$cp")
        if [ "$cur" = "$(_dcgm_pin_value)" ]; then
            print_info "ClusterPolicy $cp: dcgm-exporter already pinned ($DCGM_EXPORTER_PIN_VERSION)"
        elif [ -z "$cur" ] || [ "$cur" = "||" ]; then
            if [ "$needed" = "true" ] || [ "$force" = "true" ]; then
                tmp=$(mktemp)
                export DCGM_EXPORTER_PIN_REPOSITORY DCGM_EXPORTER_PIN_IMAGE DCGM_EXPORTER_PIN_VERSION
                envsubst '${DCGM_EXPORTER_PIN_REPOSITORY} ${DCGM_EXPORTER_PIN_IMAGE} ${DCGM_EXPORTER_PIN_VERSION}' \
                    < "$_DCGM_LIB_DIR/lib/manifests/operators/dcgm-exporter-pin-patch.json.tmpl" > "$tmp"
                if _dcgm_patch "$cp" "$tmp"; then
                    [ "$DCGM_EXPORTER_DRY_RUN" = "true" ] || print_success "Pinned $cp: dcgm-exporter -> ${DCGM_EXPORTER_PIN_REPOSITORY}/${DCGM_EXPORTER_PIN_IMAGE}:${DCGM_EXPORTER_PIN_VERSION} (RHAI-139289)"
                    changed=true
                else
                    print_error "Failed to patch ClusterPolicy $cp"
                    rc=1
                fi
                rm -f "$tmp"
            else
                print_info "ClusterPolicy $cp: pin not needed (operator default exporter ${ver:-unknown} < $DCGM_EXPORTER_PIN_MIN_EXPORTER)"
            fi
        else
            if [ "$force" = "true" ]; then
                tmp=$(mktemp)
                export DCGM_EXPORTER_PIN_REPOSITORY DCGM_EXPORTER_PIN_IMAGE DCGM_EXPORTER_PIN_VERSION
                envsubst '${DCGM_EXPORTER_PIN_REPOSITORY} ${DCGM_EXPORTER_PIN_IMAGE} ${DCGM_EXPORTER_PIN_VERSION}' \
                    < "$_DCGM_LIB_DIR/lib/manifests/operators/dcgm-exporter-pin-patch.json.tmpl" > "$tmp"
                if _dcgm_patch "$cp" "$tmp"; then
                    [ "$DCGM_EXPORTER_DRY_RUN" = "true" ] || print_success "Pinned $cp (overrode custom $cur): dcgm-exporter -> ${DCGM_EXPORTER_PIN_REPOSITORY}/${DCGM_EXPORTER_PIN_IMAGE}:${DCGM_EXPORTER_PIN_VERSION}"
                    changed=true
                else
                    print_error "Failed to patch ClusterPolicy $cp"
                    rc=1
                fi
                rm -f "$tmp"
            else
                print_warning "ClusterPolicy $cp has a custom dcgmExporter override ($cur); skipping (use --force to replace)"
            fi
        fi
    done
    [ "$changed" = "true" ] && _dcgm_followup
    return $rc
}

# dcgm_exporter_pin_revert [--force]
dcgm_exporter_pin_revert() {
    local force=false cps cp cur rc=0 changed=false
    [ "${1:-}" = "--force" ] && force=true

    cps=$(dcgm_list_clusterpolicies)
    if [ -z "$cps" ]; then
        print_info "No ClusterPolicy found; nothing to do"
        _dcgm_gpucluster_hint
        return 0
    fi

    for cp in $cps; do
        cur=$(dcgm_current_override "$cp")
        if [ -z "$cur" ] || [ "$cur" = "||" ]; then
            print_info "ClusterPolicy $cp: not pinned"
        elif [ "$cur" = "$(_dcgm_pin_value)" ] || [ "$force" = "true" ]; then
            if _dcgm_patch "$cp" "$_DCGM_LIB_DIR/lib/manifests/operators/dcgm-exporter-unpin-patch.json"; then
                [ "$DCGM_EXPORTER_DRY_RUN" = "true" ] || print_success "Unpinned $cp: dcgm-exporter back to the GPU Operator default"
                changed=true
            else
                print_error "Failed to patch ClusterPolicy $cp"
                rc=1
            fi
        else
            print_warning "ClusterPolicy $cp has a custom dcgmExporter override ($cur); skipping (use --force to clear)"
        fi
    done
    [ "$changed" = "true" ] && _dcgm_followup
    return $rc
}

dcgm_exporter_pin_status() {
    local cps cp cur img ver needed="no"
    img=$(dcgm_operator_default_image)
    ver=$(dcgm_exporter_version_from_image "$img")
    dcgm_ver_ge "$ver" "$DCGM_EXPORTER_PIN_MIN_EXPORTER" && needed="yes"
    echo "GPU Operator default dcgm-exporter image: ${img:-unknown}"
    echo "Default exporter version: ${ver:-unknown} (pin needed: $needed, threshold $DCGM_EXPORTER_PIN_MIN_EXPORTER)"

    cps=$(dcgm_list_clusterpolicies)
    if [ -z "$cps" ]; then
        print_info "No ClusterPolicy found; nothing to do"
        _dcgm_gpucluster_hint
        return 0
    fi
    for cp in $cps; do
        cur=$(dcgm_current_override "$cp")
        if [ "$cur" = "$(_dcgm_pin_value)" ]; then
            print_success "ClusterPolicy $cp: already pinned ($DCGM_EXPORTER_PIN_VERSION)"
        elif [ -z "$cur" ] || [ "$cur" = "||" ]; then
            print_info "ClusterPolicy $cp: not pinned (operator default)"
        else
            print_warning "ClusterPolicy $cp: custom override ($cur)"
        fi
    done
    return 0
}

# Installer hook: never fatal. Warns (and prints the fix) unless DCGM_EXPORTER_PIN=true.
ensure_dcgm_exporter_pin() {
    local img ver cp cur unpinned=""
    img=$(dcgm_operator_default_image)
    ver=$(dcgm_exporter_version_from_image "$img")

    if ! dcgm_ver_ge "$ver" "$DCGM_EXPORTER_PIN_MIN_EXPORTER"; then
        print_info "dcgm-exporter ${ver:-unknown}: DCGM metric names match RHOAI dashboards (no pin needed)"
        return 0
    fi

    local cps
    cps=$(dcgm_list_clusterpolicies)
    if [ -z "$cps" ]; then
        print_info "dcgm-exporter ${ver}: no ClusterPolicy yet; re-run scripts/fix-dcgm-exporter-metrics.sh --status after it is created"
        return 0
    fi

    for cp in $cps; do
        cur=$(dcgm_current_override "$cp")
        if [ "$cur" != "$(_dcgm_pin_value)" ]; then
            unpinned="$unpinned $cp"
        fi
    done
    if [ -z "$unpinned" ]; then
        print_info "dcgm-exporter already pinned ($DCGM_EXPORTER_PIN_VERSION)"
        return 0
    fi

    if [ "$DCGM_EXPORTER_PIN" = "true" ]; then
        dcgm_exporter_pin_apply || print_warning "dcgm-exporter pin failed; run scripts/fix-dcgm-exporter-metrics.sh"
    else
        print_warning "GPU Operator default dcgm-exporter $ver renames DCGM metrics; RHOAI 3.5 and 3.6 GPU dashboards will show no data (RHAI-139289, unfixed in 3.6.0). To pin: scripts/fix-dcgm-exporter-metrics.sh (or set DCGM_EXPORTER_PIN=true)"
    fi
    return 0
}
