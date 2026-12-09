#!/bin/bash
################################################################################
# coding-agents.sh - shared helpers for the AI coding assistant demos
#   demo/devspaces-claude-demo/deploy.sh
#   demo/codeserver-opencode-workbench/deploy.sh
################################################################################
# Source this file; it defines functions only. Templates live in ./manifests and are
# rendered with envsubst and an EXPLICIT variable list (never a bare envsubst).
#
# Reuses: resolve_served_model_id, workbench_image, inject_notebook_env,
#         attach_secret_to_notebooks, get_operator_channel, get_maas_endpoint,
#         get_maas_model_id. Deliberately NOT detect_direct_llm_endpoint for Claude Code
#         (Claude needs the dedicated coding model, not whatever LLM is first in the cluster).
# Portions adapted from https://github.com/cbtham/RHAI-Workbench with the author's
# permission; modified (see NOTICE).
################################################################################

_CA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_CA_ROOT="$(cd "$_CA_DIR/../../.." && pwd)"

source "$_CA_ROOT/lib/utils/colors.sh"
source "$_CA_ROOT/lib/utils/common.sh"
source "$_CA_ROOT/lib/utils/os-compat.sh"
source "$_CA_ROOT/lib/utils/rhoai-version.sh"
source "$_CA_ROOT/lib/functions/workbench.sh"
source "$_CA_ROOT/lib/functions/notebook-env.sh"
source "$_CA_ROOT/lib/functions/hardware-profile.sh"
[ -f "$_CA_ROOT/demo/lib/rhoai-detect.sh" ] && source "$_CA_ROOT/demo/lib/rhoai-detect.sh"

CA_MANIFESTS="$_CA_DIR/manifests"
CA_PART_OF="ai-coding-demo"
CA_DEFAULT_NAMESPACE="ai-coding-demo"
CA_DEFAULT_MODEL_NAME="qwen3-8b-coding"
CA_DEFAULT_MODEL_URI="oci://registry.redhat.io/rhelai1/modelcar-qwen3-8b-fp8-dynamic:1.5"
CA_DEFAULT_MAX_MODEL_LEN="32768"

# shellcheck disable=SC1091
ca_load_versions() { set -a; source "$_CA_DIR/versions.conf"; set +a; }

# ca_envsubst_file <template> '<explicit ${VAR} list>'  -> rendered YAML on stdout
ca_envsubst_file() {
    local file="$1" vars="$2"
    [ -f "$file" ] || { print_error "Template not found: $file"; return 1; }
    envsubst "$vars" < "$file"
}

################################################################################
# Gates
################################################################################

ca_require_login() {
    if ! oc whoami &>/dev/null; then
        print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
        exit 1
    fi
}

ca_require_rhoai35() {
    if ! is_rhoai_35_or_higher; then
        print_error "These demos require RHOAI 3.5 or higher (detected: ${RHOAI_VERSION:-unknown})"
        exit 1
    fi
}

# FP8 weights need compute capability >= 8 (Ampere or newer). Refuse when no GPU node qualifies;
# warn and continue when GPU nodes exist but the NFD/GPU-operator label is absent.
ca_require_gpu() {
    local nodes with_gpu ok unlabeled
    nodes=$(oc get nodes -o json 2>/dev/null) || { print_error "Cannot list nodes"; exit 1; }
    with_gpu=$(echo "$nodes" | jq '[.items[] | select((.status.allocatable["nvidia.com/gpu"] // "0" | tonumber) > 0)] | length')
    if [ "${with_gpu:-0}" -eq 0 ]; then
        print_error "No node with allocatable nvidia.com/gpu."
        print_info "Create one: ./scripts/create-gpu-machineset.sh --instance-type g6e.xlarge --apply --replicas 1"
        exit 1
    fi
    ok=$(echo "$nodes" | jq '[.items[]
        | select((.status.allocatable["nvidia.com/gpu"] // "0" | tonumber) > 0)
        | select((.metadata.labels["nvidia.com/gpu.compute.major"] // "0" | tonumber) >= 8)] | length')
    unlabeled=$(echo "$nodes" | jq '[.items[]
        | select((.status.allocatable["nvidia.com/gpu"] // "0" | tonumber) > 0)
        | select(.metadata.labels["nvidia.com/gpu.compute.major"] == null)] | length')
    if [ "${ok:-0}" -gt 0 ]; then
        print_success "Found $ok GPU node(s) with compute capability >= 8"
    elif [ "${unlabeled:-0}" -gt 0 ]; then
        print_warning "GPU nodes lack the nvidia.com/gpu.compute.major label; cannot verify compute >= 8 (FP8 needs it). Continuing."
    else
        print_error "GPU nodes found, but none with compute capability >= 8 (FP8 model needs Ampere or newer)."
        print_info "Create one: ./scripts/create-gpu-machineset.sh --instance-type g6e.xlarge --apply --replicas 1"
        exit 1
    fi
}

################################################################################
# Small helpers
################################################################################

# ca_slug <string>: DNS-label-safe slug (lowercase, [a-z0-9-], max 40 chars)
ca_slug() {
    echo "$1" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]/-/g' -e 's/--*/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-40 | sed 's/-$//'
}

# ca_qwen_parsers <model-uri>
# Sets CA_TOOL_PARSER and CA_REASONING_PARSER (empty = no reasoning parser).
# Environment overrides: TOOL_CALL_PARSER, REASONING_PARSER ("none" disables reasoning parser).
#   original Qwen3 (Qwen3-8B ...)  -> hermes + qwen3
#   Qwen3.5 / 3.6 / 3.8 (dotted)   -> qwen3_coder + qwen3
#   Qwen3-Coder                    -> qwen3_coder, no reasoning parser
#   anything else                  -> hermes, no reasoning parser (warning)
ca_qwen_parsers() {
    local uri base
    uri="${1:-}"
    base=$(echo "${uri##*/}" | tr '[:upper:]' '[:lower:]')
    case "$base" in
        *qwen3-coder*|*qwen3_coder*) CA_TOOL_PARSER="qwen3_coder"; CA_REASONING_PARSER="" ;;
        *qwen3.[0-9]*|*qwen3_[5-9]*) CA_TOOL_PARSER="qwen3_coder"; CA_REASONING_PARSER="qwen3" ;;
        *qwen3*)                     CA_TOOL_PARSER="hermes";      CA_REASONING_PARSER="qwen3" ;;
        *)
            CA_TOOL_PARSER="hermes"; CA_REASONING_PARSER=""
            print_warning "Unknown model family in '$base'; defaulting to hermes tool parser, no reasoning parser. Override with --tool-call-parser / --reasoning-parser."
            ;;
    esac
    [ -n "${TOOL_CALL_PARSER:-}" ] && CA_TOOL_PARSER="$TOOL_CALL_PARSER"
    if [ -n "${REASONING_PARSER:-}" ]; then
        if [ "$REASONING_PARSER" = "none" ]; then CA_REASONING_PARSER=""; else CA_REASONING_PARSER="$REASONING_PARSER"; fi
    fi
    return 0
}

# ca_parser_args_yaml [indent-spaces]: YAML list items for the ISVC args (valid after envsubst).
# The first item carries no indent (the template supplies it); later items are pre-indented.
ca_parser_args_yaml() {
    local indent pad
    indent="${1:-6}"
    pad=$(printf '%*s' "$indent" '')
    printf -- '- --enable-auto-tool-choice\n%s- --tool-call-parser=%s' "$pad" "$CA_TOOL_PARSER"
    [ -n "$CA_REASONING_PARSER" ] && printf -- '\n%s- --reasoning-parser=%s' "$pad" "$CA_REASONING_PARSER"
    # Qwen3 hybrid-thinking models: vLLM's /v1/messages leaks <think> text into the final answer after
    # tool results (seen live with RHAII vLLM 0.24 + Claude Code 2.1.326), and thinking slows an agent down.
    # Default thinking off server-side; --enable-thinking (MODEL_ENABLE_THINKING=true) keeps it.
    if [ "$CA_REASONING_PARSER" = "qwen3" ] && [ "${MODEL_ENABLE_THINKING:-false}" != true ]; then
        printf -- "\n%s- '--default-chat-template-kwargs={\"enable_thinking\": false}'" "$pad"
    fi
    printf '\n'
}

ca_ensure_namespace() {
    local ns="$1"
    if oc get namespace "$ns" &>/dev/null; then
        print_success "Namespace $ns exists"
    else
        print_step "Creating namespace $ns..."
        NAMESPACE="$ns" ca_envsubst_file "$CA_MANIFESTS/namespace.yaml.tmpl" '${NAMESPACE}' | oc apply -f - >/dev/null
        print_success "Namespace $ns created"
    fi
}

# ca_ensure_vllm_runtime <ns>: ServingRuntime from the RHOAI template (never a hard-coded image)
ca_ensure_vllm_runtime() {
    local ns="$1"
    if oc get servingruntime vllm-cuda-runtime -n "$ns" &>/dev/null; then
        print_success "ServingRuntime vllm-cuda-runtime exists in $ns"
        return 0
    fi
    if ! oc get template vllm-cuda-runtime-template -n redhat-ods-applications &>/dev/null; then
        print_error "Template vllm-cuda-runtime-template not found in redhat-ods-applications"
        exit 1
    fi
    print_step "Installing vLLM CUDA ServingRuntime from the RHOAI template..."
    oc process vllm-cuda-runtime-template -n redhat-ods-applications | oc apply -n "$ns" -f - >/dev/null
    oc label servingruntime vllm-cuda-runtime -n "$ns" \
        "app.kubernetes.io/part-of=$CA_PART_OF" app.kubernetes.io/component=model --overwrite >/dev/null 2>&1 || true
}

################################################################################
# Model
################################################################################

# ca_render_model_isvc: prints the InferenceService to stdout (no cluster access).
# Needs: NAMESPACE MODEL_NAME MODEL_URI MAX_MODEL_LEN (CA_* parsers resolved here).
ca_render_model_isvc() {
    ca_qwen_parsers "$MODEL_URI"
    export NAMESPACE MODEL_NAME MODEL_URI MAX_MODEL_LEN
    TOOL_PARSER_ARGS=$(ca_parser_args_yaml 6)
    CPU_LIMIT="${CPU_LIMIT:-3}"
    MEMORY_LIMIT="${MEMORY_LIMIT:-24Gi}"
    # Best effort: the caller (ca_deploy_model) normally sets HW_PROFILE_RV; empty when no cluster is reachable.
    HW_PROFILE_RV="${HW_PROFILE_RV-$(hardware_profile_rv gpu-profile 2>/dev/null || true)}"
    export TOOL_PARSER_ARGS CPU_LIMIT MEMORY_LIMIT HW_PROFILE_RV
    ca_envsubst_file "$CA_MANIFESTS/inferenceservice-coding-model.yaml.tmpl" \
        '${NAMESPACE} ${MODEL_NAME} ${MODEL_URI} ${MAX_MODEL_LEN} ${TOOL_PARSER_ARGS} ${CPU_LIMIT} ${MEMORY_LIMIT} ${HW_PROFILE_RV}'
}

ca_deploy_model() {
    ca_ensure_namespace "$NAMESPACE"
    ca_ensure_vllm_runtime "$NAMESPACE"
    # Resolve the parsers here for the log line; ca_render_model_isvc runs in a pipeline subshell.
    ca_qwen_parsers "$MODEL_URI"
    ensure_hardware_profile gpu-profile || print_warning "gpu-profile missing; the model may be rejected by the admission webhook"
    export HW_PROFILE_RV
    HW_PROFILE_RV="$(hardware_profile_rv gpu-profile)"
    print_step "Applying InferenceService $MODEL_NAME (parsers: tool=$CA_TOOL_PARSER reasoning=${CA_REASONING_PARSER:-none})..."
    ca_render_model_isvc | oc apply -f -
}

ca_wait_model() {
    local ns="$1" name="$2" timeout="${3:-900}"
    print_step "Waiting for $name Ready (modelcar pull + vLLM start; up to ${timeout}s)..."
    if oc wait --for=condition=Ready "inferenceservice/$name" -n "$ns" --timeout="${timeout}s" >/dev/null 2>&1; then
        print_success "InferenceService $name Ready"
        return 0
    fi
    print_warning "Not Ready after ${timeout}s: oc describe isvc $name -n $ns"
    return 1
}

# ca_validate_reused_model <name> <ns>: token auth on and tool calling enabled
ca_validate_reused_model() {
    local name="$1" ns="$2" json auth tools
    json=$(oc get inferenceservice "$name" -n "$ns" -o json 2>/dev/null) || {
        print_error "InferenceService $name not found in $ns"; return 1; }
    auth=$(echo "$json" | jq -r '.metadata.annotations["security.opendatahub.io/enable-auth"] // "false"')
    tools=$(echo "$json" | jq -r '[.spec.predictor.model.args[]?, .spec.predictor.containers[]?.args[]?]
        | map(select(. == "--enable-auto-tool-choice")) | length')
    if [ "$auth" != "true" ]; then
        print_error "$ns/$name does not have security.opendatahub.io/enable-auth=true (refusing to hand out an unauthenticated model)"
        return 1
    fi
    if [ "${tools:-0}" -eq 0 ]; then
        print_error "$ns/$name lacks --enable-auto-tool-choice in its vLLM args (Claude Code and opencode need tool calling)"
        return 1
    fi
    print_success "Reusing $ns/$name (auth enabled, tool calling enabled)"
}

# ca_model_urls <name> <ns>
# Sets MODEL_ROUTE_URL (.status.url + /v1, external route) and MODEL_INTERNAL_URL
# (https://<name>-predictor.<ns>.svc.cluster.local:<https port>/v1; service CA).
ca_model_urls() {
    local name="$1" ns="$2" url port
    url=$(oc get inferenceservice "$name" -n "$ns" -o jsonpath='{.status.url}' 2>/dev/null || true)
    MODEL_ROUTE_URL=""
    [ -n "$url" ] && MODEL_ROUTE_URL="${url%/}/v1"
    port=$(oc get svc "${name}-predictor" -n "$ns" -o jsonpath='{.spec.ports[?(@.name=="https")].port}' 2>/dev/null || true)
    port="${port:-8443}"
    MODEL_INTERNAL_URL="https://${name}-predictor.${ns}.svc.cluster.local:${port}/v1"
}

# ca_ensure_client_token <sa-name> <component> <model-name> <ns>
# Creates SA + token Secret + Role (once per model) + RoleBinding (per SA). Sets CA_TOKEN.
ca_ensure_client_token() {
    local sa="$1" component="$2" model="$3" ns="$4" role waited=0 tok=""
    role="ai-coding-client-${model}"
    # The Role belongs to the model (shared by all clients), so it is labelled component=model.
    NAMESPACE="$ns" MODEL_NAME="$model" ROLE_NAME="$role" COMPONENT="model" \
        ca_envsubst_file "$CA_MANIFESTS/model-client-role.yaml.tmpl" '${NAMESPACE} ${MODEL_NAME} ${ROLE_NAME} ${COMPONENT}' | oc apply -f - >/dev/null
    NAMESPACE="$ns" SA_NAME="$sa" COMPONENT="$component" \
        ca_envsubst_file "$CA_MANIFESTS/model-client-sa.yaml.tmpl" '${NAMESPACE} ${SA_NAME} ${COMPONENT}' | oc apply -f - >/dev/null
    NAMESPACE="$ns" ROLE_NAME="$role" SA_NAME="$sa" COMPONENT="$component" \
        ca_envsubst_file "$CA_MANIFESTS/model-client-rolebinding.yaml.tmpl" '${NAMESPACE} ${ROLE_NAME} ${SA_NAME} ${COMPONENT}' | oc apply -f - >/dev/null
    while [ $waited -lt 60 ]; do
        tok=$(oc get secret "${sa}-token" -n "$ns" -o jsonpath='{.data.token}' 2>/dev/null | base64 --decode 2>/dev/null || true)
        [ -n "$tok" ] && break
        sleep 2; waited=$((waited + 2))
    done
    if [ -z "$tok" ]; then
        print_error "Token for ServiceAccount $sa was not populated in ${sa}-token"
        return 1
    fi
    CA_TOKEN="$tok"
    print_success "Client token ready for $ns/$sa (scoped to get inferenceservices/$model)"
}

# ca_probe_messages <base-url-with-/v1> <token> <model-id>
# Anthropic-format probe: POST <url>/messages/count_tokens -> 200 with Bearer, 401 without.
# 404 means the serving image has no /v1/messages (Claude Code cannot work): returns non-zero.
ca_probe_messages() {
    local url="${1%/}" token="$2" model="$3" body with without
    body=$(jq -n --arg m "$model" '{model:$m,messages:[{role:"user",content:"ping"}]}')
    with=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -H "Authorization: Bearer $token" \
        -H 'Content-Type: application/json' -d "$body" "$url/messages/count_tokens" 2>/dev/null || echo 000)
    without=$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
        -H 'Content-Type: application/json' -d "$body" "$url/messages/count_tokens" 2>/dev/null || echo 000)
    echo "count_tokens: with token=$with, without token=$without"
    if [ "$with" = "404" ]; then
        print_error "POST /v1/messages/count_tokens returned 404: this vLLM image has no Anthropic /v1/messages API."
        return 1
    fi
    [ "$with" = "200" ] && [ "$without" = "401" ] && { print_success "Messages API reachable; auth enforced"; return 0; }
    print_warning "Unexpected probe result (expected 200 with token, 401 without). 000 = not reachable/untrusted TLS from this host."
    return 0
}

################################################################################
# Builds
################################################################################

# ca_assemble_context <dest-dir> <src-file-or-dir>...: copy into a fresh build context
ca_assemble_context() {
    local dest="$1"; shift
    mkdir -p "$dest"
    local s
    for s in "$@"; do
        [ -e "$s" ] || { print_error "Missing build input: $s"; return 1; }
        cp -R "$s" "$dest/"
    done
}

# ca_start_binary_build <bc-name> <ns> <context-dir>
ca_start_binary_build() {
    local bc="$1" ns="$2" dir="$3"
    print_step "Building $bc in $ns (on-cluster; output stays in the internal registry)..."
    oc start-build "$bc" -n "$ns" --from-dir="$dir" --follow --wait
}

# ca_istag_digest <ns> <imagestreamtag>  -> sha256:<digest> on stdout
ca_istag_digest() {
    oc get istag "$2" -n "$1" -o jsonpath='{.image.metadata.name}' 2>/dev/null
}
