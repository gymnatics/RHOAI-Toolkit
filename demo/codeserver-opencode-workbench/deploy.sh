#!/bin/bash
################################################################################
# RHOAI code-server workbench image with opencode (and optional Claude Code)
################################################################################
# DEMO ONLY. Not supported by Red Hat. The optional Claude Code variant is not supported by
# Anthropic with non-Claude models; Claude Code is proprietary, built on-cluster from npm at a
# pinned version + integrity, never vendored and never pushed to an external registry.
#
# Builds on the cluster (binary BuildConfig) from the exact code-server-notebook image of the
# installed RHOAI release, then registers it in the dashboard (ImageStream in
# redhat-ods-applications with the notebook-image labels).
#
# Adapted from https://github.com/cbtham/RHAI-Workbench with the author's permission; modified.
# See NOTICE and README.md in this directory. Pattern: demo/dra-gpu-demo/deploy.sh.
#
# Usage:
#   ./deploy.sh                                   # build + register the opencode image
#   ./deploy.sh --with-claude                     # also build the Claude Code variant
#   ./deploy.sh --configure-project my-project    # MaaS model env for opencode in a project
#   ./deploy.sh --claude-token-for my-project     # Claude-only token Secret (dedicated model)
#   ./deploy.sh --render /tmp/out --with-claude   # offline render
#   ./deploy.sh --status | --delete
#
# Everything that touches a cluster is "pending live test" (see README.md checklist).
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/utils/common.sh"
source "$ROOT_DIR/lib/utils/os-compat.sh"
source "$ROOT_DIR/lib/utils/rhoai-version.sh"
source "$ROOT_DIR/demo/lib/coding-agents/coding-agents.sh"
ca_load_versions

MANIFESTS_DIR="$SCRIPT_DIR/manifests"
COMPONENT="workbench-image"
APPS_NS="redhat-ods-applications"
BASE_IS="code-server-notebook"
OPENCODE_IS="codeserver-opencode"
CLAUDE_IS="codeserver-opencode-claude"
INTERNAL_REGISTRY="image-registry.openshift-image-registry.svc:5000"

################################################################################
# Configuration
################################################################################

NAMESPACE="$CA_DEFAULT_NAMESPACE"
DO_WITH_CLAUDE=false
BASE_IMAGE=""
RHOAI_TAG=""
EXTENSIONS_GALLERY='{}'
CONFIGURE_PROJECT=""
MAAS_MODEL=""
CLAUDE_TOKEN_PROJECT=""
MODEL_ISVC=""
MODEL_NS=""
MODEL_NAME="$CA_DEFAULT_MODEL_NAME"
RENDER_DIR=""
DO_STATUS=false
DO_DELETE=false

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Build an RHOAI code-server workbench image with opencode (optionally Claude Code) on the cluster and
register it in the dashboard. DEMO ONLY; the Claude variant is not supported by Anthropic.

Options:
  -n, --namespace NS            Build namespace (default: ai-coding-demo)
  --with-claude                 Also build and register the Claude Code variant ($CLAUDE_IS)
  --base-image REF              Base image (default: the code-server-notebook ImageStream tag of this RHOAI)
  --rhoai-tag TAG               ImageStream tag to base on / name the output (default: current RHOAI tag)
  --extensions-gallery JSON     EXTENSIONS_GALLERY value (default: {} = no marketplace)
  --configure-project P         Set RHOAI_MODEL_URL/ID/CONTEXT for opencode in project P (MaaS)
  --maas-model ID               MaaS model: resource name, or full publishers/<ns>/models/<name> id
                                (default: auto-detect in the project)
  --claude-token-for P          Create Secret claude-model in project P (CLAUDE_MODEL_URL internal,
                                _ID, _TOKEN) for the Claude variant; needs the model from
                                devspaces-claude-demo --deploy-model, or --model-isvc/--model-namespace
  --model-isvc NAME             Existing InferenceService for --claude-token-for
  --model-namespace NS          Its namespace (default: --namespace)
  --render DIR                  Render all manifests into DIR and exit (offline, no oc needed)
  --status                      Show state
  --delete                      Remove the images, builds and per-project Claude Secrets/ServiceAccounts
  -h, --help                    Show this help
EOF
}

################################################################################
# Parse Arguments
################################################################################

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --with-claude) DO_WITH_CLAUDE=true; shift ;;
        --base-image) BASE_IMAGE="$2"; shift 2 ;;
        --rhoai-tag) RHOAI_TAG="$2"; shift 2 ;;
        --extensions-gallery) EXTENSIONS_GALLERY="$2"; shift 2 ;;
        --configure-project) CONFIGURE_PROJECT="$2"; shift 2 ;;
        --maas-model) MAAS_MODEL="$2"; shift 2 ;;
        --claude-token-for) CLAUDE_TOKEN_PROJECT="$2"; shift 2 ;;
        --model-isvc) MODEL_ISVC="$2"; shift 2 ;;
        --model-namespace) MODEL_NS="$2"; shift 2 ;;
        --render) RENDER_DIR="$2"; shift 2 ;;
        --status) DO_STATUS=true; shift ;;
        --delete) DO_DELETE=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

[ -n "$MODEL_ISVC" ] && MODEL_NAME="$MODEL_ISVC"
MODEL_NS="${MODEL_NS:-$NAMESPACE}"
BUILD_COMMIT=$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")

################################################################################
# Helpers
################################################################################

# software_json <extra-name> <extra-version> [<name> <version>]...
# Dashboard "notebook-software" annotation: the base image's list (Python, code-server) plus extras.
# Offline/unknown: Python only.
software_json() {
    local base='[{"name":"Python","version":"v3.12","visible":true}]' got
    if [ -z "$RENDER_DIR" ]; then
        got=$(oc get is "$BASE_IS" -n "$APPS_NS" -o json 2>/dev/null \
            | jq -c --arg t "$RHOAI_TAG" '[.spec.tags[] | select(.name == $t)][0].annotations["opendatahub.io/notebook-software"] // empty | fromjson' 2>/dev/null || true)
        [ -n "$got" ] && base="$got"
    fi
    while [ $# -ge 2 ]; do
        base=$(echo "$base" | jq -c --arg n "$1" --arg v "$2" '. + [{name:$n, version:$v, visible:true}]')
        shift 2
    done
    echo "$base"
}

OPENCODE_DISPLAY="Code Server + opencode | CPU | Python 3.12"
OPENCODE_DESC="Red Hat OpenShift AI code-server workbench with the opencode CLI and VS Code extension for models served from OpenShift AI. Demo image, not supported by Red Hat. Set the workbench variables RHOAI_MODEL_URL and RHOAI_MODEL_ID (and RHOAI_MODEL_CONTEXT), then run /connect in opencode with your API key."
CLAUDE_DISPLAY="Code Server + opencode + Claude Code | CPU | Python 3.12 (demo – not supported by Anthropic)"
CLAUDE_DESC="Demo variant of the opencode workbench image with Claude Code ${CLAUDE_CODE_VERSION}. Anthropic does not support Claude Code with non-Claude models. Needs CLAUDE_MODEL_URL/ID/TOKEN (or RHOAI_MODEL_*) pointing at a vLLM endpoint that serves the Anthropic messages API."

render_opencode_bc() {
    export NAMESPACE BASE_IMAGE RHOAI_TAG BUILD_COMMIT EXTENSIONS_GALLERY
    ca_envsubst_file "$MANIFESTS_DIR/buildconfig-opencode.yaml.tmpl" \
        '${NAMESPACE} ${BASE_IMAGE} ${RHOAI_TAG} ${OPENCODE_VERSION} ${OPENCODE_SHA256} ${OPENCODE_EXT_VERSION} ${OPENCODE_EXT_SHA256} ${BUILD_COMMIT} ${EXTENSIONS_GALLERY}'
}

render_claude_bc() {
    export NAMESPACE RHOAI_TAG BUILD_COMMIT
    ca_envsubst_file "$MANIFESTS_DIR/buildconfig-claude.yaml.tmpl" \
        '${NAMESPACE} ${RHOAI_TAG} ${CLAUDE_CODE_VERSION} ${CLAUDE_CODE_NPM_INTEGRITY} ${CLAUDE_CODE_LINUX_X64_NPM_INTEGRITY} ${BUILD_COMMIT}'
}

# render_dashboard_is <is-name> <display> <desc> <image-ref> <software-json>
render_dashboard_is() {
    IS_NAME="$1" DISPLAY_NAME="$2" DESCRIPTION="$3" IMAGE_REF="$4" SOFTWARE_JSON="$5" RHOAI_TAG="$RHOAI_TAG" BUILD_COMMIT="$BUILD_COMMIT" \
        ca_envsubst_file "$MANIFESTS_DIR/imagestream-dashboard.yaml.tmpl" \
        '${IS_NAME} ${DISPLAY_NAME} ${DESCRIPTION} ${IMAGE_REF} ${RHOAI_TAG} ${SOFTWARE_JSON} ${BUILD_COMMIT}'
}

################################################################################
# Offline render
################################################################################

render_all() {
    local dir="$RENDER_DIR"
    mkdir -p "$dir"
    RHOAI_TAG="${RHOAI_TAG:-3.5}"
    BASE_IMAGE="${BASE_IMAGE:-registry.redhat.io/rhoai/odh-workbench-codeserver-datascience-cpu-py312-rhel9@sha256:RESOLVED-AT-DEPLOY}"
    local digest="sha256:RESOLVED-AT-BUILD"
    render_opencode_bc > "$dir/buildconfig-opencode.yaml"
    render_dashboard_is "$OPENCODE_IS" "$OPENCODE_DISPLAY" "$OPENCODE_DESC" \
        "${INTERNAL_REGISTRY}/${NAMESPACE}/${OPENCODE_IS}@${digest}" \
        "$(software_json opencode "$OPENCODE_VERSION")" > "$dir/imagestream-dashboard-opencode.yaml"
    NAMESPACE="$NAMESPACE" RB_NAME="ai-coding-puller-workbench" SUBJECT_GROUP="system:serviceaccounts" COMPONENT="$COMPONENT" \
        ca_envsubst_file "$CA_MANIFESTS/image-puller-rolebinding.yaml.tmpl" '${NAMESPACE} ${RB_NAME} ${SUBJECT_GROUP} ${COMPONENT}' > "$dir/image-puller-rolebinding.yaml"
    if [ "$DO_WITH_CLAUDE" = true ]; then
        render_claude_bc > "$dir/buildconfig-claude.yaml"
        render_dashboard_is "$CLAUDE_IS" "$CLAUDE_DISPLAY" "$CLAUDE_DESC" \
            "${INTERNAL_REGISTRY}/${NAMESPACE}/${CLAUDE_IS}@${digest}" \
            "$(software_json opencode "$OPENCODE_VERSION" "Claude Code" "$CLAUDE_CODE_VERSION")" > "$dir/imagestream-dashboard-claude.yaml"
    fi
    cp "$MANIFESTS_DIR/workbench-model-env.yaml" "$dir/workbench-model-env.yaml"
    print_success "Rendered to $dir:"
    ls "$dir"
}

if [ -n "$RENDER_DIR" ]; then
    render_all
    exit 0
fi

################################################################################
# Cluster actions
################################################################################

resolve_rhoai_tag_and_base() {
    local ref
    if [ -z "$RHOAI_TAG" ]; then
        ref=$(workbench_image "$BASE_IS")
        RHOAI_TAG="${ref#*:}"
    fi
    if [ -z "$BASE_IMAGE" ]; then
        BASE_IMAGE=$(oc get is "$BASE_IS" -n "$APPS_NS" -o jsonpath="{.spec.tags[?(@.name==\"${RHOAI_TAG}\")].from.name}" 2>/dev/null || true)
        if [ -z "$BASE_IMAGE" ]; then
            print_error "Tag '$RHOAI_TAG' not found in ImageStream $BASE_IS ($APPS_NS). Pass --base-image or --rhoai-tag."
            exit 1
        fi
    fi
    print_info "RHOAI tag: $RHOAI_TAG"
    print_info "Base image: $BASE_IMAGE"
}

# build_and_register <bc> <is-name> <display> <desc> <context-containerfile> <software-json>
build_one() {
    local bc="$1" is="$2" display="$3" desc="$4" containerfile="$5" software="$6" ctx digest
    ctx=$(mktemp -d)
    mkdir -p "$ctx"
    cp "$containerfile" "$ctx/Containerfile"
    ca_assemble_context "$ctx" "$ROOT_DIR/demo/lib/coding-agents/config" "$ROOT_DIR/demo/lib/coding-agents/bin"
    ca_start_binary_build "$bc" "$NAMESPACE" "$ctx"
    rm -rf "$ctx"
    digest=$(ca_istag_digest "$NAMESPACE" "${is}:${RHOAI_TAG}")
    if [ -z "$digest" ]; then
        print_error "Could not read the digest of ${is}:${RHOAI_TAG} in $NAMESPACE"
        exit 1
    fi
    print_step "Registering $is in the dashboard (digest $digest)..."
    render_dashboard_is "$is" "$display" "$desc" "${INTERNAL_REGISTRY}/${NAMESPACE}/${is}@${digest}" "$software" | oc apply -f - >/dev/null
    print_success "ImageStream $APPS_NS/$is registered (tag $RHOAI_TAG)"
}

do_build() {
    print_header "opencode workbench image (demo; not supported by Red Hat)"
    ca_require_login
    ca_require_rhoai35
    resolve_rhoai_tag_and_base
    ca_ensure_namespace "$NAMESPACE"

    # Workbench pods run as ServiceAccounts in other namespaces and must pull from the build namespace.
    # [verify live] system:serviceaccounts is cluster-wide read of this namespace's images.
    NAMESPACE="$NAMESPACE" RB_NAME="ai-coding-puller-workbench" SUBJECT_GROUP="system:serviceaccounts" COMPONENT="$COMPONENT" \
        ca_envsubst_file "$CA_MANIFESTS/image-puller-rolebinding.yaml.tmpl" '${NAMESPACE} ${RB_NAME} ${SUBJECT_GROUP} ${COMPONENT}' | oc apply -f - >/dev/null

    print_step "Applying BuildConfig codeserver-opencode..."
    render_opencode_bc | oc apply -f - >/dev/null
    build_one codeserver-opencode "$OPENCODE_IS" "$OPENCODE_DISPLAY" "$OPENCODE_DESC" \
        "$SCRIPT_DIR/image/Containerfile" "$(software_json opencode "$OPENCODE_VERSION")"

    if [ "$DO_WITH_CLAUDE" = true ]; then
        print_header "Claude Code variant (demo; not supported by Anthropic)"
        render_claude_bc | oc apply -f - >/dev/null
        build_one codeserver-opencode-claude "$CLAUDE_IS" "$CLAUDE_DISPLAY" "$CLAUDE_DESC" \
            "$SCRIPT_DIR/image/Containerfile.claude" \
            "$(software_json opencode "$OPENCODE_VERSION" "Claude Code" "$CLAUDE_CODE_VERSION")"
    fi
    print_info "Re-run after every RHOAI z-stream (the base tag moves to a new digest). Existing workbenches pick it up at their next restart."
    print_info "Next: ./deploy.sh --configure-project <project>   (MaaS model env for opencode)"
}

# MaaS env for opencode in a project (users /connect with their own sk-oai key).
do_configure_project() {
    local p="$CONFIGURE_PROJECT" model_ns model_res id ctx
    print_header "Configuring project $p for opencode via MaaS"
    ca_require_login
    ca_require_rhoai35
    get_maas_endpoint || { print_error "MaaS endpoint not found"; exit 1; }
    export MAAS_ROUTING=body
    if [[ "$MAAS_MODEL" == publishers/* ]]; then
        id="$MAAS_MODEL"
        model_res=$(echo "$id" | sed -E 's#^publishers/[^/]+/models/##'); model_ns=$(echo "$id" | cut -d/ -f2)
    else
        if [ -n "$MAAS_MODEL" ]; then
            model_res="$MAAS_MODEL"
            model_ns=$(oc get llminferenceservice -A -o json 2>/dev/null \
                | jq -r --arg n "$model_res" '[.items[] | select(.metadata.name == $n)][0].metadata.namespace // empty')
        else
            detect_llm_endpoint "$p" || { print_error "No LLMInferenceService/InferenceService found; pass --maas-model"; exit 1; }
            model_res="$LLM_MODEL_NAME"; model_ns="$LLM_MODEL_NS"
        fi
        [ -z "$model_ns" ] && { print_error "Cannot find the namespace of model '$model_res'"; exit 1; }
        id=$(get_maas_model_id "$model_ns" "$model_res")
    fi
    ctx=$(oc get llminferenceservice "$model_res" -n "$model_ns" -o json 2>/dev/null \
        | jq -r '[.spec.template.containers[]?.args[]? | select(startswith("--max-model-len="))] | .[0] // "" | sub("^--max-model-len="; "")' 2>/dev/null || true)
    ctx="${ctx:-32768}"
    print_info "RHOAI_MODEL_URL=https://${MAAS_ENDPOINT}/v1  RHOAI_MODEL_ID=$id  RHOAI_MODEL_CONTEXT=$ctx"
    inject_notebook_env "$p" "RHOAI_MODEL_URL=https://${MAAS_ENDPOINT}/v1" "RHOAI_MODEL_ID=${id}" "RHOAI_MODEL_CONTEXT=${ctx}"
    print_success "Project $p configured. Users run /connect in opencode and enter their own sk-oai key."
    print_info "Sample ConfigMap for a single workbench: $MANIFESTS_DIR/workbench-model-env.yaml"
}

# Claude-only token Secret: direct vLLM endpoint (MaaS does not serve /v1/messages), internal URL.
do_claude_token() {
    local p="$CLAUDE_TOKEN_PROJECT" slug sa tmp mid mctx
    print_header "Claude Code token for project $p"
    ca_require_login
    ca_require_rhoai35
    if ! oc get inferenceservice "$MODEL_NAME" -n "$MODEL_NS" &>/dev/null; then
        print_error "InferenceService $MODEL_NS/$MODEL_NAME not found. Deploy it with demo/devspaces-claude-demo/deploy.sh --deploy-model, or pass --model-isvc/--model-namespace."
        exit 1
    fi
    ca_validate_reused_model "$MODEL_NAME" "$MODEL_NS" || exit 1
    oc get namespace "$p" &>/dev/null || { print_error "Project $p not found"; exit 1; }
    ca_model_urls "$MODEL_NAME" "$MODEL_NS"
    mid=$(resolve_served_model_id "$MODEL_NAME" "$MODEL_NS")
    mctx=$(oc get inferenceservice "$MODEL_NAME" -n "$MODEL_NS" -o json \
        | jq -r '[.spec.predictor.model.args[]?, .spec.predictor.containers[]?.args[]?] | map(select(startswith("--max-model-len=")) | sub("^--max-model-len="; "")) | .[0] // "32768"')
    slug=$(ca_slug "$p"); sa="cc-wb-${slug}"
    ca_ensure_client_token "$sa" "$COMPONENT" "$MODEL_NAME" "$MODEL_NS"

    tmp=$(mktemp -d); chmod 700 "$tmp"
    printf '%s' "$MODEL_INTERNAL_URL" > "$tmp/CLAUDE_MODEL_URL"
    printf '%s' "$mid" > "$tmp/CLAUDE_MODEL_ID"
    printf '%s' "$CA_TOKEN" > "$tmp/CLAUDE_MODEL_TOKEN"
    printf '%s' "$mctx" > "$tmp/RHOAI_MODEL_CONTEXT"
    oc create secret generic claude-model -n "$p" \
        --from-file="$tmp/CLAUDE_MODEL_URL" --from-file="$tmp/CLAUDE_MODEL_ID" \
        --from-file="$tmp/CLAUDE_MODEL_TOKEN" --from-file="$tmp/RHOAI_MODEL_CONTEXT" \
        --dry-run=client -o yaml | oc apply -f - >/dev/null
    rm -rf "$tmp"
    oc label secret claude-model -n "$p" toolkit.rhoai/notebook-env=true \
        app.kubernetes.io/part-of=ai-coding-demo app.kubernetes.io/component=$COMPONENT \
        app.kubernetes.io/managed-by=rhoai-toolkit --overwrite >/dev/null
    attach_secret_to_notebooks "$p" claude-model
    print_success "Secret $p/claude-model attached to the workbenches in $p (token scoped to get inferenceservices/$MODEL_NAME)"
    print_info "Use the '$CLAUDE_IS' workbench image. The internal endpoint needs the service CA trusted in the workbench and no NetworkPolicy blocking $MODEL_NS ([verify live])."
}

show_status() {
    print_header "opencode workbench image status"
    ca_require_login
    echo "Dashboard images ($APPS_NS):"
    oc get is -n "$APPS_NS" -l "app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=$COMPONENT" 2>&1 || true
    echo; echo "Builds in $NAMESPACE:"
    oc get bc,builds,is -n "$NAMESPACE" -l "app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=$COMPONENT" 2>&1 || true
    echo; echo "Project Claude Secrets / ServiceAccounts:"
    oc get secret,serviceaccount -A -l "app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=$COMPONENT" 2>&1 | grep -E 'NAME|claude-model|cc-wb' || true
}

do_delete() {
    print_header "Removing opencode workbench image resources"
    ca_require_login
    local sel="app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=$COMPONENT" using
    using=$(oc get notebooks.kubeflow.org -A -o json 2>/dev/null \
        | jq -r '.items[] | select((.metadata.annotations["notebooks.opendatahub.io/last-image-selection"] // "") | startswith("codeserver-opencode")) | .metadata.namespace + "/" + .metadata.name' 2>/dev/null || true)
    if [ -n "$using" ]; then
        print_warning "These workbenches reference the image being removed (they will fail to start until moved to another image):"
        echo "$using"
    fi
    print_step "Dashboard ImageStreams in $APPS_NS..."
    # Selector only: oc refuses names together with -l, which aborted the whole delete under set -e.
    oc delete is -n "$APPS_NS" -l "$sel" --ignore-not-found
    print_step "BuildConfigs, ImageStreams in $NAMESPACE..."
    oc delete bc,is -n "$NAMESPACE" -l "$sel" --ignore-not-found
    print_step "Image puller RoleBinding, per-project claude-model Secrets and ServiceAccounts..."
    oc delete secret,serviceaccount,rolebinding -A -l "$sel" --ignore-not-found
    print_info "Kept: the model (devspaces-claude-demo --delete-model), Dev Spaces, other demos."
}

################################################################################
# Dispatch
################################################################################

if [ "$DO_STATUS" = true ]; then show_status; exit 0; fi
if [ "$DO_DELETE" = true ]; then do_delete; exit 0; fi
if [ -n "$CONFIGURE_PROJECT" ]; then do_configure_project; exit 0; fi
if [ -n "$CLAUDE_TOKEN_PROJECT" ]; then do_claude_token; exit 0; fi
do_build
