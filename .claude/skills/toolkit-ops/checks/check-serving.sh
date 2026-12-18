#!/bin/bash
################################################################################
# check-serving.sh -- model serving health (read-only)
#
# Usage: check-serving.sh [-n NAMESPACE] [--probe] [--json] [--quiet] [--timeout N]
#   -n       limit to one namespace (default: all)
#   --probe  GET /v1/models on each model through the API-server service proxy
#            (`oc get --raw .../services/<scheme>:<svc>:<port>/proxy/v1/models`): read-only, no pods
#
# Checks InferenceService (v1beta1) and LLMInferenceService (v1alpha1): Ready, URL, predictor pods,
# and the three hardware-profile annotations the dashboard needs (Critical Gotchas in TOOLKIT-CONTEXT).
################################################################################
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
ops_parse_common_flags "$@"
NS_ARGS=(-A); PROBE=false
set -- "${OPS_ARGS[@]}"
while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NS_ARGS=(-n "$2"); shift 2 ;;
        --probe) PROBE=true; shift ;;
        *) shift ;;
    esac
done

ops_section "Model serving checks"
ops_require_cluster || { ops_summary; exit 1; }

probe() {  # ns svc port scheme
    local out
    out="$(timeout_cmd "$OPS_TIMEOUT" oc get --raw "/api/v1/namespaces/$1/services/$4:$2:$3/proxy/v1/models" 2>/dev/null)"
    echo "$out" | jq -r '[.data[]?.id] | join(",")' 2>/dev/null
}

check_kind() {
    local kind="$1" short="$2"
    local items
    items="$(k get "$kind" "${NS_ARGS[@]}" -o json | jq -c '.items[]?')"
    if [ -z "$items" ]; then
        record serving "$short" INFO "No ${kind}s"
        return
    fi
    while read -r it; do
        local ns name id ready msg url hwp
        ns="$(echo "$it" | jq -r .metadata.namespace)"; name="$(echo "$it" | jq -r .metadata.name)"
        id="$short:$ns/$name"
        ready="$(echo "$it" | jq -r '[.status.conditions[]? | select(.type=="Ready")][0].status // "Unknown"')"
        msg="$(echo "$it" | jq -r '[.status.conditions[]? | select(.status!="True")][0] | if . then "\(.type): \(.message // .reason // "")" else "" end' | cut -c1-200)"
        url="$(echo "$it" | jq -r '.status.url // .status.addresses[0].url // empty')"
        if [ "$(echo "$it" | jq -r '.metadata.annotations["serving.kserve.io/stop"] // ""')" = "true" ]; then
            record serving "$id" INFO "Stopped on purpose (serving.kserve.io/stop=true)" "Start it in the dashboard or remove the annotation (user approval) before demos that need it"
            continue
        fi
        if [ "$ready" = "True" ]; then
            record serving "$id" PASS "Ready${url:+ ($url)}"
        else
            local pods
            pods="$(k get pods -n "$ns" -o json | jq -r --arg n "$name" '[.items[] | select((.metadata.labels["serving.kserve.io/inferenceservice"]==$n) or (.metadata.labels["app.kubernetes.io/name"]==$n)) | "\(.metadata.name):\(.status.phase)/\([.status.containerStatuses[]? | .state | keys[0]] | join("+"))"] | join(",")')"
            record serving "$id" FAIL "Ready=$ready $msg pods=[${pods:-none}]" \
                "oc describe $kind -n $ns $name; GPU pending -> check-infra gpu-allocatable + hardware profile tolerations"
        fi
        # Toolkit convention: all three hardware-profile annotations on deployed models.
        # The dashboard keys the display on name + namespace; the resource-version is optional for display
        # (and adding it later rolls ISVC pods, KServe copies it into the pod template).
        hwp="$(echo "$it" | jq -r '[.metadata.annotations // {} | keys[] | select(startswith("opendatahub.io/hardware-profile-"))] | length')"
        if [ "$hwp" -eq 0 ]; then
            record serving "$id-hwprofile" INFO "No hardware profile in dashboard (no opendatahub.io/hardware-profile-* annotations)" "CPU models use default-profile, GPU models gpu-profile: see lib/functions/hardware-profile.sh (ensure_hardware_profile)"
        elif [ "$hwp" -lt 3 ]; then
            record serving "$id-hwprofile" WARN "Only $hwp/3 hardware-profile annotations (name, namespace, resource-version)" "Name + namespace are enough for the dashboard to show the profile; the resource-version is optional for display and adding it rolls ISVC pods. Toolkit manifests set all three"
        fi
        if $PROBE && [ "$ready" = "True" ]; then
            local svc port scheme models
            # Same conventions as lib/functions/notebook-env.sh / lib/functions/demos.sh
            if [ "$short" = "llmisvc" ]; then svc="${name}-kserve-workload-svc"; scheme=https; port=8000
            else svc="${name}-predictor"; scheme=http; port=8080; fi
            port="$(k get svc "$svc" -n "$ns" -o jsonpath='{.spec.ports[0].port}')"; port="${port:-8000}"
            models="$(probe "$ns" "$svc" "$port" "$scheme")"
            if [ -n "$models" ]; then record serving "$id-probe" PASS "/v1/models -> $models"
            else record serving "$id-probe" WARN "/v1/models probe via $scheme:$svc:$port returned nothing" "Service name/port may differ: oc get svc -n $ns; not necessarily a failure"; fi
        fi
    done <<< "$items"
}

check_kind inferenceservice isvc
check_kind llminferenceservice llmisvc

# vLLM image drift (TRK-121): serving pods that run an RHOAI-style vLLM image (vllm-<accel>-rhel9) should
# use an image the installed RHOAI CSV ships (relatedImages rhaii_vllm_<accel>_image). Community and
# simulator images do not match the pattern and are skipped.
check_vllm_image_drift() {
    local expected pods p ns name img
    expected="$(k get csv -n redhat-ods-operator -o json 2>/dev/null | jq -r '[.items[]? | select((.metadata.name // "") | startswith("rhods-operator")) | select(.status.phase == "Succeeded") | .spec.relatedImages[]? | select(.name | test("^rhaii?s?_vllm_.*_image$")) | .image] | unique | .[]' 2>/dev/null)"
    if [ -z "$expected" ]; then
        record serving "vllm-image-drift" INFO "No vLLM images in the rhods-operator CSV relatedImages; skipping image drift check"
        return
    fi
    pods="$(k get pods "${NS_ARGS[@]}" -o json 2>/dev/null | jq -c '.items[]? | select((([(.metadata.labels // {}) | keys[] | select(startswith("serving.kserve.io/"))] | length) > 0) or ((.metadata.labels // {})["app.kubernetes.io/part-of"] == "llminferenceservice")) | {ns: .metadata.namespace, name: .metadata.name, images: [.spec.containers[]?.image | select(test("/vllm-[a-z_-]+-rhel9[@:]"))]} | select(.images | length > 0)' 2>/dev/null)"
    [ -z "$pods" ] && return
    while read -r p; do
        ns="$(echo "$p" | jq -r .ns)"; name="$(echo "$p" | jq -r .name)"
        for img in $(echo "$p" | jq -r '.images[]'); do
            if echo "$expected" | grep -qxF "$img"; then
                record serving "vllm-image:$ns/$name" PASS "vLLM image matches the RHOAI CSV"
            else
                record serving "vllm-image:$ns/$name" WARN "vLLM image $img is not in the RHOAI CSV (stale or pinned)" \
                    "Refresh the runtime: RHOAI_VLLM_IMAGE unset, re-run the demo/model deploy or scripts/add-serving-runtime.sh --preset vllm-redhat; find the shipped image: oc get csv -n redhat-ods-operator -o json | jq '.items[].spec.relatedImages'"
            fi
        done
    done <<< "$pods"
}
check_vllm_image_drift

ops_summary
