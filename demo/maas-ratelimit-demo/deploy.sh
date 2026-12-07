#!/bin/bash
################################################################################
# Deploy MaaS Rate Limiting Demo
################################################################################
# Sets up namespace for testing MaaS API key auth and token rate limiting.
# Provides a notebook to upload into a workbench you create via the dashboard.
#
# Usage:
#   ./deploy.sh                         # Deploy to maas-ratelimit-demo namespace
#   ./deploy.sh -n my-namespace          # Custom namespace
#   ./deploy.sh --delete                 # Remove deployment
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/demo/lib/rhoai-detect.sh"

NAMESPACE="maas-ratelimit-demo"
# Positional namespace still works (./deploy.sh my-ns); a leading flag (e.g. --delete) is not a namespace
[[ -n "${1:-}" && "${1:-}" != -* ]] && NAMESPACE="$1"
DELETE_MODE=false

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --delete) DELETE_MODE=true; shift ;;
        -h|--help)
            echo "Usage: $0 [-n namespace] [--delete]"
            exit 0
            ;;
        *) shift ;;
    esac
done

print_header "MaaS Rate Limiting Demo"

if [ "$DELETE_MODE" = true ]; then
    print_step "Removing namespace $NAMESPACE..."
    oc delete namespace "$NAMESPACE" --ignore-not-found 2>/dev/null
    print_success "MaaS rate limiting demo removed"
    exit 0
fi

if ! oc whoami &>/dev/null; then
    print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
    exit 1
fi

ensure_namespace "$NAMESPACE"
oc label namespace "$NAMESPACE" opendatahub.io/dashboard=true --overwrite 2>/dev/null || true

# Detect RHOAI version + MaaS endpoint (maas.<cluster> on 3.4+ -- this demo
# targets subscription-based MaaS, which does not exist on 3.3-).
detect_rhoai_version
if ! is_rhoai_34_or_higher; then
    print_error "This demo requires RHOAI 3.4+ (MaaSSubscription/sk-oai-* API keys)."
    echo "  Detected: RHOAI $RHOAI_VERSION"
    echo "  For RHOAI 3.3, tier-based rate limiting is not covered by this demo."
    exit 1
fi

if ! get_maas_endpoint >/dev/null; then
    print_error "MaaS endpoint not found -- is MaaS enabled in the DataScienceCluster?"
    echo "  Run: ../../scripts/setup-maas.sh"
    exit 1
fi
MAAS_ENDPOINT_URL="https://${MAAS_ENDPOINT}"

print_step "Checking for MaaS models..."
MODELS=$(oc get llminferenceservice -A --no-headers 2>/dev/null)
if [ -n "$MODELS" ]; then
    print_success "Available models:"
    echo "$MODELS" | awk '{printf "    %-30s %s\n", $2, $1}'
    FIRST_MODEL_NS=$(echo "$MODELS" | head -1 | awk '{print $1}')
    FIRST_MODEL_NAME=$(echo "$MODELS" | head -1 | awk '{print $2}')
else
    print_warning "No models found. Deploy one first: ../../scripts/deploy-maas-model.sh --model simulator"
    FIRST_MODEL_NS=""
    FIRST_MODEL_NAME=""
fi

# Resolve the exact model id to send in the request body. This must be the
# LLMInferenceService's spec.model.name (e.g. "facebook/opt-125m"), which is
# often different from the k8s resource name (e.g. "simulator") -- sending
# the bare resource name returns a 404 "model does not exist" regardless of
# routing mode. get_maas_model_id resolves this via `oc` and formats it
# correctly for the active MAAS_ROUTING mode (default: per-model URL routing,
# confirmed working on RHOAI 3.5.0 GA; export MAAS_ROUTING=body to opt into
# the 3.5+ single shared endpoint instead).
MODEL_ID=""
if [ -n "$FIRST_MODEL_NAME" ]; then
    MODEL_ID=$(get_maas_model_id "$FIRST_MODEL_NS" "$FIRST_MODEL_NAME")
fi

echo ""
print_success "MaaS Rate Limiting Demo namespace ready"
print_info "Namespace: $NAMESPACE"
print_info "RHOAI Version: $RHOAI_VERSION (routing: $([ "$MAAS_ROUTING" = "body" ] && echo "body-based" || echo "per-model URL"))"

# --- Create workbench + clone repo ---
source "$ROOT_DIR/lib/functions/workbench.sh"
ensure_workbench "$NAMESPACE" "rate-limit-testing"

# --- Inject notebook environment variables into workbench ---
# NOTE: inject_notebook_env auto-detects the first LLMInferenceService cluster-wide
# (same `oc get llminferenceservice -A | head -1` query used above for
# FIRST_MODEL_NAME/FIRST_MODEL_NS) and already adds MODEL_NAME/MODEL_NAMESPACE
# itself -- do NOT pass those as extra args here or `oc create configmap` fails
# with "another key by that name already exists".
source "$ROOT_DIR/lib/functions/notebook-env.sh"
# Restart is deferred to the API-key step below so the workbench restarts once, not twice
NOTEBOOK_ENV_NO_RESTART=1 inject_notebook_env "$NAMESPACE" \
    "MAAS_ENDPOINT=${MAAS_ENDPOINT_URL}" \
    "MAAS_BASE_URL=${MAAS_ENDPOINT_URL}" \
    "MODEL_ID=${MODEL_ID}" \
    "MAAS_ROUTING=${MAAS_ROUTING}"
print_success "notebook-env ConfigMap created (auto-injected into workbenches)"

# --- MaaS API keys for the notebooks (kept in a Secret, not the plaintext ConfigMap) ---
# Key A comes from the lowest-limit Active subscription for the model (so the rate-limit test
# actually hits the limit), key B from the highest (for the two-key comparison).
# Override with MAAS_SUBSCRIPTION / MAAS_SUBSCRIPTION_B; key lifetime MAAS_KEY_EXPIRES (default 168h).
if [ -n "$FIRST_MODEL_NAME" ] && is_rhoai_34_or_higher; then
    _subs=$(oc get maassubscriptions.maas.opendatahub.io -n models-as-a-service -o json 2>/dev/null | jq -r \
        --arg n "$FIRST_MODEL_NAME" --arg ns "$FIRST_MODEL_NS" '[.items[] | select(.status.phase=="Active")
          | select(any(.spec.modelRefs[]?; .name==$n and .namespace==$ns))
          | {n: .metadata.name, l: ([.spec.modelRefs[] | select(.name==$n) | .tokenRateLimits[0].limit // 0][0])}]
          | sort_by(.l) | map(.n) | join(" ")' 2>/dev/null)
    _sub_a="${MAAS_SUBSCRIPTION:-$(echo "$_subs" | awk '{print $1}')}"
    _sub_b="${MAAS_SUBSCRIPTION_B:-$(echo "$_subs" | awk '{print $NF}')}"
    if [ -z "$_sub_a" ]; then
        print_warning "No Active MaaS subscription for ${FIRST_MODEL_NS}/${FIRST_MODEL_NAME}: notebooks need MAAS_API_KEY set by hand"
    else
        # Reuse the existing maas-api-keys Secret when it still matches (same subscriptions,
        # not close to expiry, keys still accepted). Minting new keys every run changes the
        # Secret resourceVersion and restarts every workbench. MAAS_KEY_ROTATE=1 forces a mint.
        _reuse_keys=false
        _key_exp="${MAAS_KEY_EXPIRES:-168h}"
        if [ "${MAAS_KEY_ROTATE:-0}" != "1" ]; then
            _sec_json=$(oc get secret maas-api-keys -n "$NAMESPACE" -o json 2>/dev/null || true)
            if [ -n "$_sec_json" ]; then
                _ann_subs=$(printf '%s' "$_sec_json" | jq -r '.metadata.annotations["toolkit.rhoai/maas-subscriptions"] // empty' 2>/dev/null || true)
                _ann_exp=$(printf '%s' "$_sec_json" | jq -r '.metadata.annotations["toolkit.rhoai/maas-key-expires-at"] // empty' 2>/dev/null || true)
                # Annotation lists the subscriptions actually minted ("A,B", or "A," when key B
                # was not mintable or B == A), so an unmintable B does not force a re-mint every run.
                if { [ "$_ann_subs" = "${_sub_a},${_sub_b}" ] || [ "$_ann_subs" = "${_sub_a}," ]; } \
                    && [[ "$_ann_exp" =~ ^[0-9]+$ ]] \
                    && [ "$_ann_exp" -gt $(( $(date +%s) + 86400 )) ]; then
                    _reuse_keys=true
                    _keys_to_check=$(printf '%s' "$_sec_json" | jq -r '.data.MAAS_API_KEY // empty | @base64d' 2>/dev/null || true)
                    [ -n "$_keys_to_check" ] || _reuse_keys=false
                    if [ "$_ann_subs" = "${_sub_a},${_sub_b}" ] && [ "$_sub_b" != "$_sub_a" ]; then
                        _key_b_old=$(printf '%s' "$_sec_json" | jq -r '.data.MAAS_API_KEY_B // empty | @base64d' 2>/dev/null || true)
                        [ -n "$_key_b_old" ] || _reuse_keys=false
                        _keys_to_check="${_keys_to_check}
${_key_b_old}"
                    fi
                    if [ "$_reuse_keys" = true ]; then
                        while IFS= read -r _k; do
                            [ -z "$_k" ] && continue
                            _code=$(curl -sk -o /dev/null -w '%{http_code}' "$MAAS_ENDPOINT_URL/v1/models" -H "Authorization: Bearer $_k" 2>/dev/null || true)
                            [ "$_code" = "200" ] || _reuse_keys=false
                        done <<< "$_keys_to_check"
                    fi
                fi
            fi
            _sec_json="" _keys_to_check="" _key_b_old="" _k=""
        fi

        if [ "$_reuse_keys" = true ]; then
            print_info "Reusing existing MaaS API keys (secret maas-api-keys; MAAS_KEY_ROTATE=1 to re-mint)"
            attach_secret_to_notebooks "$NAMESPACE" maas-api-keys
        else
            _key_a=$(get_maas_api_key "$_sub_a" "$_key_exp" 2>/dev/null || true)
            _key_b=""
            [ "$_sub_b" != "$_sub_a" ] && _key_b=$(get_maas_api_key "$_sub_b" "$_key_exp" 2>/dev/null || true)
            if [ -n "$_key_a" ]; then
                oc create secret generic maas-api-keys -n "$NAMESPACE" \
                    --from-literal=MAAS_API_KEY="$_key_a" \
                    ${_key_b:+--from-literal=MAAS_API_KEY_B="$_key_b"} \
                    --dry-run=client -o yaml | oc apply -f - >/dev/null
                if [[ "$_key_exp" =~ ^[0-9]+h$ ]]; then
                    _exp_epoch=$(( $(date +%s) + ${_key_exp%h} * 3600 ))
                    oc annotate secret maas-api-keys -n "$NAMESPACE" --overwrite \
                        "toolkit.rhoai/maas-subscriptions=${_sub_a},${_key_b:+${_sub_b}}" \
                        "toolkit.rhoai/maas-key-expires-at=${_exp_epoch}" >/dev/null
                fi
                oc label secret maas-api-keys -n "$NAMESPACE" toolkit.rhoai/notebook-env=true --overwrite >/dev/null
                attach_secret_to_notebooks "$NAMESPACE" maas-api-keys
                print_success "MaaS API keys created (A: ${_sub_a}${_key_b:+, B: ${_sub_b}}, expire in ${_key_exp}) -> secret maas-api-keys"
            else
                print_warning "Could not mint a MaaS API key for subscription ${_sub_a}; set MAAS_API_KEY by hand"
            fi
        fi
    fi
fi
_restart_notebooks_on_env_change "$NAMESPACE"   # no-op if the key step already applied the new env

# --- Retry the repo clone in case the workbench wasn't Running yet when
# ensure_workbench's wait_for_workbench call ran above -- cheap no-op
# otherwise (already cloned, or still not Running).
clone_if_missing "$NAMESPACE" "rate-limit-testing"

echo ""
echo "  Next steps:"
echo "  1. The 'rate-limit-testing' workbench + RHOAI-Toolkit clone are created"
echo "     automatically above. If it wasn't Running in time, run:"
echo "       ./scripts/clone-toolkit-in-workbenches.sh -n $NAMESPACE"
echo "  2. In the workbench terminal, navigate to the notebook:"
echo "     cd RHOAI-Toolkit/demo/maas-ratelimit-demo"
echo "     # Open maas-ratelimit-test.ipynb"
echo ""
echo "  3. Generate an API key:"
echo "     RHOAI Dashboard > Gen AI Studio > API Keys > Create API key"
echo "     (must be scoped to a MaaSSubscription for '${FIRST_MODEL_NAME:-<model>}')"
echo ""
echo "  4. In the notebook, set (or leave blank to auto-pick up the injected env):"
echo "     API_KEY = \"sk-oai-your-key-here\""
echo "     MODEL_ID = \"${MODEL_ID:-<see /v1/models>}\""
echo "     MAAS_ENDPOINT = \"${MAAS_ENDPOINT_URL}\""
echo ""
if [ "$MAAS_ROUTING" = "body" ]; then
    echo "  Routing: body-based (opt-in) -- single endpoint \${MAAS_ENDPOINT}/v1/chat/completions,"
    echo "  model id goes in the request body (\"model\": \"${MODEL_ID}\")."
else
    echo "  Routing: per-model URL (default) -- \${MAAS_ENDPOINT}/${FIRST_MODEL_NS}/${FIRST_MODEL_NAME}/v1/chat/completions"
    if is_rhoai_35_or_higher; then
        echo "  (body-based routing also available on 3.5+: export MAAS_ROUTING=body before deploying)"
    fi
fi
echo ""
echo "  The notebook tests:"
echo "  - API key authentication"
echo "  - Token rate limit enforcement (HTTP 429)"
echo "  - Burst vs sustained load patterns"
echo "  - Multi-subscription comparison"
echo ""
