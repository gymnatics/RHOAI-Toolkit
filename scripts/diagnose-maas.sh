#!/bin/bash
################################################################################
# Diagnose MaaS Post-Upgrade Issues (BU Guide's 10-Issue Triage Order + 1)
################################################################################
# Checks a live cluster against the 10 known post-upgrade issues documented in
# the RHOAI MaaS Guide (https://rh-aiservices-bu.github.io/rhoai-maas-guide),
# "Post-Upgrade Troubleshooting (3.4 -> 3.5)" page, plus 3 fixes validated
# against a live RHOAI 3.5 cluster on 2026-09-03, plus Issue 11 (stale WASM
# shim auth-cache state -- same underlying Kuadrant/RHCL WASM caching
# mechanism as Issues 6/7, see docs/TROUBLESHOOTING.md) added 2026-09-25.
#
# Usage:
#   ./scripts/diagnose-maas.sh              # report only
#   ./scripts/diagnose-maas.sh --fix        # report + apply safe auto-fixes
#   ./scripts/diagnose-maas.sh --json       # machine-readable output
#
# Safe auto-fixes (--fix):
#   - Issue 5: payload-processing OOM        -> annotate managed=false, bump to 1Gi
#   - Issue 7: WASM auth timeout             -> set AUTH_SERVICE_TIMEOUT=2s
#   - Issue 3: gateway namespace label       -> label required namespaces
#   - Issue 11: stale WASM shim auth-cache   -> restart the gateway pod
#   - Issue 2: ExternalProvider secret label -> label ipp-managed=true (3.5 IPP)
# All other issues are reported only -- they require judgment calls (e.g.
# removing MCP Lifecycle Operator disables MCP server support) or upstream
# fixes that don't exist yet (Issue 8).
################################################################################

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh" 2>/dev/null || {
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
}
source "$ROOT_DIR/lib/utils/rhoai-version.sh" 2>/dev/null || true

FIX=false
JSON=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --fix) FIX=true; shift ;;
        --json) JSON=true; shift ;;
        -h|--help)
            echo "Usage: $0 [--fix] [--json]"
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

# Results accumulator: "issue|status|severity|message"
declare -a RESULTS=()
fail_count=0
warn_count=0

record() {
    RESULTS+=("$1|$2|$3|$4")
}

print_step() { [ "$JSON" = false ] && echo -e "${CYAN}▶ $1${NC}"; }
print_fixed() { [ "$JSON" = false ] && echo -e "${GREEN}  ✓ FIXED: $1${NC}"; }

if ! oc whoami &>/dev/null; then
    echo "Not logged in to OpenShift. Run: oc login <cluster-url>" >&2
    exit 1
fi

detect_rhoai_version 2>/dev/null || true
IS_35=false
is_rhoai_35_or_higher 2>/dev/null && IS_35=true
MAAS_API_NS=$(get_maas_infra_namespace 2>/dev/null || echo "redhat-ods-applications")

[ "$JSON" = false ] && echo -e "${BLUE}RHOAI version: ${RHOAI_VERSION:-unknown} | maas-api namespace: ${MAAS_API_NS}${NC}\n"

################################################################################
# Issue 1: MCP Lifecycle Operator OOMKill (RHOAIENG-82694)
################################################################################
print_step "[1/11] MCP Lifecycle Operator OOM..."
if [ "$IS_35" = true ]; then
    mcp_pods=$(oc get pods -n redhat-ods-applications -o name 2>/dev/null | grep mcp-lifecycle || true)
    if [ -z "$mcp_pods" ]; then
        record "mcp-lifecycle-oom" "N/A" "-" "MCP Lifecycle Operator not found (mcplifecycleoperator may be Removed)"
    else
        max_restarts=0
        while IFS= read -r pod; do
            [ -z "$pod" ] && continue
            r=$(oc get "$pod" -n redhat-ods-applications -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo 0)
            [ "$r" -gt "$max_restarts" ] 2>/dev/null && max_restarts=$r
        done <<< "$mcp_pods"
        dsc_degraded=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null | grep -c "mcplifecycleoperator" 2>/dev/null)
        dsc_degraded="${dsc_degraded:-0}"
        if [ "$dsc_degraded" -gt 0 ]; then
            record "mcp-lifecycle-oom" "FAIL" "Medium" "DSC reports mcplifecycleoperator degraded; pod restarts=$max_restarts. Workaround: oc patch datasciencecluster default-dsc --type=merge -p '{\"spec\":{\"components\":{\"mcplifecycleoperator\":{\"managementState\":\"Removed\"}}}}'"
        elif [ "$max_restarts" -gt 3 ]; then
            record "mcp-lifecycle-oom" "AT_RISK" "Medium" "Pod restarts=$max_restarts (elevated, but stabilized -- DSC not currently reporting degraded)"
        else
            record "mcp-lifecycle-oom" "PASS" "-" "Pod restarts=$max_restarts (healthy)"
        fi
    fi
else
    record "mcp-lifecycle-oom" "N/A" "-" "MCP Lifecycle Operator is RHOAI 3.5+ only"
fi

################################################################################
# Issue 2: ExternalModel Migration - dotted secret names (RHOAIENG-89784)
################################################################################
print_step "[2/11] ExternalModel migration + provider secret label..."
old_ext_models=$(oc get externalmodel.maas.opendatahub.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
if [ "$old_ext_models" -eq 0 ] 2>/dev/null; then
    record "external-model-migration" "N/A" "-" "No externalmodel.maas.opendatahub.io resources found"
else
    if [ "$IS_35" = true ]; then
        # 3.5 GA auto-migrates legacy CRs (IPP migrator, RHAI-126080): the new
        # inference.opendatahub.io objects are owned by the legacy CR, so the
        # legacy CR must stay (RHAI-135116).
        unmigrated=()
        while read -r lns lname lphase; do
            [ -z "$lname" ] && continue
            migrated=false
            [ "$lphase" = "Migrated" ] && migrated=true
            if [ "$migrated" = false ]; then
                cnt=$(oc get externalmodels.inference.opendatahub.io -A -l "inference.opendatahub.io/migrated-from=$lname" --no-headers 2>/dev/null | wc -l | tr -d ' ')
                [ "${cnt:-0}" -gt 0 ] && migrated=true
            fi
            [ "$migrated" = false ] && unmigrated+=("$lns/$lname")
        done < <(oc get externalmodel.maas.opendatahub.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' 2>/dev/null)
        if [ ${#unmigrated[@]} -eq 0 ]; then
            record "external-model-migration" "PASS" "-" "$old_ext_models legacy ExternalModel(s) migrated; legacy CR owns the live objects -- never delete it without --cascade=orphan (RHAI-135116)"
        else
            dotted_note=""
            rhoai_patch=$(printf '%s' "${RHOAI_VERSION:-}" | cut -d. -f3 | tr -dc '0-9')
            # Scoped to 3.5.0 only (RHAI-127724 fixed in 3.5.1; 3.6 is a different minor)
            if [ "${RHOAI_MAJOR_VERSION:-3}" -eq 3 ] 2>/dev/null && [ "${RHOAI_MINOR_VERSION:-5}" -eq 5 ] 2>/dev/null && [ "${rhoai_patch:-0}" -lt 1 ] 2>/dev/null; then
                dotted_secrets=$(oc get secrets -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name' --no-headers 2>/dev/null \
                    | awk '$2 ~ /\./ && $2 !~ /^sh\.helm/ && $2 !~ /dockercfg/ && $2 !~ /^builder-/ && $2 !~ /^deployer-/ && $2 !~ /token-/ {print}' | wc -l | tr -d ' ')
                dotted_note=" Dotted secret names are fixed in 3.5.1 (RHAI-127724); found: $dotted_secrets."
            fi
            record "external-model-migration" "FAIL" "Medium" "Not migrated: ${unmigrated[*]}. Recreate with scripts/deploy-external-model.sh --name <n> ..., then delete the legacy CR with: oc delete externalmodel.maas.opendatahub.io <n> -n <ns> --cascade=orphan.$dotted_note"
        fi
    else
        record "external-model-migration" "PASS" "-" "$old_ext_models ExternalModel(s) using correct 3.4 API (maas.opendatahub.io)"
    fi
fi

# Provider secret label: on 3.5 the payload-processing (IPP) ext-proc only injects
# credentials from secrets labelled inference.llm-d.ai/ipp-managed=true. A wrong
# label (e.g. the 3.4 bbr-managed) leaves MaaSModelRef Ready but inference fails.
# Skipped when IPP is absent (3.6 Praxis).
if oc get deploy payload-processing -n openshift-ingress &>/dev/null; then
    bad_secrets=()
    bad_fixable=()
    total_providers=0
    while read -r pns pname psecret; do
        [ -z "$psecret" ] && continue
        total_providers=$((total_providers + 1))
        if ! oc get secret "$psecret" -n "$pns" &>/dev/null; then
            bad_secrets+=("$pns/$psecret(missing)")
            continue
        fi
        plabel=$(oc get secret "$psecret" -n "$pns" -o jsonpath='{.metadata.labels.inference\.llm-d\.ai/ipp-managed}' 2>/dev/null)
        if [ "$plabel" != "true" ]; then
            bad_secrets+=("$pns/$psecret")
            bad_fixable+=("$pns/$psecret")
        fi
    done < <(oc get externalproviders.inference.opendatahub.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.auth.secretRef.name}{"\n"}{end}' 2>/dev/null)
    if [ "$total_providers" -eq 0 ]; then
        record "external-provider-secret-label" "N/A" "-" "No ExternalProvider resources found"
    elif [ ${#bad_secrets[@]} -eq 0 ]; then
        record "external-provider-secret-label" "PASS" "-" "All ExternalProvider secrets carry inference.llm-d.ai/ipp-managed=true"
    else
        record "external-provider-secret-label" "FAIL" "Medium" "Credentials not injected (MaaSModelRef may still show Ready): secret(s) missing inference.llm-d.ai/ipp-managed=true: ${bad_secrets[*]}"
        if [ "$FIX" = true ] && [ ${#bad_fixable[@]} -gt 0 ]; then
            fixed_secrets=(); failed_secrets=()
            for sref in "${bad_fixable[@]}"; do
                if oc label secret "${sref#*/}" -n "${sref%%/*}" inference.llm-d.ai/ipp-managed=true --overwrite &>/dev/null; then
                    fixed_secrets+=("$sref")
                else
                    failed_secrets+=("$sref")
                fi
            done
            [ ${#fixed_secrets[@]} -gt 0 ] && print_fixed "Labeled provider secrets ipp-managed: ${fixed_secrets[*]}"
            if [ ${#failed_secrets[@]} -gt 0 ] && [ "$JSON" = false ]; then
                echo -e "${RED}  ✗ FIX FAILED: could not label ${failed_secrets[*]} (need patch rights on secrets)${NC}"
            fi
        fi
    fi
fi

################################################################################
# Issue 3: Gateway Namespace Label (RHOAIENG-83207)
################################################################################
print_step "[3/11] Gateway namespace label..."
gw_selector=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.spec.listeners[0].allowedRoutes.namespaces.from}' 2>/dev/null)
if [ -z "$gw_selector" ]; then
    record "gateway-namespace-label" "N/A" "-" "maas-default-gateway not found"
elif [ "$gw_selector" = "All" ]; then
    record "gateway-namespace-label" "WARN" "Low" "Gateway uses 'from: All' (insecure default) -- namespace labels not enforced. Consider hardening to 'from: Selector'."
else
    missing_ns=()
    for ns in redhat-ods-applications "$MAAS_API_NS" models-as-a-service; do
        label=$(oc get namespace "$ns" -o jsonpath='{.metadata.labels.maas\.opendatahub\.io/gateway-access}' 2>/dev/null)
        [ "$label" != "true" ] && missing_ns+=("$ns")
    done
    if [ ${#missing_ns[@]} -eq 0 ]; then
        record "gateway-namespace-label" "PASS" "-" "Required namespaces are labeled maas.opendatahub.io/gateway-access=true"
    else
        record "gateway-namespace-label" "FAIL" "Low" "Missing gateway-access label on: ${missing_ns[*]}"
        if [ "$FIX" = true ]; then
            for ns in "${missing_ns[@]}"; do
                oc label namespace "$ns" maas.opendatahub.io/gateway-access=true --overwrite &>/dev/null
            done
            print_fixed "Labeled namespaces: ${missing_ns[*]}"
        fi
    fi
fi

################################################################################
# Issue 4: Gateway Hostname Discovery (RHOAIENG-89775)
################################################################################
print_step "[4/11] Gateway hostname discovery..."
gw_hostname=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.spec.listeners[0].hostname}' 2>/dev/null)
gw_programmed=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)
if [ -z "$gw_hostname" ]; then
    record "gateway-hostname-discovery" "FAIL" "High" "Gateway spec.listeners[].hostname is empty -- maas-api /v1/tenants may return 500. Set explicit hostname (see docs/TROUBLESHOOTING.md Issue 4)."
elif [ "$gw_programmed" != "True" ]; then
    record "gateway-hostname-discovery" "AT_RISK" "High" "Gateway hostname set ($gw_hostname) but Programmed != True"
else
    record "gateway-hostname-discovery" "PASS" "-" "Gateway hostname=$gw_hostname, Programmed=True"
fi

################################################################################
# Issue 5: Payload-Processing OOMKill (RHOAIENG-88898)
################################################################################
print_step "[5/11] Payload-processing OOM..."
pp_limit=$(oc get deployment payload-processing -n openshift-ingress -o jsonpath='{.spec.template.spec.containers[0].resources.limits.memory}' 2>/dev/null)
if [ -z "$pp_limit" ]; then
    if is_rhoai_36_or_higher 2>/dev/null; then
        record "payload-processing-oom" "INFO" "-" "payload-processing (IPP) is absent on RHOAI 3.6+ fresh installs (Praxis replaces it) -- expected"
    else
        record "payload-processing-oom" "N/A" "-" "payload-processing deployment not found"
    fi
else
    pp_limit_mi=$(echo "$pp_limit" | grep -oE '^[0-9]+')
    pp_unit=$(echo "$pp_limit" | grep -oE '[A-Za-z]+$')
    if [ "$pp_unit" = "Mi" ] && [ "${pp_limit_mi:-0}" -le 256 ] 2>/dev/null; then
        record "payload-processing-oom" "FAIL" "High" "Memory limit is $pp_limit (known-bad default) -- OOMKills under load"
        if [ "$FIX" = true ]; then
            oc annotate deployment payload-processing -n openshift-ingress opendatahub.io/managed=false --overwrite &>/dev/null
            oc set resources deployment payload-processing -n openshift-ingress --limits=memory=1Gi --requests=memory=256Mi &>/dev/null
            oc rollout status deployment payload-processing -n openshift-ingress --timeout=60s &>/dev/null
            print_fixed "payload-processing memory limit -> 1Gi (annotated opendatahub.io/managed=false)"
        fi
    else
        record "payload-processing-oom" "PASS" "-" "Memory limit is $pp_limit (above the risky 256Mi default)"
    fi
fi

################################################################################
# Issue 6: RHCL 1.4.x Rate Limiting and Gateway OOM (RHOAIENG-76586)
################################################################################
print_step "[6/11] RHCL 1.4.x rate limiting / gateway OOM..."
rhcl_csv=$(oc get csv -A --no-headers 2>/dev/null | grep rhcl-operator | head -1 | awk '{print $2}')
gw_deploy=$(oc get deployments -n openshift-ingress -o name 2>/dev/null | grep maas-default-gateway | head -1)
gw_mem=""
[ -n "$gw_deploy" ] && gw_mem=$(oc get "$gw_deploy" -n openshift-ingress -o jsonpath='{.spec.template.spec.containers[0].resources.limits.memory}' 2>/dev/null)
if [[ "$rhcl_csv" == *"1.4."* ]]; then
    if [ "$gw_mem" = "2Gi" ] || [[ "$gw_mem" > "1Gi" ]]; then
        record "rhcl-14x-oom" "PASS" "-" "RHCL $rhcl_csv installed, gateway memory=$gw_mem (sufficient)"
    else
        record "rhcl-14x-oom" "FAIL" "Medium" "RHCL $rhcl_csv installed but gateway memory=${gw_mem:-unset} (< 2Gi recommended). Apply gateway-resources.yaml ConfigMap + parametersRef."
    fi
else
    record "rhcl-14x-oom" "N/A" "-" "RHCL version: ${rhcl_csv:-not found} (not 1.4.x)"
fi

################################################################################
# Issue 7: WASM Auth Timeout Under Load (RHOAIENG-71638)
################################################################################
print_step "[7/11] WASM auth timeout..."
# setup-maas.sh installs RHCL in openshift-operators; RHDP/field-source installs use
# redhat-connectivity-link-operator. Find the Subscription wherever it is.
rhcl_sub_ns=$(oc get subscriptions.operators.coreos.com -A -o jsonpath='{range .items[?(@.spec.name=="rhcl-operator")]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null | head -1)
rhcl_sub_name=$(oc get subscriptions.operators.coreos.com -A -o jsonpath='{range .items[?(@.spec.name=="rhcl-operator")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)
timeout_val=""
[ -n "$rhcl_sub_ns" ] && timeout_val=$(oc get subscription "$rhcl_sub_name" -n "$rhcl_sub_ns" -o jsonpath='{.spec.config.env[?(@.name=="AUTH_SERVICE_TIMEOUT")].value}' 2>/dev/null)
if [ -z "$rhcl_sub_ns" ]; then
    record "wasm-auth-timeout" "N/A" "-" "rhcl-operator Subscription not found"
elif [ -z "$timeout_val" ]; then
    record "wasm-auth-timeout" "FAIL" "Medium" "AUTH_SERVICE_TIMEOUT not set on $rhcl_sub_ns/$rhcl_sub_name (using risky 200ms default) -- causes HTTP 500/503 under concurrent load"
    if [ "$FIX" = true ]; then
        # Keep any existing env entries: a merge patch would replace the whole list
        existing_env=$(oc get subscription "$rhcl_sub_name" -n "$rhcl_sub_ns" -o json 2>/dev/null | jq -c '[.spec.config.env // [] | .[] | select(.name != "AUTH_SERVICE_TIMEOUT")] + [{"name":"AUTH_SERVICE_TIMEOUT","value":"2s"}]')
        if [ -n "$existing_env" ] && oc patch subscription "$rhcl_sub_name" -n "$rhcl_sub_ns" --type=merge \
            -p "{\"spec\":{\"config\":{\"env\":$existing_env}}}" &>/dev/null; then
            oc wait --for=jsonpath='{.status.state}'=AtLatestKnown "subscription/$rhcl_sub_name" \
                -n "$rhcl_sub_ns" --timeout=120s &>/dev/null || true
            print_fixed "AUTH_SERVICE_TIMEOUT=2s set on $rhcl_sub_ns/$rhcl_sub_name subscription"
        else
            [ "$JSON" = false ] && echo -e "${RED}  ✗ FIX FAILED: could not patch $rhcl_sub_ns/$rhcl_sub_name subscription${NC}"
        fi
    fi
else
    record "wasm-auth-timeout" "PASS" "-" "AUTH_SERVICE_TIMEOUT=$timeout_val"
fi

################################################################################
# Issue 8: Envoy ext_proc Body Corruption (OSSM-15498) -- no workaround exists
################################################################################
print_step "[8/11] Envoy ext_proc body corruption..."
gw_pod=$(oc get pods -n openshift-ingress -l gateway.istio.io/managed=istio.io-gateway-controller -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$gw_pod" ]; then
    record "envoy-extproc-corruption" "N/A" "-" "Gateway pod not found"
else
    envoy_ver=$(oc exec "$gw_pod" -n openshift-ingress -c istio-proxy -- envoy --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    if [ -z "$envoy_ver" ]; then
        record "envoy-extproc-corruption" "WARN" "Low" "Could not determine Envoy version -- monitor for ext_proc body corruption (no upstream fix yet, tracked as OSSM-15498)"
    else
        record "envoy-extproc-corruption" "WARN" "Low" "Envoy $envoy_ver detected. No workaround exists for chained ext_proc corruption below 1.37.1 -- tracked as OSSM-15498"
    fi
fi

################################################################################
# Issue 9: Token Rate Limiting Default Too Low (RHOAIENG-89785)
################################################################################
print_step "[9/11] Token rate limiting defaults..."
low_limit_subs=$(oc get maassubscription -A -o json 2>/dev/null | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    print(0); sys.exit()
count = 0
for item in data.get('items', []):
    for ref in item.get('spec', {}).get('modelRefs', []):
        for trl in ref.get('tokenRateLimits', []):
            limit = trl.get('limit', 0)
            window = trl.get('window', '')
            # Normalize to per-hour equivalent for the '1000/hr' default check
            if window == '1h' and limit <= 1000:
                count += 1
            elif window == '1m' and limit <= 17:  # ~1000/hr
                count += 1
print(count)
" 2>/dev/null || echo 0)
total_subs=$(oc get maassubscription -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
if [ "$total_subs" -eq 0 ] 2>/dev/null; then
    record "token-rate-limit-default" "N/A" "-" "No MaaSSubscriptions found"
elif [ "${low_limit_subs:-0}" -gt 0 ] 2>/dev/null; then
    record "token-rate-limit-default" "WARN" "Low" "$low_limit_subs of $total_subs subscription(s) use the problematic ~1000 tokens/hr default -- consider raising (see BU Issue 9)"
else
    record "token-rate-limit-default" "PASS" "-" "$total_subs subscription(s), none using the problematic 1000/hr default"
fi

################################################################################
# Issue 10: Duplicate AI Playground Endpoints (RHOAIENG-89786)
################################################################################
print_step "[10/11] Duplicate Playground endpoints (LlamaStackDistribution)..."
lsd_count=$(oc get llamastackdistribution -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
ogx_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.ogx.managementState}' 2>/dev/null)
if [ "${lsd_count:-0}" -gt 0 ] 2>/dev/null && [ "$ogx_state" = "Managed" ]; then
    record "duplicate-playground-endpoints" "FAIL" "Low" "$lsd_count leftover LlamaStackDistribution(s) found with OGX Managed -- may cause duplicate/broken Playground endpoints. Fix: oc delete llamastackdistribution -n <model-ns> --all"
else
    record "duplicate-playground-endpoints" "PASS" "-" "No leftover LlamaStackDistribution found (or OGX not Managed)"
fi

################################################################################
# Issue 11: Stale WASM Shim Auth-Cache State (same mechanism as Issues 6/7)
################################################################################
# Kuadrant's WASM shim (kuadrant_wasm_shim) caches gRPC auth-evaluation
# failures from early in the gateway pod's life (e.g. maas-api still
# crash-looping on Postgres, or a brief dependency restart during a node
# disruption). Once the dependency recovers, the shim keeps serving the
# STALE cached failure (HTTP 500/503, gateway logs show "wasm_fail_stream"
# or "gRPC status code is not OK") indefinitely -- there is no TTL or
# self-healing. Only a gateway pod restart reloads the WASM VM and clears
# it. See docs/TROUBLESHOOTING.md "Stale WASM shim state" for the full
# writeup. install-rhoai-35.sh already restarts the gateway proactively at
# install time to preempt this; this check catches it recurring later
# (e.g. after maas-api restarts, node disruptions, or any dependency blip).
print_step "[11/11] Stale WASM shim auth-cache state..."
maas_health_code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 \
    "https://maas.apps.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)/maas-api/v1/health" 2>/dev/null || echo "000")
gw_pod_name=$(oc get pods -n openshift-ingress \
    -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -z "$gw_pod_name" ]; then
    record "wasm-shim-stale-auth-cache" "N/A" "-" "maas-default-gateway pod not found"
else
    wasm_errors=$(oc logs -n openshift-ingress "$gw_pod_name" --tail=200 2>/dev/null \
        | grep -cE "wasm_fail_stream|gRPC status code is not OK" || true)
    # 401 is the expected/healthy "auth required" response; 500/503 with WASM
    # errors in the logs is the stale-cache signature. 000 means unreachable
    # (a different problem -- not this issue).
    if [ "${wasm_errors:-0}" -gt 0 ] && [[ "$maas_health_code" =~ ^(500|503)$ ]]; then
        record "wasm-shim-stale-auth-cache" "FAIL" "Medium" "Gateway logs show $wasm_errors WASM auth-cache error(s) and /maas-api/v1/health returns HTTP $maas_health_code (stale cached failure, not a live outage). Fix: restart the gateway pod to reload the WASM VM."
        if [ "$FIX" = true ]; then
            oc delete pod -n openshift-ingress \
                -l gateway.networking.k8s.io/gateway-name=maas-default-gateway &>/dev/null
            print_step "  Waiting for gateway pod to restart..."
            sleep 5
            oc wait --for=condition=Ready pod \
                -l gateway.networking.k8s.io/gateway-name=maas-default-gateway \
                -n openshift-ingress --timeout=60s &>/dev/null || true
            print_fixed "Restarted maas-default-gateway pod to clear stale WASM shim state"
        fi
    elif [ "${wasm_errors:-0}" -gt 0 ]; then
        record "wasm-shim-stale-auth-cache" "WARN" "Low" "Gateway logs show $wasm_errors WASM auth error(s) in the last 200 lines, but /maas-api/v1/health returned HTTP $maas_health_code -- may be transient, monitor"
    else
        record "wasm-shim-stale-auth-cache" "PASS" "-" "No WASM auth-cache errors in recent gateway logs (health check: HTTP $maas_health_code)"
    fi
fi

################################################################################
# Extra: Kuadrant fail-open (RHCL MissingDependency)
################################################################################
print_step "[extra] Kuadrant MissingDependency (RHCL fail-open)..."
if [ "$IS_35" = true ]; then
    kd_reason=$(oc get kuadrant kuadrant -n kuadrant-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null)
    if [ -z "$kd_reason" ]; then
        record "kuadrant-missing-dependency" "N/A" "-" "Kuadrant CR not found in kuadrant-system"
    elif [ "$kd_reason" = "MissingDependency" ]; then
        kd_ns=$(oc get subscription -A -o jsonpath='{range .items[?(@.spec.name=="rhcl-operator")]}{.metadata.namespace}{end}' 2>/dev/null)
        record "kuadrant-missing-dependency" "FAIL" "High" "Kuadrant Ready reason is MissingDependency: MaaS/llm-d endpoints may accept unauthenticated requests (fail-open). Once the Gateway is Programmed run: oc delete pod -n ${kd_ns:-openshift-operators} -l app=kuadrant,control-plane=controller-manager"
    else
        record "kuadrant-missing-dependency" "PASS" "-" "Kuadrant Ready reason: $kd_reason"
    fi
else
    record "kuadrant-missing-dependency" "N/A" "-" "Checked on RHOAI 3.5+ only"
fi

################################################################################
# Output
################################################################################

for r in "${RESULTS[@]}"; do
    IFS='|' read -r _issue status _severity _message <<< "$r"
    case "$status" in
        FAIL) fail_count=$((fail_count + 1)) ;;
        AT_RISK|WARN) warn_count=$((warn_count + 1)) ;;
    esac
done

if [ "$JSON" = true ]; then
    python3 -c "
import json, sys
results = []
for line in sys.argv[1:]:
    parts = line.split('|', 3)
    results.append({'issue': parts[0], 'status': parts[1], 'severity': parts[2], 'message': parts[3]})
print(json.dumps({'rhoai_version': '${RHOAI_VERSION:-unknown}', 'maas_api_namespace': '${MAAS_API_NS}', 'checks': results}, indent=2))
" "${RESULTS[@]}"
else
    echo ""
    echo -e "${BLUE}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║  MaaS Diagnostic Summary                                        ║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    for r in "${RESULTS[@]}"; do
        IFS='|' read -r issue status severity message <<< "$r"
        case "$status" in
            PASS) icon="${GREEN}✓ PASS   ${NC}" ;;
            FAIL) icon="${RED}✗ FAIL   ${NC}" ;;
            AT_RISK) icon="${YELLOW}⚠ AT RISK${NC}" ;;
            WARN) icon="${YELLOW}⚠ WARN   ${NC}" ;;
            N/A) icon="${CYAN}- N/A    ${NC}" ;;
            INFO) icon="${CYAN}i INFO   ${NC}" ;;
            *) icon="? UNKNOWN" ;;
        esac
        echo -e "$icon [$severity] $issue"
        echo "           $message"
        echo ""
    done
    echo -e "${BLUE}────────────────────────────────────────────────────────────────${NC}"
    echo -e "Failures: ${RED}${fail_count}${NC}  Warnings: ${YELLOW}${warn_count}${NC}  Total checks: ${#RESULTS[@]}"
    if [ "$FIX" = false ] && [ $fail_count -gt 0 ]; then
        echo ""
        echo -e "${CYAN}Re-run with --fix to auto-apply safe fixes (payload-processing OOM, WASM timeout, gateway labels, stale WASM shim cache, ExternalProvider secret labels).${NC}"
    fi
    echo ""
fi

if [ "$fail_count" -gt 0 ]; then
    exit 1
fi
exit 0
