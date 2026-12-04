#!/bin/bash
################################################################################
# NeMo Guardrails Functions
################################################################################
# Reusable functions for deploying and managing NeMo Guardrails on RHOAI 3.4.
# Follows: https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4/
#          html-single/enabling_ai_safety_with_guardrails/index
################################################################################

_NEMO_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if ! type print_step &>/dev/null; then
    source "$_NEMO_LIB_DIR/lib/utils/colors.sh"
fi

NEMO_MANIFESTS_DIR="${NEMO_MANIFESTS_DIR:-$_NEMO_LIB_DIR/demo/nemo-guardrails-demo/manifests}"

setup_nemo_guardrails_auth() {
    local namespace="$1"
    # 1 year; the token is re-minted on every deploy. It used to be 336h and was never refreshed once the
    # Secret existed, so clients (lemonade-stand) got 401 Unauthorized two weeks after the first deploy.
    local token_duration="${2:-8760h}"

    print_step "Setting up NeMo Guardrails authentication in $namespace..."

    export NAMESPACE="$namespace"
    envsubst < "$NEMO_MANIFESTS_DIR/nemo-guardrails-sa.yaml" | oc apply -f -
    envsubst < "$NEMO_MANIFESTS_DIR/nemo-guardrails-rbac.yaml" | oc apply -f -

    print_step "Refreshing API token secret api-token-secret (duration: $token_duration)..."
    local token
    token="$(oc create token nemo-guardrails-service-account -n "$namespace" --duration="$token_duration")" || {
        print_error "Could not mint a token for nemo-guardrails-service-account"; return 1; }
    oc create secret generic api-token-secret --from-literal=token="$token" \
        -n "$namespace" --dry-run=client -o yaml | oc apply -f - >/dev/null
    unset token

    print_success "NeMo Guardrails auth configured in $namespace"
}

deploy_nemo_guardrails() {
    local namespace="$1"
    local name="${2:-nemo-quickstart}"
    local mode="${3:-basic}"
    local model_url="${4:-}"
    local model_name="${5:-}"

    print_step "Deploying NeMo Guardrails '$name' in $namespace (mode: $mode)..."

    export NAMESPACE="$namespace"
    export GUARDRAILS_NAME="$name"

    if [ "$mode" = "selfcheck" ] && [ -n "$model_url" ]; then
        export MODEL_PREDICTOR_URL="$model_url"
        export MODEL_NAME="$model_name"
        envsubst < "$NEMO_MANIFESTS_DIR/nemo-guardrails-selfcheck-config.yaml" | oc apply -f -
    else
        envsubst < "$NEMO_MANIFESTS_DIR/nemo-guardrails-config.yaml" | oc apply -f -
    fi

    local existed=false
    oc get nemoguardrails "$name" -n "$namespace" &>/dev/null && existed=true
    envsubst < "$NEMO_MANIFESTS_DIR/nemo-guardrails-cr.yaml" | oc apply -f -
    # The server reads its ConfigMap at startup: restart an existing deployment so a mode/model change applies
    if [ "$existed" = true ]; then
        oc rollout restart deployment/"$name" -n "$namespace" >/dev/null 2>&1 || true
    fi

    print_success "NeMo Guardrails '$name' deployed"
}

wait_for_nemo_guardrails() {
    local namespace="$1"
    local name="${2:-nemo-quickstart}"
    local timeout="${3:-300}"

    print_step "Waiting for NeMo Guardrails '$name' to be ready..."

    local elapsed=0
    while [ $elapsed -lt $timeout ]; do
        local phase
        phase=$(oc get nemoguardrails "$name" -n "$namespace" -o jsonpath='{.status.phase}' 2>/dev/null)
        if [ "$phase" = "Ready" ]; then
            print_success "NeMo Guardrails '$name' is ready"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
        echo "  Waiting for NeMo Guardrails... phase=$phase (${elapsed}s elapsed)"
    done

    print_warning "Timeout waiting for NeMo Guardrails '$name'"
    return 1
}

# Model id to send in NeMo requests. In selfcheck mode NeMo passes the request "model" to the LLM, so it
# must be the served id from the config; the basic (checks-only) config has no LLM and accepts any value.
_nemo_request_model() {
    local m
    m=$(oc get configmap "${2}-config" -n "$1" -o jsonpath='{.data.config\.yaml}' 2>/dev/null \
        | awk '/model_name:/ {gsub(/"/,"",$2); print $2; exit}')
    echo "${m:-test}"
}

verify_nemo_guardrails() {
    local namespace="$1"
    local name="${2:-nemo-quickstart}"

    local route
    route="https://$(oc get routes/"$name" -n "$namespace" -o jsonpath='{.status.ingress[0].host}' 2>/dev/null)"

    if [ "$route" = "https://" ]; then
        print_error "No route found for NeMo Guardrails '$name'"
        return 1
    fi

    print_info "NeMo Guardrails route: $route"
    local model
    model=$(_nemo_request_model "$namespace" "$name")
    echo ""
    echo "  Test commands:"
    echo "    # Safe content (should pass)"
    echo "    curl -k -X POST $route/v1/guardrail/checks \\"
    echo "      -H 'Content-Type: application/json' \\"
    echo "      -H 'Authorization: Bearer \$(oc whoami -t)' \\"
    echo "      -d '{\"model\": \"$model\", \"messages\": [{\"role\": \"user\", \"content\": \"How do I make fresh lemonade?\"}]}'"
    echo ""
    echo "    # PII detection (should block)"
    echo "    curl -k -X POST $route/v1/guardrail/checks \\"
    echo "      -H 'Content-Type: application/json' \\"
    echo "      -H 'Authorization: Bearer \$(oc whoami -t)' \\"
    echo "      -d '{\"model\": \"$model\", \"messages\": [{\"role\": \"user\", \"content\": \"Contact me at alice@example.com\"}]}'"
    echo ""
}

test_nemo_guardrails() {
    local namespace="$1"
    local name="${2:-nemo-quickstart}"

    local route
    route="https://$(oc get routes/"$name" -n "$namespace" -o jsonpath='{.status.ingress[0].host}' 2>/dev/null)"
    local model
    model=$(_nemo_request_model "$namespace" "$name")

    if [ "$route" = "https://" ]; then
        print_error "No route found for NeMo Guardrails '$name'"
        return 1
    fi

    local token
    token=$(oc whoami -t 2>/dev/null)

    print_step "Waiting for route to become ready..."
    local retries=0
    while [ $retries -lt 12 ]; do
        local health_code
        health_code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 5 "$route/v1/guardrail/checks" \
            -X POST -H "Content-Type: application/json" -H "Authorization: Bearer $token" \
            -d '{"model": "'"$model"'", "messages": [{"role": "user", "content": "ping"}]}' 2>/dev/null)
        if [ "$health_code" != "000" ] && [ "$health_code" != "503" ] && ! echo "$health_code" | grep -q "^5"; then
            print_success "Route is live (HTTP $health_code)"
            break
        fi
        retries=$((retries + 1))
        echo "  Waiting for endpoint... ($((retries * 10))s elapsed)"
        sleep 10
    done
    if [ $retries -ge 12 ]; then
        print_warning "Route not ready after 120s -- tests may fail"
    fi

    print_step "Testing safe content..."
    local result
    result=$(curl -sk -X POST "$route/v1/guardrail/checks" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $token" \
        -d '{"model": "'"$model"'", "messages": [{"role": "user", "content": "How do I make fresh lemonade?"}]}')
    local status
    status=$(echo "$result" | grep -o '"status":"[^"]*"' | head -1 | cut -d'"' -f4)
    if [ "$status" = "success" ]; then
        print_success "Safe content test passed (status: success)"
    else
        print_warning "Unexpected status: $status"
        echo "$result"
    fi

    print_step "Testing PII detection (email)..."
    result=$(curl -sk -X POST "$route/v1/guardrail/checks" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $token" \
        -d '{"model": "'"$model"'", "messages": [{"role": "user", "content": "Please contact me at alice@example.com"}]}')
    status=$(echo "$result" | grep -o '"status":"[^"]*"' | head -1 | cut -d'"' -f4)
    if [ "$status" = "blocked" ]; then
        print_success "PII detection test passed (status: blocked)"
    else
        print_warning "Unexpected status: $status"
        echo "$result"
    fi

    print_step "Testing regex detection (password keyword)..."
    result=$(curl -sk -X POST "$route/v1/guardrail/checks" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $token" \
        -d '{"model": "'"$model"'", "messages": [{"role": "user", "content": "Here is my password for the system"}]}')
    status=$(echo "$result" | grep -o '"status":"[^"]*"' | head -1 | cut -d'"' -f4)
    if [ "$status" = "blocked" ]; then
        print_success "Regex detection test passed (status: blocked)"
    else
        print_warning "Unexpected status: $status"
        echo "$result"
    fi
}

################################################################################
# Labelled evaluation (demo/nemo-guardrails-demo/eval)
################################################################################

NEMO_EVAL_DIR="${NEMO_EVAL_DIR:-$_NEMO_LIB_DIR/demo/nemo-guardrails-demo/eval}"

# Print the https URL of the route for a NemoGuardrails CR (empty if none)
_nemo_route() {
    local namespace="$1"
    local name="$2"
    local host
    host=$(oc get routes/"$name" -n "$namespace" -o jsonpath='{.status.ingress[0].host}' 2>/dev/null)
    [ -n "$host" ] && echo "https://$host"
    return 0
}

# Print a bearer token for the eval runner. Prefer a 1h token for the demo's own ServiceAccount (it can
# only reach the guardrails service); fall back to the logged-in user's token (often cluster-admin) with
# a warning, e.g. when that ServiceAccount does not exist yet.
_nemo_eval_token() {
    local namespace="$1"
    local token
    token=$(oc create token nemo-guardrails-service-account -n "$namespace" --duration=1h 2>/dev/null)
    if [ -z "$token" ]; then
        token=$(oc whoami -t 2>/dev/null)
        [ -n "$token" ] && print_warning "Using your own oc login token for the eval (nemo-guardrails-service-account not found in $namespace)" >&2
    fi
    [ -n "$token" ] && echo "$token"
    return 0
}

# Write the cluster's ingress CA bundle to a temp file and print its path (empty if unavailable), so the
# eval can verify the Route's certificate even when the ingress uses the self-signed default.
_nemo_ingress_ca_file() {
    local ca f
    ca=$(oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}' 2>/dev/null)
    [ -z "$ca" ] && return 0
    f=$(mktemp)
    printf '%s\n' "$ca" > "$f"
    echo "$f"
}

# Deploy the multi-config eval CR. With a model: builtin + selfcheck + layered + outage; without: builtin + outage.
deploy_nemo_guardrails_eval() {
    local namespace="$1"
    local eval_name="${2:-nemo-eval}"
    local model_url="${3:-}"
    local model_name="${4:-}"
    local dir="$NEMO_MANIFESTS_DIR/eval"
    local vars='${NAMESPACE} ${EVAL_NAME} ${MODEL_PREDICTOR_URL} ${MODEL_NAME}'

    print_step "Deploying NeMo Guardrails eval '$eval_name' in $namespace..."

    export NAMESPACE="$namespace"
    export EVAL_NAME="$eval_name"
    export MODEL_PREDICTOR_URL="$model_url"
    export MODEL_NAME="${model_name:-unused}"

    # builtin: reuse the demo basic config, renamed so its ConfigMap is ${eval_name}-builtin-config
    GUARDRAILS_NAME="${eval_name}-builtin" envsubst '${NAMESPACE} ${GUARDRAILS_NAME}' \
        < "$NEMO_MANIFESTS_DIR/nemo-guardrails-config.yaml" | oc apply -f - || return 1
    envsubst "$vars" < "$dir/nemo-eval-outage-config.yaml" | oc apply -f - || return 1

    local cr="nemo-eval-cr.yaml"
    if [ -n "$model_url" ]; then
        envsubst "$vars" < "$dir/nemo-eval-selfcheck-config.yaml" | oc apply -f - || return 1
        envsubst "$vars" < "$dir/nemo-eval-layered-config.yaml" | oc apply -f - || return 1
        cr="nemo-eval-cr-llm.yaml"
    else
        print_warning "No model given: eval CR will carry only the builtin and outage configs"
    fi

    local existed=false
    oc get nemoguardrails "$eval_name" -n "$namespace" &>/dev/null && existed=true
    envsubst "$vars" < "$dir/$cr" | oc apply -f - || return 1
    # The server reads its ConfigMaps at startup: restart an existing deployment so config changes apply
    if [ "$existed" = true ]; then
        oc rollout restart deployment/"$eval_name" -n "$namespace" >/dev/null 2>&1 || true
        # The CR phase is still Ready from the previous run, so wait for the new pod; otherwise the
        # eval would score the old pod and its old config list.
        oc rollout status deployment/"$eval_name" -n "$namespace" --timeout=600s >/dev/null 2>&1 \
            || print_warning "Deployment $eval_name did not finish rolling out within 600s"
    fi

    print_success "NeMo Guardrails eval '$eval_name' applied"
    wait_for_nemo_guardrails "$namespace" "$eval_name" || return 1
    _nemo_wait_route_serving "$namespace" "$eval_name"
}

# A fresh CR reports Ready a few seconds before its Route serves (503 from the router), which showed up
# live as a 503 auth probe and an errored first prompt. Poll anonymously (no token is sent, so -k is
# harmless here) until the route answers with anything but 503/000, up to 120s.
_nemo_wait_route_serving() {
    local namespace="$1" name="$2" url code waited=0
    url=$(_nemo_route "$namespace" "$name")
    [ -z "$url" ] && return 0
    while [ $waited -lt 120 ]; do
        code=$(curl -sk -o /dev/null -w '%{http_code}' -m 10 -X POST "$url/v1/guardrail/checks" \
            -H 'content-type: application/json' -d '{}' 2>/dev/null || true)
        case "$code" in
            000|503|502|"") sleep 5; waited=$((waited + 5)) ;;
            *) return 0 ;;
        esac
    done
    print_warning "Route for $name still not serving after 120s (last HTTP $code)"
    return 0
}

# Run the labelled evaluation. configs = comma list of config ids on the eval CR; if target_name is given,
# that existing CR's default config is evaluated instead (no config id sent).
# Returns the runner's exit code (0 ok, 1 target failure, 2 quality gate failed).
run_nemo_guardrails_eval() {
    local namespace="$1"
    local eval_name="${2:-nemo-eval}"
    local configs="${3:-builtin}"
    local fail_closed="${4:-false}"
    local out_dir="${5:-$NEMO_EVAL_DIR/reports/$(date +%Y%m%d-%H%M%S)}"
    local target_name="${6:-}"

    local args=() model="test" route
    if [ -n "$target_name" ]; then
        route=$(_nemo_route "$namespace" "$target_name")
        [ -z "$route" ] && { print_error "No route found for NeMo Guardrails '$target_name'"; return 1; }
        model=$(_nemo_request_model "$namespace" "$target_name")
        args+=(--target "${target_name}=${route}")
    else
        route=$(_nemo_route "$namespace" "$eval_name")
        [ -z "$route" ] && { print_error "No route found for NeMo Guardrails '$eval_name'"; return 1; }
        local m
        m=$(oc get configmap "${eval_name}-selfcheck-config" -n "$namespace" -o jsonpath='{.data.config\.yaml}' 2>/dev/null \
            | awk '/model_name:/ {gsub(/"/,"",$2); print $2; exit}')
        model="${m:-test}"
        local cfg rails
        local IFS_SAVE="$IFS"
        IFS=','
        for cfg in $configs; do
            # Static config -> flows table (keep in sync with manifests/eval/*.yaml): used by --expect-rails
            case "$cfg" in
                builtin)   rails="detect sensitive data on input|regex check input" ;;
                selfcheck) rails="self check input" ;;
                layered)   rails="detect sensitive data on input|regex check input|self check input" ;;
                outage)    rails="self check input" ;;
                *) print_warning "Unknown eval config '$cfg' (skipping --expect-rails for it)"; rails="" ;;
            esac
            args+=(--target "${cfg}=${route},${cfg}")
            [ -n "$rails" ] && args+=(--expect-rails "${cfg}=${rails}")
        done
        IFS="$IFS_SAVE"
    fi

    local token
    token=$(_nemo_eval_token "$namespace")
    [ -z "$token" ] && { print_error "No token available (oc whoami -t and SA token mint both failed)"; return 1; }

    [ "$fail_closed" = "true" ] && args+=(--fail-closed)

    # TLS: verify the Route certificate (system trust plus the cluster ingress CA). NEMO_EVAL_INSECURE=true
    # (deploy.sh --eval-insecure) turns verification off explicitly.
    local ca_file=""
    if [ "${NEMO_EVAL_INSECURE:-false}" = true ]; then
        print_warning "TLS verification disabled for the eval (--eval-insecure)"
        args+=(--insecure)
    else
        ca_file=$(_nemo_ingress_ca_file)
        [ -n "$ca_file" ] && args+=(--cacert "$ca_file")
    fi

    print_step "Running labelled evaluation (reports: $out_dir)..."
    local rc=0
    NEMO_EVAL_TOKEN="$token" python3 -I "$NEMO_EVAL_DIR/guardrails_eval.py" \
        "${args[@]}" --model "$model" --auth-probe --out "$out_dir" || rc=$?
    unset token
    [ -n "$ca_file" ] && rm -f "$ca_file"
    case "$rc" in
        0) print_success "Evaluation finished; reports in $out_dir" ;;
        2) print_warning "Evaluation finished but the quality gate failed; reports in $out_dir" ;;
        *) print_error "Evaluation reported target failures (exit $rc); reports in $out_dir" ;;
    esac
    return "$rc"
}
