#!/bin/bash
################################################################################
# Deploy NeMo Guardrails Demo
################################################################################
# Deploys NeMo Guardrails (RHOAI 3.4+) with built-in detectors.
# Optionally connects to a deployed model for LLM self-check rails.
#
# Usage:
#   ./deploy.sh                              # Basic (no LLM)
#   ./deploy.sh -n my-project                # Custom namespace
#   ./deploy.sh --selfcheck                  # With LLM self-check (auto-detects the chat model)
#   ./deploy.sh --selfcheck --model-url URL --model-name SERVED_ID   # explicit model
#   ./deploy.sh --delete                     # Remove deployment (also the nemo-eval CR and its ConfigMaps)
#
# Labelled evaluation (RHOAI 3.4+; sends eval/prompts.jsonl to the guardrails routes, read-only against
# existing CRs; reports in eval/reports/<timestamp>):
#   ./deploy.sh --eval                       # Deploy CR 'nemo-eval' (builtin, selfcheck, layered, outage), run, report
#   ./deploy.sh --eval --no-llm              # builtin + outage only (no model needed)
#   ./deploy.sh --eval --config builtin,layered   # evaluate only these config ids (default: all except outage)
#   ./deploy.sh --eval --fail-closed         # headline numbers count errors as blocked (both views are always reported)
#   ./deploy.sh --eval --eval-target nemo-quickstart   # evaluate an existing CR's default config; nothing is deployed
#   ./deploy.sh --eval --eval-out DIR        # report directory
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/functions/nemo-guardrails.sh"
source "$ROOT_DIR/lib/functions/notebook-env.sh"
source "$ROOT_DIR/lib/utils/os-compat.sh"
source "$ROOT_DIR/lib/utils/rhoai-version.sh"

NAMESPACE="nemo-guardrails-demo"
# Positional namespace still works (./deploy.sh my-ns); a leading flag (e.g. --delete) is not a namespace
[[ -n "${1:-}" && "${1:-}" != -* ]] && NAMESPACE="$1"
GUARDRAILS_NAME="nemo-quickstart"
MODE="basic"
DELETE_MODE=false
MODEL_URL=""
MODEL_NAME=""
EVAL_MODE=false
EVAL_NAME="nemo-eval"
EVAL_CONFIGS=""
EVAL_FAIL_CLOSED=false
EVAL_INSECURE=false
EVAL_TARGET=""
EVAL_OUT=""
NO_LLM=false

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --name) GUARDRAILS_NAME="$2"; shift 2 ;;
        --selfcheck) MODE="selfcheck"; shift ;;
        --model-url) MODEL_URL="$2"; shift 2 ;;
        --model-name) MODEL_NAME="$2"; shift 2 ;;
        --delete) DELETE_MODE=true; shift ;;
        --eval) EVAL_MODE=true; shift ;;
        --config) EVAL_CONFIGS="$2"; shift 2 ;;
        --fail-closed) EVAL_FAIL_CLOSED=true; shift ;;
        --eval-insecure) EVAL_INSECURE=true; shift ;;
        --eval-target) EVAL_TARGET="$2"; shift 2 ;;
        --eval-out) EVAL_OUT="$2"; shift 2 ;;
        --no-llm) NO_LLM=true; shift ;;
        -h|--help)
            echo "Usage: $0 [-n namespace] [--name NAME] [--selfcheck [--model-url URL --model-name ID]] [--delete]"
            echo "       $0 --eval [--config ID[,ID]] [--fail-closed] [--eval-insecure] [--eval-target NAME] [--eval-out DIR] [--no-llm]"
            echo "                 [--model-url URL --model-name ID] [-n namespace]"
            echo ""
            echo "Evaluation flags (deploys CR 'nemo-eval' unless --eval-target is given, then scores eval/prompts.jsonl):"
            echo "  --eval               Run the labelled evaluation instead of the normal demo deploy"
            echo "  --config ID[,ID]     Config ids to evaluate: builtin, selfcheck, layered, outage (default: all loaded except outage)"
            echo "  --fail-closed        Headline metrics treat errors as blocked (fail-open and fail-closed are both reported)"
            echo "  --eval-insecure      Skip TLS verification of the route (default: verify with system roots + cluster ingress CA)"
            echo "  --eval-target NAME   Evaluate the default config of an existing CR (e.g. nemo-quickstart); deploys nothing"
            echo "  --eval-out DIR       Report directory (default: eval/reports/<timestamp>)"
            echo "  --no-llm             Skip the model-backed configs (builtin + outage only)"
            exit 0
            ;;
        *) shift ;;
    esac
done

print_header "NeMo Guardrails Demo (RHOAI 3.4+)"

if [ "$DELETE_MODE" = true ]; then
    print_step "Removing NeMo Guardrails from $NAMESPACE..."
    oc delete nemoguardrails "$GUARDRAILS_NAME" -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete configmap "${GUARDRAILS_NAME}-config" -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete nemoguardrails "$EVAL_NAME" -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    for cm in builtin selfcheck layered outage; do
        oc delete configmap "${EVAL_NAME}-${cm}-config" -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    done
    oc delete secret api-token-secret -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete rolebinding nemo-guardrails-service-account-view -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    oc delete serviceaccount nemo-guardrails-service-account -n "$NAMESPACE" --ignore-not-found 2>/dev/null
    print_success "NeMo Guardrails removed"
    exit 0
fi

if ! oc whoami &>/dev/null; then
    print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
    exit 1
fi

# Check TrustyAI is enabled
if ! oc get crd nemoguardrails.trustyai.opendatahub.io &>/dev/null; then
    print_error "NemoGuardrails CRD not found. Ensure TrustyAI is enabled in your DataScienceCluster."
    exit 1
fi

if [ "$EVAL_MODE" = true ]; then
    if ! is_rhoai_34_or_higher; then
        print_warning "NeMo Guardrails needs RHOAI 3.4+ (detected: ${RHOAI_VERSION:-unknown}); the evaluation may fail"
    fi
    ensure_namespace "$NAMESPACE"

    eval_model_url=""
    eval_model_name=""
    if [ -z "$EVAL_TARGET" ] && [ "$NO_LLM" != true ]; then
        eval_model_url="$MODEL_URL"
        eval_model_name="$MODEL_NAME"
        if [ -z "$eval_model_url" ]; then
            print_step "Eval: detecting a chat model for the selfcheck and layered configs..."
            if detect_direct_llm_endpoint "$NAMESPACE" && [ -n "$DIRECT_BASE_URL" ]; then
                eval_model_url="$DIRECT_BASE_URL"
                eval_model_name="${MODEL_NAME:-$(resolve_served_model_id "$DIRECT_MODEL_NAME" "$DIRECT_MODEL_NS")}"
                [[ "$eval_model_url" == https://* ]] && print_warning "Model endpoint is https ($eval_model_url); NeMo may reject its service-CA certificate"
            else
                print_warning "No chat model found: evaluating builtin and outage configs only (pass --model-url/--model-name to include selfcheck and layered)"
            fi
        fi
        if [ -n "$eval_model_url" ] && [ -z "$eval_model_name" ]; then
            print_error "--model-name SERVED_ID is required with --model-url"
            exit 1
        fi
        [ -n "$eval_model_url" ] && print_info "Using model: $eval_model_url ($eval_model_name)"
    fi

    # The api-token-secret is only needed by the CR env (optional); do not touch it if it exists
    if ! oc get secret api-token-secret -n "$NAMESPACE" &>/dev/null; then
        setup_nemo_guardrails_auth "$NAMESPACE"
    fi

    if [ -z "$EVAL_TARGET" ]; then
        deploy_nemo_guardrails_eval "$NAMESPACE" "$EVAL_NAME" "$eval_model_url" "$eval_model_name" \
            || { print_error "Eval CR '$EVAL_NAME' did not become ready"; exit 1; }
        if [ -z "$EVAL_CONFIGS" ]; then
            EVAL_CONFIGS="builtin"
            [ -n "$eval_model_url" ] && EVAL_CONFIGS="builtin,selfcheck,layered"
        elif [ -z "$eval_model_url" ]; then
            # Without a model the CR only loads builtin and outage: drop configs it does not have.
            kept=""; dropped=""
            for c in $(echo "$EVAL_CONFIGS" | tr ',' ' '); do
                case "$c" in
                    builtin|outage) kept="${kept:+$kept,}$c" ;;
                    *) dropped="${dropped:+$dropped,}$c" ;;
                esac
            done
            [ -n "$dropped" ] && print_warning "No model: config(s) $dropped are not loaded on '$EVAL_NAME'; skipping them"
            EVAL_CONFIGS="${kept:-builtin}"
        fi
    else
        print_info "Evaluating existing CR '$EVAL_TARGET' (default config); nothing is deployed or restarted"
    fi

    eval_rc=0
    NEMO_EVAL_INSECURE="$EVAL_INSECURE" run_nemo_guardrails_eval "$NAMESPACE" "$EVAL_NAME" "$EVAL_CONFIGS" "$EVAL_FAIL_CLOSED" "$EVAL_OUT" "$EVAL_TARGET" || eval_rc=$?
    exit "$eval_rc"
fi

ensure_namespace "$NAMESPACE"

if [ "$MODE" = "selfcheck" ]; then
    if [ -z "$MODEL_URL" ]; then
        print_step "Self-check mode: detecting a chat model..."
        # Prefers a plain-http vLLM InferenceService (NeMo does not trust the service CA used by
        # LLMInferenceService https endpoints); skips embedding/predictive/guardrails models
        if ! detect_direct_llm_endpoint "$NAMESPACE" || [ -z "$DIRECT_BASE_URL" ]; then
            print_error "No chat model found. Deploy one, or pass --model-url URL --model-name SERVED_ID"
            exit 1
        fi
        MODEL_URL="$DIRECT_BASE_URL"
        MODEL_NAME="${MODEL_NAME:-$(resolve_served_model_id "$DIRECT_MODEL_NAME" "$DIRECT_MODEL_NS")}"
        [[ "$MODEL_URL" == https://* ]] && print_warning "Model endpoint is https ($MODEL_URL); NeMo may reject its service-CA certificate"
    fi
    if [ -z "$MODEL_NAME" ]; then
        print_error "--model-name SERVED_ID is required with --model-url (the id the model serves on /v1/models)"
        exit 1
    fi
    print_info "Using model: $MODEL_URL ($MODEL_NAME)"
fi

setup_nemo_guardrails_auth "$NAMESPACE"
deploy_nemo_guardrails "$NAMESPACE" "$GUARDRAILS_NAME" "$MODE" "$MODEL_URL" "$MODEL_NAME"
wait_for_nemo_guardrails "$NAMESPACE" "$GUARDRAILS_NAME"

echo ""
verify_nemo_guardrails "$NAMESPACE" "$GUARDRAILS_NAME"

run_tests=Y
[ -t 0 ] && { read -rp "Run automated tests? (Y/n): " run_tests; run_tests="${run_tests:-Y}"; }
if [[ "$run_tests" =~ ^[Yy]$ ]]; then
    test_nemo_guardrails "$NAMESPACE" "$GUARDRAILS_NAME"
fi

echo ""
print_success "NeMo Guardrails demo ready"
