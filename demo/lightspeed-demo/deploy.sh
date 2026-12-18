#!/bin/bash
# OpenShift Lightspeed + MCP Troubleshooting Demo
# Deploys a broken app and configures Lightspeed to troubleshoot and fix it
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$REPO_ROOT/lib/utils/colors.sh" 2>/dev/null || true
source "$REPO_ROOT/lib/functions/notebook-env.sh" 2>/dev/null || true
source "$REPO_ROOT/lib/utils/common.sh"
source "$REPO_ROOT/lib/functions/operators.sh"
source "$REPO_ROOT/demo/lib/rhoai-detect.sh"

DEMO_NAMESPACE="${DEMO_NAMESPACE:-lightspeed-demo}"
MCP_SERVER_NAMESPACE="${MCP_SERVER_NAMESPACE:-0-test}"
MCP_SERVER_NAME="${MCP_SERVER_NAME:-oc-mcp-server}"
OLS_CREDENTIALS_SECRET="${OLS_CREDENTIALS_SECRET:-ols-model-credentials}"
# Model selection (flags override auto-detection); MaaS subscription used to mint the model API key
OLS_MODEL_ARG=""
OLS_MODEL_NS_ARG=""
OLS_MAAS_SUBSCRIPTION="${OLS_MAAS_SUBSCRIPTION:-gpt-oss-20b-premium}"
OLS_MAAS_KEY_EXPIRES="${OLS_MAAS_KEY_EXPIRES:-2160h}"
OLS_MODEL_KIND=""
OLS_MODEL_NS=""
OLS_API_KEY=""
EMBED_RE='bge|e5-|embed|nomic-embed'
OLS_MIN_CONTEXT=8192

echo_info() { echo -e "${BLUE:-}[INFO]${NC:-} $*"; }
echo_success() { echo -e "${GREEN:-}[OK]${NC:-} $*"; }
echo_warn() { echo -e "${YELLOW:-}[WARN]${NC:-} $*"; }
echo_error() { echo -e "${RED:-}[ERROR]${NC:-} $*"; }

print_banner() {
    echo ""
    echo "=============================================="
    echo "  OpenShift Lightspeed Troubleshooting Demo"
    echo "=============================================="
    echo ""
}

check_prerequisites() {
    echo_info "Checking prerequisites..."

    if ! oc whoami &>/dev/null; then
        echo_error "Not logged into OpenShift. Please run 'oc login' first."
        exit 1
    fi

    if ! command -v jq &>/dev/null; then
        echo_error "jq is required but not installed."
        exit 1
    fi

    # Capture into a variable before grep -q: under `set -o pipefail`, grep -q exits
    # as soon as it finds a match, which can SIGPIPE `oc get csv` mid-write and make
    # the whole pipeline report failure even though the match succeeded.
    local lightspeed_csvs ols_csv_line ols_major
    lightspeed_csvs="$(oc get csv -n openshift-lightspeed --no-headers 2>/dev/null || true)"
    if ! grep -q "lightspeed-operator.*Succeeded" <<< "$lightspeed_csvs"; then
        echo_warn "OpenShift Lightspeed operator not found; installing it automatically."
        echo_warn "NOTE: this adds the Lightspeed console plugin to the OpenShift web console for ALL users."
        echo_warn "Cleanup leaves the operator installed; uninstall commands are printed by '$0 cleanup'."
        install_lightspeed_operator || { echo_error "Lightspeed operator install failed."; exit 1; }
        lightspeed_csvs="$(oc get csv -n openshift-lightspeed --no-headers 2>/dev/null || true)"
    fi

    ols_csv_line="$(grep "lightspeed-operator" <<< "$lightspeed_csvs" | head -1 || true)"
    ols_major="$(sed -n 's/^lightspeed-operator\.v\([0-9]\{1,\}\)\..*/\1/p' <<< "$ols_csv_line")"
    if [[ -n "$ols_major" && "$ols_major" -ge 3 ]]; then
        echo_warn "Lightspeed operator major version is $ols_major; this demo (OLSConfig fields) was validated on 2.0.3 (OCP 4.22)."
    fi

    if ! oc get olsconfig cluster &>/dev/null; then
        echo_warn "No OLSConfig found. Will create one."
    fi

    echo_success "Prerequisites met"
}

# Print the --max-model-len value found in any string of the given resource JSON (stdin), if present.
_max_model_len_from_args() {
    jq -r '[.. | strings] as $a
        | ( [$a[] | select(startswith("--max-model-len=")) | split("=")[1]]
          + [range(0; ($a|length) - 1) | select($a[.] == "--max-model-len") | $a[. + 1]] )
        | first // empty' 2>/dev/null
}

detect_model() {
    echo_info "Detecting available model for Lightspeed..."

    local name="$OLS_MODEL_ARG" ns="$OLS_MODEL_NS_ARG" kind="" url="" model_id="" ctx="" res_json=""

    if [[ -n "$name" ]]; then
        # Explicit --model: find it (in --model-ns, or anywhere)
        if [[ -z "$ns" ]]; then
            ns=$(oc get llminferenceservice -A -o json 2>/dev/null | jq -r --arg n "$name" '[.items[] | select(.metadata.name==$n)][0].metadata.namespace // empty')
            [[ -n "$ns" ]] && kind=llmisvc
            if [[ -z "$ns" ]]; then
                ns=$(oc get inferenceservice -A -o json 2>/dev/null | jq -r --arg n "$name" '[.items[] | select(.metadata.name==$n)][0].metadata.namespace // empty')
                [[ -n "$ns" ]] && kind=isvc
            fi
        elif oc get llminferenceservice "$name" -n "$ns" &>/dev/null; then
            kind=llmisvc
        elif oc get inferenceservice "$name" -n "$ns" &>/dev/null; then
            kind=isvc
        fi
        if [[ -z "$kind" ]]; then
            echo_error "Model '$name' not found as an LLMInferenceService or InferenceService${ns:+ in $ns}."
            exit 1
        fi
    else
        # Prefer an LLMInferenceService behind MaaS (has a gateway-external address); gpt-oss-20b first
        local pick
        pick=$(oc get llminferenceservice -A -o json 2>/dev/null | jq -r '
            [.items[] | select([.status.addresses[]? | select(.name=="gateway-external")] | length > 0)]
            | (map(select(.metadata.name=="gpt-oss-20b")) + .)[0]
            | select(. != null) | "\(.metadata.namespace) \(.metadata.name)"')
        if [[ -n "$pick" ]]; then
            ns="${pick%% *}"; name="${pick##* }"; kind=llmisvc
        else
            # Classic InferenceService, skipping embedding models
            pick=$(oc get inferenceservice -A -o json 2>/dev/null | jq -r --arg re "$EMBED_RE" '
                [.items[] | select(.metadata.name | test($re) | not)][0]
                | select(. != null) | "\(.metadata.namespace) \(.metadata.name)"')
            if [[ -n "$pick" ]]; then
                ns="${pick%% *}"; name="${pick##* }"; kind=isvc
            fi
        fi
        if [[ -z "$name" ]]; then
            echo_error "No LLMInferenceService or (non-embedding) InferenceService found. Deploy a model first or use --model/--model-ns."
            exit 1
        fi
    fi

    if [[ "$kind" == "llmisvc" ]]; then
        res_json=$(oc get llminferenceservice "$name" -n "$ns" -o json)
        # gateway-external address ending in /<ns>/<name> (MaaS per-model path)
        url=$(jq -r --arg p "/$ns/$name" '[.status.addresses[]? | select(.name=="gateway-external") | select(.url | endswith($p))][0].url // empty' <<< "$res_json")
        if [[ -z "$url" ]]; then
            echo_error "No gateway-external address (ending in /$ns/$name) on LLMInferenceService $name; is it behind the MaaS gateway and Ready?"
            exit 1
        fi
        url="${url%/}"
        model_id=$(jq -r '.spec.model.name // empty' <<< "$res_json")
        [[ -z "$model_id" ]] && model_id="$name"
        ctx=$(_max_model_len_from_args <<< "$res_json")
        if ! jq -e '[.. | strings] | index("--enable-auto-tool-choice")' <<< "$res_json" >/dev/null 2>&1; then
            echo_warn "$name has no --enable-auto-tool-choice in its vLLM args: Lightspeed MCP tool calls will likely fail."
        fi
        # MaaS API key (needed to query /v1/models and stored as the provider credential)
        OLS_API_KEY=$(get_maas_api_key "$OLS_MAAS_SUBSCRIPTION" "$OLS_MAAS_KEY_EXPIRES" 2>/dev/null || true)
        if [[ -z "$OLS_API_KEY" ]]; then
            OLS_API_KEY=$(get_maas_api_key "$OLS_MAAS_SUBSCRIPTION" "168h" 2>/dev/null || true)
        fi
        if [[ -z "$OLS_API_KEY" ]]; then
            echo_error "Could not mint a MaaS API key for subscription '$OLS_MAAS_SUBSCRIPTION'. Check --maas-subscription and that MaaS is deployed."
            exit 1
        fi
        if [[ -z "$ctx" ]]; then
            ctx=$(curl -sk -H "Authorization: Bearer $OLS_API_KEY" "${url}/v1/models" 2>/dev/null | jq -r '.data[0].max_model_len // empty' 2>/dev/null || true)
        fi
    else
        res_json=$(oc get inferenceservice "$name" -n "$ns" -o json)
        # .status.url is an external route reachable from this shell
        url=$(jq -r '.status.url // empty' <<< "$res_json")
        if [[ -z "$url" ]]; then
            echo_error "InferenceService $name has no .status.url yet (is it Ready?)."
            exit 1
        fi
        url="${url%/}"
        local models_json
        models_json=$(curl -sk "${url}/v1/models" 2>/dev/null || true)
        model_id=$(jq -r '.data[0].id // empty' <<< "$models_json" 2>/dev/null || true)
        [[ -z "$model_id" ]] && model_id="$name"
        ctx=$(_max_model_len_from_args <<< "$res_json")
        if [[ -z "$ctx" ]]; then
            ctx=$(jq -r '.data[0].max_model_len // empty' <<< "$models_json" 2>/dev/null || true)
        fi
    fi

    # OLSConfig's contextWindowSize defaults to something larger than most models support, and the prompt
    # plus MCP tool definitions need room: refuse models below the minimum.
    if [[ -z "$ctx" ]]; then
        echo_warn "Could not determine the model context length; assuming $OLS_MIN_CONTEXT."
        ctx="$OLS_MIN_CONTEXT"
    fi
    if [[ "$ctx" -lt "$OLS_MIN_CONTEXT" ]]; then
        echo_error "Model $name has a context length of $ctx (< $OLS_MIN_CONTEXT). Lightspeed + MCP tools need at least $OLS_MIN_CONTEXT."
        echo_error "Pick another model with --model/--model-ns (e.g. the MaaS gpt-oss-20b)."
        exit 1
    fi
    OLS_CONTEXT_WINDOW_SIZE="$ctx"
    export OLS_CONTEXT_WINDOW_SIZE

    OLS_MODEL_KIND="$kind"
    OLS_MODEL_NS="$ns"
    export OLS_MODEL_NAME="$model_id"
    export OLS_MODEL_URL="${url}/v1"
    export OLS_PROVIDER_NAME="${name}"
    export OLS_CREDENTIALS_SECRET="ols-model-credentials"

    echo_success "Using model: $OLS_MODEL_NAME ($OLS_MODEL_URL, $kind $ns/$name), context window: $OLS_CONTEXT_WINDOW_SIZE"
}

setup_namespace() {
    echo_info "Setting up demo namespace: $DEMO_NAMESPACE"
    oc new-project "$DEMO_NAMESPACE" 2>/dev/null || oc project "$DEMO_NAMESPACE" 2>/dev/null
    echo_success "Namespace ready"
}

setup_credentials() {
    echo_info "Creating credentials secret for Lightspeed..."

    if [[ "$OLS_MODEL_KIND" == "llmisvc" ]]; then
        # MaaS-served model: the provider credential is the MaaS API key minted in detect_model
        oc create secret generic "$OLS_CREDENTIALS_SECRET" \
            -n openshift-lightspeed \
            --from-literal="apitoken=${OLS_API_KEY}" \
            --dry-run=client -o yaml | oc apply -f -
        echo_success "Credentials secret created (MaaS API key, subscription $OLS_MAAS_SUBSCRIPTION, expires in $OLS_MAAS_KEY_EXPIRES)"
        return
    fi

    local auth_enabled
    auth_enabled=$(oc get inferenceservice "$OLS_PROVIDER_NAME" -n "$OLS_MODEL_NS" -o jsonpath='{.metadata.annotations.security\.opendatahub\.io/enable-auth}' 2>/dev/null || echo "false")
    [[ -z "$auth_enabled" ]] && auth_enabled="false"

    if [[ "$auth_enabled" == "false" ]]; then
        oc create secret generic "$OLS_CREDENTIALS_SECRET" \
            -n openshift-lightspeed \
            --from-literal=apitoken=no-auth-required \
            --dry-run=client -o yaml | oc apply -f -
        echo_success "Credentials secret created (auth disabled on model)"
    else
        echo_warn "Model has auth enabled. You may need to manually create the secret."
        echo_warn "  oc create secret generic $OLS_CREDENTIALS_SECRET -n openshift-lightspeed --from-literal=apitoken=<your-token>"
    fi
}

configure_mcp_server() {
    echo_info "Configuring MCP server for write operations..."

    if ! oc get deployment "$MCP_SERVER_NAME" -n "$MCP_SERVER_NAMESPACE" &>/dev/null; then
        echo_warn "MCP server '$MCP_SERVER_NAME' not found in namespace '$MCP_SERVER_NAMESPACE'"
        echo_warn "Skipping custom MCP server configuration. Built-in MCP will be used (read-only)."
        export MCP_SERVER_ENABLED=false
        return
    fi

    export MCP_SERVER_NAMESPACE MCP_SERVER_NAME
    envsubst < "$SCRIPT_DIR/manifests/mcp-server-config.yaml" | oc apply -f -

    oc rollout restart deployment/"$MCP_SERVER_NAME" -n "$MCP_SERVER_NAMESPACE"
    oc rollout status deployment/"$MCP_SERVER_NAME" -n "$MCP_SERVER_NAMESPACE" --timeout=120s

    export MCP_SERVER_ENABLED=true
    echo_success "MCP server configured with write access"
}

deploy_olsconfig() {
    echo_info "Deploying OLSConfig..."

    export MCP_SERVER_NAMESPACE MCP_SERVER_NAME
    # Built-in read-only OpenShift MCP tools unless the custom write-capable server is used
    if [[ "${MCP_SERVER_ENABLED:-false}" == "true" ]]; then
        export OLS_INTROSPECTION=false
    else
        export OLS_INTROSPECTION=true
        echo_info "Using the built-in read-only OpenShift MCP tools (introspection)"
    fi
    # Small-context models need a tight tool budget; large ones must not have it
    local budget_filter='.'
    if [[ "${OLS_CONTEXT_WINDOW_SIZE:-0}" -lt 32768 ]]; then
        budget_filter='.spec.llm.providers[0].models[0].parameters.toolBudgetRatio = 0.1'
    fi
    local mcp_filter='.'
    [[ "${MCP_SERVER_ENABLED:-false}" == "true" ]] || mcp_filter='del(.spec.mcpServers)'
    local _vars='${OLS_PROVIDER_NAME} ${OLS_MODEL_URL} ${OLS_CREDENTIALS_SECRET} ${OLS_MODEL_NAME} ${OLS_CONTEXT_WINDOW_SIZE} ${MCP_SERVER_NAME} ${MCP_SERVER_NAMESPACE} ${OLS_INTROSPECTION}'
    # Render, then adjust with jq (no PyYAML needed)
    envsubst "$_vars" < "$SCRIPT_DIR/manifests/olsconfig.yaml" | \
        oc create --dry-run=client -o json -f - | \
        jq "${mcp_filter} | ${budget_filter}" | \
        oc apply -f -

    echo_info "Waiting for Lightspeed to become ready..."
    local retries=0
    while [[ $retries -lt 30 ]]; do
        local status
        status=$(oc get olsconfig cluster -o jsonpath='{.status.overallStatus}' 2>/dev/null || echo "")
        if [[ "$status" == "Ready" ]]; then
            echo_success "Lightspeed is Ready"
            return
        fi
        sleep 10
        retries=$((retries + 1))
    done
    echo_warn "Lightspeed not ready after 5 minutes. Check: oc get olsconfig cluster -o yaml"
}

deploy_broken_app() {
    echo_info "Deploying broken application (with intentional image typo)..."
    oc apply -f "$SCRIPT_DIR/manifests/broken-app.yaml"

    sleep 10
    echo ""
    echo_warn "=== BROKEN DEPLOYMENT STATUS ==="
    oc get pods -n "$DEMO_NAMESPACE"
    echo ""
    oc get events -n "$DEMO_NAMESPACE" --sort-by='.lastTimestamp' 2>/dev/null | grep -i "failed\|error\|backoff" | tail -5
    echo ""
    echo_success "Broken app deployed. Pods should be in ImagePullBackOff."
}

print_demo_instructions() {
    local console_url
    console_url=$(oc get route console -n openshift-console -o jsonpath='{.spec.host}' 2>/dev/null || echo "console-openshift-console.apps.<cluster>")

    echo ""
    echo "=============================================="
    echo "  DEMO READY"
    echo "=============================================="
    echo ""
    echo "  Console:   https://$console_url"
    echo "  Namespace: $DEMO_NAMESPACE"
    echo "  Model:     $OLS_MODEL_NAME"
    echo ""
    echo "  --- Demo Flow ---"
    echo ""
    echo "  1. Open the OpenShift Console"
    echo "  2. Navigate to Workloads > Deployments in '$DEMO_NAMESPACE'"
    echo "  3. Observe the failing 'customer-portal' deployment"
    echo "  4. Click the Lightspeed spark icon (top-right)"
    echo "  5. Ask: 'What is wrong with the customer-portal deployment"
    echo "     in lightspeed-demo? The pods are not starting.'"
    echo "  6. Lightspeed uses MCP tools to inspect pods/events"
    echo "  7. It identifies the image typo (nginxx → nginx)"
    echo "  8. Ask: 'Fix the image name for me'"
    echo "  9. Lightspeed proposes a fix → you approve it"
    echo " 10. Pods start running"
    echo ""
    echo "  --- Suggested Prompts ---"
    echo ""
    echo "  • 'Why are my pods failing in lightspeed-demo?'"
    echo "  • 'Check events for customer-portal pods'"
    echo "  • 'The image has a typo, fix it to hello-world-nginx'"
    echo ""
    echo "  --- Manual Fix (if needed) ---"
    echo ""
    echo "  oc set image deployment/customer-portal \\"
    echo "    web=quay.io/redhattraining/hello-world-nginx:latest \\"
    echo "    -n $DEMO_NAMESPACE"
    echo ""
    echo "=============================================="
}

cleanup() {
    echo_info "Cleaning up demo resources..."
    oc delete project "$DEMO_NAMESPACE" --ignore-not-found
    oc delete olsconfig cluster --ignore-not-found
    oc delete secret "$OLS_CREDENTIALS_SECRET" -n openshift-lightspeed --ignore-not-found 2>/dev/null
    echo_success "Cleanup complete"
    echo_info "The Lightspeed operator was left installed (it may be used by others). To uninstall it:"
    echo "    oc delete subscription lightspeed-operator -n openshift-lightspeed"
    echo "    oc delete csv -n openshift-lightspeed -l operators.coreos.com/lightspeed-operator.openshift-lightspeed"
    echo "    oc delete namespace openshift-lightspeed"
}

# --- Main ---
CMD=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --model) OLS_MODEL_ARG="${2:?--model needs a value}"; shift 2 ;;
        --model-ns) OLS_MODEL_NS_ARG="${2:?--model-ns needs a value}"; shift 2 ;;
        --maas-subscription) OLS_MAAS_SUBSCRIPTION="${2:?--maas-subscription needs a value}"; shift 2 ;;
        -h|--help) CMD="help"; shift ;;
        -*) echo_error "Unknown option: $1"; exit 1 ;;
        *) CMD="$1"; shift ;;
    esac
done

print_banner

case "${CMD:-deploy}" in
    deploy)
        check_prerequisites
        detect_model
        setup_namespace
        setup_credentials
        configure_mcp_server
        deploy_olsconfig
        deploy_broken_app
        print_demo_instructions
        ;;
    broken-app)
        setup_namespace
        deploy_broken_app
        ;;
    fix)
        echo_info "Applying the fix manually..."
        oc apply -f "$SCRIPT_DIR/manifests/fixed-app.yaml"
        sleep 5
        oc get pods -n "$DEMO_NAMESPACE"
        echo_success "Fixed app deployed"
        ;;
    cleanup)
        cleanup
        ;;
    help|*)
        echo "Usage: $0 {deploy|broken-app|fix|cleanup} [--model NAME] [--model-ns NS] [--maas-subscription NAME]"
        echo ""
        echo "  --model NAME / --model-ns NS   Use this model instead of auto-detecting (MaaS LLMInferenceService preferred)"
        echo "  --maas-subscription NAME       MaaS subscription for the API key (default: gpt-oss-20b-premium)"
        echo "  The Lightspeed operator is installed automatically if missing (adds a console plugin for all users)."
        echo ""
        echo "  deploy     - Full setup (Lightspeed + MCP + broken app)"
        echo "  broken-app - Deploy only the broken app (assumes Lightspeed is configured)"
        echo "  fix        - Apply the fix manually"
        echo "  cleanup    - Remove all demo resources"
        exit 1
        ;;
esac
