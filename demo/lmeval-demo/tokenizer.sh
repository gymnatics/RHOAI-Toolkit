#!/bin/bash
# Shared helper for the LMEval demo: resolve the HuggingFace tokenizer ID of the
# model that is actually evaluated (NOT the MaaS model's id, NOT the served name).
# Sourced by deploy.sh and run-benchmark.sh.

# resolve_eval_tokenizer <name> <namespace>  -> prints the tokenizer ID (may be empty)
resolve_eval_tokenizer() {
    local name="$1" ns="$2" id=""
    [ -z "$name" ] && return 0
    id=$(oc get inferenceservice "$name" -n "$ns" \
        -o jsonpath='{.metadata.annotations.rhoai-toolkit/tokenizer-hf-id}' 2>/dev/null || true)
    if [ -z "$id" ]; then
        id=$(oc get llminferenceservice "$name" -n "$ns" \
            -o jsonpath='{.spec.model.name}' 2>/dev/null || true)
    fi
    # Clusters where qwen3-8b-eval predates the annotation
    if [ -z "$id" ] && [ "$name" = "qwen3-8b-eval" ]; then
        id="Qwen/Qwen3-8B"
    fi
    echo "$id"
}
