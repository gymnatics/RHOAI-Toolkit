#!/bin/bash
################################################################################
# Run LMEval Benchmarks
################################################################################
# Submit LMEvalJob CRs against a deployed model. Supports both English and
# Korean benchmark suites.
#
# Usage:
#   ./run-benchmark.sh                          # Interactive -- pick benchmark
#   ./run-benchmark.sh mmlu                     # Run MMLU directly
#   ./run-benchmark.sh --model qwen3-32b --model-ns admin-workshop mmlu
#   ./run-benchmark.sh --limit 20 mmlu          # Only evaluate the first 20 documents
#   ./run-benchmark.sh --list                   # List available benchmarks
#   ./run-benchmark.sh --status                 # Check running jobs
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/utils/rhoai-version.sh"
source "$SCRIPT_DIR/tokenizer.sh"

NAMESPACE="${NAMESPACE:-lmeval-demo}"
MODEL_NAME=""
MODEL_NAMESPACE=""
TOKENIZER=""
BENCHMARK=""
LIMIT=""
ALLOW_LLMISVC=false
MODEL_KIND=""

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --model) MODEL_NAME="$2"; shift 2 ;;
        --model-ns) MODEL_NAMESPACE="$2"; shift 2 ;;
        --tokenizer) TOKENIZER="$2"; shift 2 ;;
        --limit) LIMIT="$2"; shift 2 ;;
        --allow-llmisvc) ALLOW_LLMISVC=true; shift ;;
        --list) LIST_MODE=true; shift ;;
        --status) STATUS_MODE=true; shift ;;
        -h|--help)
            echo "Usage: $0 [OPTIONS] [BENCHMARK]"
            echo ""
            echo "Options:"
            echo "  --model NAME        Model name (auto-detected if not set)"
            echo "  --model-ns NS       Model namespace (auto-detected if not set)"
            echo "  --tokenizer ID      HuggingFace tokenizer ID (e.g. RedHatAI/Qwen3-8B-FP8-dynamic)"
            echo "                      Auto-detected from the model if not set"
            echo "  --limit N           Evaluate only the first N documents per task (quick demo run)"
            echo "  --allow-llmisvc     Allow an LLMInferenceService (MaaS gateway) target; needs an API key"
            echo "  -n, --namespace NS  LMEval namespace (default: lmeval-demo)"
            echo "  --list              List available benchmarks"
            echo "  --status            Check running LMEvalJob status"
            echo ""
            echo "Requires LMEval online access (DSC permitOnline=allow):"
            echo "  demo/lmeval-demo/deploy.sh --lmeval-online"
            echo "Model auto-detection order: InferenceService annotated"
            echo "  rhoai-toolkit/tokenizer-hf-id, first non-embedding InferenceService,"
            echo "  then first LLMInferenceService (needs --allow-llmisvc)."
            echo ""
            echo "Benchmarks:"
            echo "  mmlu                MMLU - 57 subjects, 5-shot"
            echo "  reasoning           ARC Challenge + HellaSwag + Winogrande"
            echo "  truthful-math       TruthfulQA + GSM8K"
            echo "  ifeval-bbh          IFEval + BIG-Bench Hard"
            echo "  all-english         All English benchmarks"
            echo "  korean              Korean benchmarks (via EvalHub lab notebooks)"
            exit 0
            ;;
        *) BENCHMARK="$1"; shift ;;
    esac
done

# --- Status mode ---
if [ "${STATUS_MODE:-}" = true ]; then
    print_header "LMEvalJob Status"
    oc get lmevaljob -n "$NAMESPACE" 2>/dev/null || print_info "No LMEvalJobs found in $NAMESPACE"
    echo ""
    RUNNING=$(oc get lmevaljob -n "$NAMESPACE" -o jsonpath='{range .items[?(@.status.state=="Running")]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    if [ -n "$RUNNING" ]; then
        print_info "Running jobs:"
        echo "$RUNNING" | while read -r job; do
            echo "    $job -- logs: oc logs -f job/$job -n $NAMESPACE"
        done
    fi
    exit 0
fi

# --- List mode ---
if [ "${LIST_MODE:-}" = true ]; then
    print_header "Available Benchmarks"
    echo ""
    echo "  English:"
    echo "    mmlu              57-subject knowledge test (5-shot)"
    echo "    reasoning         ARC Challenge + HellaSwag + Winogrande"
    echo "    truthful-math     TruthfulQA + GSM8K"
    echo "    ifeval-bbh        IFEval + BIG-Bench Hard"
    echo "    all-english       All of the above"
    echo ""
    echo "  Korean (via EvalHub lab notebooks):"
    echo "    korean            KMMLU, CLIcK, KoBEST, HAE-RAE"
    echo ""
    echo "  Performance (language-agnostic):"
    echo "    guidellm          GuideLLM throughput benchmark (via EvalHub lab)"
    echo ""
    exit 0
fi

# --- Validate --limit ---
if [ -n "$LIMIT" ] && ! [[ "$LIMIT" =~ ^[0-9]+$ ]]; then
    print_error "--limit must be a positive integer"
    exit 1
fi

# --- Auto-detect model ---
EMBED_RE='bge|e5-|embed|nomic-embed'
if [ -z "$MODEL_NAME" ]; then
    print_step "Auto-detecting model..."
    ISVC_JSON=$(oc get inferenceservice -A -o json 2>/dev/null || echo '{"items":[]}')
    # 1) InferenceService annotated with its tokenizer (normally qwen3-8b-eval in ns llm)
    PICK=$(echo "$ISVC_JSON" | jq -r '[.items[] | select(.metadata.annotations["rhoai-toolkit/tokenizer-hf-id"] != null)][0] | select(. != null) | "\(.metadata.namespace) \(.metadata.name)"')
    # 2) first non-embedding InferenceService
    if [ -z "$PICK" ]; then
        PICK=$(echo "$ISVC_JSON" | jq -r --arg re "$EMBED_RE" '[.items[] | select(.metadata.name | test($re) | not)][0] | select(. != null) | "\(.metadata.namespace) \(.metadata.name)"')
    fi
    if [ -n "$PICK" ]; then
        MODEL_NAMESPACE="${PICK%% *}"
        MODEL_NAME="${PICK##* }"
        MODEL_KIND="isvc"
        print_success "Detected InferenceService: $MODEL_NAME in $MODEL_NAMESPACE"
    else
        # 3) first LLMInferenceService
        FIRST_LLMISVC=$(oc get llminferenceservice -A --no-headers 2>/dev/null | head -1)
        if [ -n "$FIRST_LLMISVC" ]; then
            MODEL_NAMESPACE=$(echo "$FIRST_LLMISVC" | awk '{print $1}')
            MODEL_NAME=$(echo "$FIRST_LLMISVC" | awk '{print $2}')
            MODEL_KIND="llmisvc"
            print_success "Detected LLMInferenceService: $MODEL_NAME in $MODEL_NAMESPACE"
        else
            print_error "No InferenceService found. Deploy a model first or use --model and --model-ns."
            exit 1
        fi
    fi
fi

# Namespace of an explicit --model defaults to the current project
[ -z "$MODEL_NAMESPACE" ] && MODEL_NAMESPACE="$NAMESPACE"
if [ -z "$MODEL_KIND" ]; then
    if oc get inferenceservice "$MODEL_NAME" -n "$MODEL_NAMESPACE" &>/dev/null; then
        MODEL_KIND="isvc"
    elif oc get llminferenceservice "$MODEL_NAME" -n "$MODEL_NAMESPACE" &>/dev/null; then
        MODEL_KIND="llmisvc"
    else
        print_error "Model $MODEL_NAME not found in namespace $MODEL_NAMESPACE (InferenceService or LLMInferenceService)."
        exit 1
    fi
fi

# --- Base URL ---
if [ "$MODEL_KIND" = "isvc" ]; then
    ISVC_URL=$(oc get inferenceservice "$MODEL_NAME" -n "$MODEL_NAMESPACE" -o jsonpath='{.status.address.url}' 2>/dev/null)
    if [ -z "$ISVC_URL" ]; then
        print_error "InferenceService $MODEL_NAME has no .status.address.url yet (is it Ready?)."
        exit 1
    fi
    MODEL_BASE_URL="${ISVC_URL%/}/v1"
else
    print_warning "$MODEL_NAME is an LLMInferenceService. Its in-cluster path is the MaaS gateway,"
    print_warning "which requires a MaaS API key; the lmeval-sa token will be rejected."
    if [ "$ALLOW_LLMISVC" != true ]; then
        print_error "Refusing to run against an LLMInferenceService. Use an InferenceService, or pass --allow-llmisvc."
        exit 1
    fi
    LLM_URL=$(oc get llminferenceservice "$MODEL_NAME" -n "$MODEL_NAMESPACE" -o json 2>/dev/null | \
        jq -r --arg p "/$MODEL_NAMESPACE/$MODEL_NAME" '[.status.addresses[]? | select(.name=="gateway-internal") | select(.url | endswith($p))][0].url // empty')
    if [ -z "$LLM_URL" ]; then
        print_error "Could not find the gateway-internal address of $MODEL_NAME"
        exit 1
    fi
    MODEL_BASE_URL="${LLM_URL%/}/v1"
fi

# --- Resolve tokenizer ---
if [ -z "$TOKENIZER" ]; then
    TOKENIZER=$(resolve_eval_tokenizer "$MODEL_NAME" "$MODEL_NAMESPACE")
    if [ -n "$TOKENIZER" ]; then
        print_info "Tokenizer: $TOKENIZER"
    elif [ -t 0 ]; then
        echo ""
        print_warning "Tokenizer not specified. The HuggingFace tokenizer ID is required"
        print_warning "for proper evaluation (it differs from the vLLM served name)."
        echo ""
        echo "  Example: served name 'redhataiqwen3-8b-fp8-dynamic'"
        echo "           tokenizer   'RedHatAI/Qwen3-8B-FP8-dynamic'"
        echo ""
        read -rp "  Enter HuggingFace tokenizer ID (or press Enter to use model name): " TOKENIZER
        TOKENIZER="${TOKENIZER:-$MODEL_NAME}"
    else
        print_error "Could not determine the tokenizer for $MODEL_NAME. Pass --tokenizer <HuggingFace ID>."
        exit 1
    fi
fi

# --- Preflight: LMEvalJobs need online access to fetch datasets/tokenizers ---
if ! dsc_lmeval_online_allowed; then
    print_error "LMEval online access is not enabled (DSC trustyai.eval.lmeval.permitOnline)."
    print_info "Enable it (cluster-wide) with: demo/lmeval-demo/deploy.sh --lmeval-online"
    exit 1
fi

# --- Verify the long-lived token Secret exists (jobs read it via secretKeyRef) ---
if ! oc get secret lmeval-sa-token -n "$NAMESPACE" &>/dev/null; then
    print_error "Secret lmeval-sa-token not found in $NAMESPACE. Run deploy.sh first to create RBAC."
    exit 1
fi

export NAMESPACE MODEL_NAME MODEL_NAMESPACE TOKENIZER MODEL_BASE_URL

# --- Interactive selection ---
if [ -z "$BENCHMARK" ]; then
    print_header "LMEval Benchmark Runner"
    echo ""
    echo "  Model: $MODEL_NAME ($MODEL_NAMESPACE)"
    echo ""
    echo "  English benchmarks:"
    echo "    1) MMLU (57-subject knowledge, ~30 min)"
    echo "    2) Reasoning (ARC + HellaSwag + Winogrande, ~20 min)"
    echo "    3) TruthfulQA + GSM8K (~15 min)"
    echo "    4) IFEval + BBH (~20 min)"
    echo "    5) All English benchmarks"
    echo ""
    echo "  Korean benchmarks:"
    echo "    6) Korean (use EvalHub lab notebooks instead)"
    echo ""
    read -rp "Select [1-6]: " choice
    case $choice in
        1) BENCHMARK="mmlu" ;;
        2) BENCHMARK="reasoning" ;;
        3) BENCHMARK="truthful-math" ;;
        4) BENCHMARK="ifeval-bbh" ;;
        5) BENCHMARK="all-english" ;;
        6)
            echo ""
            print_info "Korean benchmarks use the EvalHub SDK via notebooks."
            echo "  Clone the lab repo in your workbench:"
            echo "  git clone https://github.com/hyogrin/rhoai-lmeval-builder-lab.git"
            echo "  Run: 2_eval_hub_kmcq_benchmark/1_kmcq_benchmark.ipynb"
            exit 0
            ;;
        *) print_error "Invalid choice"; exit 1 ;;
    esac
fi

# --- Submit benchmarks ---
submit_benchmark() {
    local file="$1"
    local name="$2"
    if [ -f "$file" ]; then
        print_step "Submitting $name..."
        local vars='${NAMESPACE} ${MODEL_NAME} ${MODEL_NAMESPACE} ${TOKENIZER} ${MODEL_BASE_URL}'
        if [ -n "$LIMIT" ]; then
            # LMEvalJob spec.limit is a string (integer or 0-1 fraction)
            envsubst "$vars" < "$file" | oc create --dry-run=client -o json -f - | \
                jq --argjson n "$LIMIT" 'if has("items") then .items[].spec.limit = ($n|tostring) else .spec.limit = ($n|tostring) end' | oc apply -f -
        else
            envsubst "$vars" < "$file" | oc apply -f -
        fi
    else
        print_error "Benchmark file not found: $file"
    fi
}

case "$BENCHMARK" in
    mmlu)
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-mmlu.yaml" "MMLU"
        ;;
    reasoning)
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-reasoning.yaml" "ARC + HellaSwag + Winogrande"
        ;;
    truthful-math)
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-truthful-math.yaml" "TruthfulQA + GSM8K"
        ;;
    ifeval-bbh)
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-ifeval-bbh.yaml" "IFEval + BBH"
        ;;
    all-english)
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-mmlu.yaml" "MMLU"
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-reasoning.yaml" "ARC + HellaSwag + Winogrande"
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-truthful-math.yaml" "TruthfulQA + GSM8K"
        submit_benchmark "$SCRIPT_DIR/benchmarks/english-ifeval-bbh.yaml" "IFEval + BBH"
        ;;
    korean)
        print_info "Korean benchmarks use the EvalHub SDK via notebooks."
        echo "  Clone the lab repo in your workbench and run the Korean MCQ notebooks."
        exit 0
        ;;
    *)
        print_error "Unknown benchmark: $BENCHMARK"
        echo "Use --list to see available benchmarks"
        exit 1
        ;;
esac

echo ""
print_success "Benchmark jobs submitted"
echo ""
echo "  Monitor progress:"
echo "    oc get lmevaljob -n $NAMESPACE -w"
echo "    ./run-benchmark.sh --status"
echo ""
echo "  View logs:"
echo "    oc logs -f \$(oc get pods -n $NAMESPACE -l lmevaljob --no-headers | head -1 | awk '{print \$1}') -n $NAMESPACE"
echo ""
echo "  Results tracked in MLflow (if EvalHub is deployed)"
echo ""
