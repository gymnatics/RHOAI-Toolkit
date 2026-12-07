#!/bin/bash
################################################################################
# Dev Spaces + Claude Code (and opencode) on a vLLM model served from RHOAI
################################################################################
# DEMO ONLY. Anthropic does not support Claude Code with non-Claude models.
# Claude Code is proprietary: it is built on-cluster from the npm registry at a pinned
# version and digest (demo/lib/coding-agents/versions.conf), never vendored in this
# repository and never pushed to an external registry.
#
# Pattern adapted from demo/dra-gpu-demo/deploy.sh. Portions of the config and wrapper are
# adapted from https://github.com/cbtham/RHAI-Workbench with the author's permission;
# modified. See NOTICE and README.md in this directory.
#
# Usage:
#   ./deploy.sh --users alice,bob --install-devspaces --deploy-model   # full stack
#   ./deploy.sh --users alice --model-isvc NAME --model-namespace NS    # reuse a model
#   ./deploy.sh --render /tmp/out --users alice                         # offline render
#   ./deploy.sh --status | --delete | --delete-model | --purge | --uninstall-devspaces
#   ./deploy.sh --rotate-tokens --users alice | --revoke-user alice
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
source "$ROOT_DIR/lib/functions/operators.sh"
source "$ROOT_DIR/demo/lib/coding-agents/coding-agents.sh"
ca_load_versions

MANIFESTS_DIR="$SCRIPT_DIR/manifests"
COMPONENT="devspaces"
CREATED_BY="devspaces-claude-demo"
AUTOMOUNT_SECRET="ai-coding-model-env"
CA_CONFIGMAP="ai-coding-ingress-ca"
EDITOR_CONFIGMAP="ai-coding-claude-terminal-editor"
TERMINAL_EDITOR_ID="rhoai-toolkit/claude-terminal/latest"
# Claude logo (used with permission) for the sample tile and the terminal editor.
CLAUDE_ICON_B64=$(base64 < "$SCRIPT_DIR/assets/claude-logo.png" | tr -d '\n')
export CLAUDE_ICON_B64

################################################################################
# Configuration
################################################################################

NAMESPACE="$CA_DEFAULT_NAMESPACE"
USERS=""
MODEL_NAME="$CA_DEFAULT_MODEL_NAME"
MODEL_URI="$CA_DEFAULT_MODEL_URI"
MAX_MODEL_LEN="$CA_DEFAULT_MAX_MODEL_LEN"
MODEL_ISVC=""
MODEL_NS=""
TOOL_CALL_PARSER=""
REASONING_PARSER=""
MODEL_ENABLE_THINKING=false
ENDPOINT="route"
DEVFILE_URL=""
RENDER_DIR=""
REVOKE_USER=""
DO_INSTALL_DS=false
DO_DEPLOY_MODEL=false
DO_WITH_OPENCODE=false
DO_NO_SAMPLES=false
DO_TERMINAL_EDITOR=false
DO_REBUILD=false
DO_ROTATE=false
DO_STATUS=false
DO_DELETE=false
DO_DELETE_MODEL=false
DO_PURGE=false
DO_UNINSTALL_DS=false

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Dev Spaces workspaces with Claude Code (and optionally opencode) talking to a vLLM model on RHOAI.
DEMO ONLY: Anthropic does not support Claude Code with non-Claude models.

Options:
  -n, --namespace NS        Build/model namespace (default: ai-coding-demo)
  --users u1,u2             Dev Spaces users to provision (token + automount Secret + image pull)
  --install-devspaces       Install Dev Spaces (Subscription + CheCluster) if none exists
  --deploy-model            Deploy the dedicated model InferenceService (default name: $CA_DEFAULT_MODEL_NAME)
  --model-isvc NAME         Reuse an existing InferenceService (must have enable-auth and tool calling)
  --model-namespace NS      Namespace of the reused InferenceService (default: --namespace)
  --model-uri URI           Modelcar URI (default: $CA_DEFAULT_MODEL_URI)
  --max-model-len N         vLLM --max-model-len (default: $CA_DEFAULT_MAX_MODEL_LEN)
  --tool-call-parser P      Override the vLLM tool-call parser (default: by model family)
  --reasoning-parser P      Override the reasoning parser ("none" disables; default: by model family)
  --enable-thinking         Keep Qwen3 thinking mode on (default off: <think> text leaks into answers via /v1/messages)
  --endpoint route|internal Model endpoint users get (default: route; internal avoids the 30s HAProxy timeout)
  --with-opencode           Also bake opencode (pinned, sha256-verified) into the workspace image
  --devfile-url URL         Raw URL of devfile.yaml (default: from git origin + current branch)
  --no-samples-tile         Skip the Dev Spaces getting-started sample ConfigMap
  --terminal-editor         Also register a "Claude Code Terminal" editor (browser terminal, no VS Code)
                            and print a factory URL that opens the workspace with it
  --rebuild-image           Rebuild the workspace image even if it exists (also after a Dev Spaces upgrade)
  --rotate-tokens           Delete and recreate each user's model token, recopy it (restart workspaces)
  --revoke-user U           Remove one user's token, RoleBinding, automount Secret and pull access
  --render DIR              Render all manifests into DIR and exit (offline, no oc needed)
  --status                  Show state
  --delete                  Remove demo resources by label (never user namespaces/CheCluster/Subscription)
  --delete-model            Remove the model InferenceService, ServingRuntime and Role (if labelled)
  --purge                   Delete --delete and --delete-model, then the namespace if nothing else remains
  --uninstall-devspaces     Remove Dev Spaces only if this toolkit installed it (marker labels)
  -h, --help                Show this help
EOF
}

################################################################################
# Parse Arguments
################################################################################

while [[ $# -gt 0 ]]; do
    case $1 in
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        --users) USERS="$2"; shift 2 ;;
        --install-devspaces) DO_INSTALL_DS=true; shift ;;
        --deploy-model) DO_DEPLOY_MODEL=true; shift ;;
        --model-isvc) MODEL_ISVC="$2"; shift 2 ;;
        --model-namespace) MODEL_NS="$2"; shift 2 ;;
        --model-uri) MODEL_URI="$2"; shift 2 ;;
        --max-model-len) MAX_MODEL_LEN="$2"; shift 2 ;;
        --tool-call-parser) TOOL_CALL_PARSER="$2"; shift 2 ;;
        --reasoning-parser) REASONING_PARSER="$2"; shift 2 ;;
        --enable-thinking) MODEL_ENABLE_THINKING=true; shift ;;
        --endpoint) ENDPOINT="$2"; shift 2 ;;
        --with-opencode) DO_WITH_OPENCODE=true; shift ;;
        --devfile-url) DEVFILE_URL="$2"; shift 2 ;;
        --no-samples-tile) DO_NO_SAMPLES=true; shift ;;
        --terminal-editor) DO_TERMINAL_EDITOR=true; shift ;;
        --rebuild-image) DO_REBUILD=true; shift ;;
        --rotate-tokens) DO_ROTATE=true; shift ;;
        --revoke-user) REVOKE_USER="$2"; shift 2 ;;
        --render) RENDER_DIR="$2"; shift 2 ;;
        --status) DO_STATUS=true; shift ;;
        --delete) DO_DELETE=true; shift ;;
        --delete-model) DO_DELETE_MODEL=true; shift ;;
        --purge) DO_PURGE=true; shift ;;
        --uninstall-devspaces) DO_UNINSTALL_DS=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

case "$ENDPOINT" in route|internal) ;; *) print_error "--endpoint must be route or internal"; exit 1 ;; esac
export TOOL_CALL_PARSER REASONING_PARSER MODEL_ENABLE_THINKING
WORKSPACE_IMAGE_REF="image-registry.openshift-image-registry.svc:5000/${NAMESPACE}/claude-code-workspace:stable"

# Where the model lives: the reused ISVC's namespace, or the build namespace for the dedicated model.
if [ -n "$MODEL_ISVC" ]; then
    MODEL_NAME="$MODEL_ISVC"
    MODEL_NS="${MODEL_NS:-$NAMESPACE}"
else
    MODEL_NS="${MODEL_NS:-$NAMESPACE}"
fi

################################################################################
# Helpers
################################################################################

user_list() { echo "$USERS" | tr ',' ' '; }

# Raw devfile URL from git origin + current branch (override: --devfile-url)
compute_devfile_url() {
    [ -n "$DEVFILE_URL" ] && return 0
    local remote branch path
    remote=$(git -C "$ROOT_DIR" remote get-url origin 2>/dev/null || true)
    branch=$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    if [ -z "$remote" ] || [ -z "$branch" ] || [ "$branch" = "HEAD" ]; then
        print_warning "Cannot derive the devfile URL from git; pass --devfile-url"
        DEVFILE_URL="https://example.invalid/devfile.yaml"
        return 0
    fi
    remote="${remote%.git}"
    case "$remote" in
        git@github.com:*) path="${remote#git@github.com:}" ;;
        https://github.com/*) path="${remote#https://github.com/}" ;;
        ssh://git@github.com/*) path="${remote#ssh://git@github.com/}" ;;
        *) print_warning "Origin '$remote' is not on github.com; pass --devfile-url"
           DEVFILE_URL="https://example.invalid/devfile.yaml"; return 0 ;;
    esac
    DEVFILE_URL="https://raw.githubusercontent.com/${path}/${branch}/demo/devspaces-claude-demo/devfile.yaml"
    if ! git -C "$ROOT_DIR" rev-parse --verify -q "origin/${branch}" >/dev/null 2>&1; then
        print_warning "Branch '$branch' is not on origin (or not fetched): the devfile URL will 404 until you push it."
    fi
}

# Dev Spaces version gate: >= 3.30 (warn on 3.30: support ends 2027-01-30)
check_devspaces_version() {
    local v="$DEVSPACES_VERSION"
    if [ -z "$v" ]; then
        print_error "Cannot determine the installed Dev Spaces version (no devspacesoperator CSV)"
        exit 1
    fi
    if [ "$(printf '%s\n%s\n' "3.30" "$v" | sort -V | head -1)" != "3.30" ]; then
        print_error "Dev Spaces $v is older than 3.30 (required)"
        exit 1
    fi
    if [ "$v" = "3.30" ]; then
        print_warning "Dev Spaces 3.30: support ends 2027-01-30. Upgrades go one minor at a time with workspaces stopped; then re-run with --rebuild-image (the UDI tag follows the installed version)."
    fi
}

# user_namespace <user> [create]: Dev Spaces namespace of a user.
# Found by annotation che.eclipse.org/username on namespaces labelled component=workspaces-namespace;
# otherwise (with "create") pre-provisioned from the CheCluster namespace template.
# [verify live] the labels/annotation used for pre-provisioning.
user_namespace() {
    local user="$1" create="${2:-}" ns slug
    ns=$(oc get namespace -l app.kubernetes.io/component=workspaces-namespace -o json 2>/dev/null \
        | jq -r --arg u "$user" '[.items[] | select(.metadata.annotations["che.eclipse.org/username"] == $u)][0].metadata.name // empty')
    if [ -n "$ns" ]; then echo "$ns"; return 0; fi
    [ "$create" = "create" ] || return 1
    slug=$(ca_slug "$user")
    ns="${DEVSPACES_USER_NS_TEMPLATE//<username>/$slug}"
    ns="${ns//<userid>/$slug}"
    if ! oc get namespace "$ns" &>/dev/null; then
        print_info "Pre-provisioning Dev Spaces namespace $ns for $user" >&2
        oc create namespace "$ns" >/dev/null
        oc label namespace "$ns" app.kubernetes.io/part-of=che.eclipse.org \
            app.kubernetes.io/component=workspaces-namespace \
            "rhoai-toolkit.io/created-by=$CREATED_BY" --overwrite >/dev/null
        oc annotate namespace "$ns" "che.eclipse.org/username=$user" --overwrite >/dev/null
    fi
    echo "$ns"
}

# Resolve the model (name, namespace, URLs, id, context) for provisioning. Sets:
#   MODEL_ID MODEL_CONTEXT MODEL_URL (the endpoint users get) and MODEL_ROUTE_URL / MODEL_INTERNAL_URL
resolve_model_context() {
    if [ -n "$MODEL_ISVC" ]; then
        ca_validate_reused_model "$MODEL_NAME" "$MODEL_NS" || exit 1
    elif ! oc get inferenceservice "$MODEL_NAME" -n "$MODEL_NS" &>/dev/null; then
        print_error "No model: pass --deploy-model, or --model-isvc NAME [--model-namespace NS]"
        exit 1
    fi
    ca_model_urls "$MODEL_NAME" "$MODEL_NS"
    MODEL_ID=$(resolve_served_model_id "$MODEL_NAME" "$MODEL_NS")
    MODEL_CONTEXT=$(oc get inferenceservice "$MODEL_NAME" -n "$MODEL_NS" -o json \
        | jq -r '[.spec.predictor.model.args[]?, .spec.predictor.containers[]?.args[]?]
            | map(select(startswith("--max-model-len=")) | sub("^--max-model-len="; "")) | .[0] // "32768"')
    if [ "$ENDPOINT" = "internal" ]; then
        MODEL_URL="$MODEL_INTERNAL_URL"
    else
        MODEL_URL="$MODEL_ROUTE_URL"
    fi
    if [ -z "$MODEL_URL" ]; then
        print_error "InferenceService $MODEL_NS/$MODEL_NAME has no .status.url yet (not Ready?)"
        exit 1
    fi
}

# Does the route host present a certificate this machine trusts? (curl exit 60/58/77/35/51 = no)
ingress_cert_untrusted() {
    local rc=0
    curl -s -o /dev/null --max-time 15 "$MODEL_ROUTE_URL" || rc=$?
    case $rc in 60|58|77|35|51|59) return 0 ;; *) return 1 ;; esac
}

# CA ConfigMap in the CheCluster namespace (picked up by Dev Spaces as a CA bundle).
# [verify live] the in-workspace path; override with DEVSPACES_CA_PATH.
ensure_ca_configmap() {
    NEED_CA=false
    local pem
    pem=$(mktemp)
    if [ "$ENDPOINT" = "internal" ]; then
        oc get configmap openshift-service-ca.crt -n "$MODEL_NS" -o jsonpath='{.data.service-ca\.crt}' >> "$pem" 2>/dev/null || true
        echo >> "$pem"
        NEED_CA=true
    elif ingress_cert_untrusted; then
        oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}' >> "$pem" 2>/dev/null || true
        echo >> "$pem"
        NEED_CA=true
    fi
    if [ "$NEED_CA" = true ]; then
        print_step "Ingress/service CA is not publicly trusted: publishing a CA bundle ConfigMap for Dev Spaces..."
        oc create configmap "$CA_CONFIGMAP" -n "$DEVSPACES_NS" --from-file=ca.crt="$pem" --dry-run=client -o yaml | oc apply -f - >/dev/null
        oc label configmap "$CA_CONFIGMAP" -n "$DEVSPACES_NS" \
            app.kubernetes.io/part-of=che.eclipse.org app.kubernetes.io/component=ca-bundle \
            "rhoai-toolkit.io/created-by=$CREATED_BY" app.kubernetes.io/managed-by=rhoai-toolkit --overwrite >/dev/null
        print_info "Running workspaces need a restart to pick up the CA bundle."
    else
        print_success "Model endpoint certificate is publicly trusted; no CA bundle needed"
    fi
    [ -n "$pem" ] && rm -f "$pem"
}

# provision_user <user>: image pull access, client token, automount Secret
provision_user() {
    local user="$1" uns slug sa tmp
    slug=$(ca_slug "$user")
    sa="cc-${slug}"
    uns=$(user_namespace "$user" create)
    print_step "User $user -> namespace $uns, ServiceAccount $MODEL_NS/$sa"

    NAMESPACE="$NAMESPACE" RB_NAME="ai-coding-puller-${slug}" SUBJECT_GROUP="system:serviceaccounts:${uns}" COMPONENT="$COMPONENT" \
        ca_envsubst_file "$CA_MANIFESTS/image-puller-rolebinding.yaml.tmpl" '${NAMESPACE} ${RB_NAME} ${SUBJECT_GROUP} ${COMPONENT}' | oc apply -f - >/dev/null

    ca_ensure_client_token "$sa" "$COMPONENT" "$MODEL_NAME" "$MODEL_NS"

    # The token goes through files in a private temp dir, never through process arguments.
    tmp=$(mktemp -d)
    chmod 700 "$tmp"
    printf '%s' "$MODEL_URL" > "$tmp/RHOAI_MODEL_URL"
    printf '%s' "$MODEL_ID" > "$tmp/RHOAI_MODEL_ID"
    printf '%s' "$MODEL_CONTEXT" > "$tmp/RHOAI_MODEL_CONTEXT"
    printf '%s' "$CA_TOKEN" > "$tmp/RHOAI_MODEL_TOKEN"
    local from_files=(--from-file="$tmp/RHOAI_MODEL_URL" --from-file="$tmp/RHOAI_MODEL_ID" \
        --from-file="$tmp/RHOAI_MODEL_CONTEXT" --from-file="$tmp/RHOAI_MODEL_TOKEN")
    if [ "${NEED_CA:-false}" = true ]; then
        printf '%s' "${DEVSPACES_CA_PATH:-/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem}" > "$tmp/NODE_EXTRA_CA_CERTS"
        from_files+=(--from-file="$tmp/NODE_EXTRA_CA_CERTS")
    fi
    oc create secret generic "$AUTOMOUNT_SECRET" -n "$uns" "${from_files[@]}" --dry-run=client -o yaml | oc apply -f - >/dev/null
    rm -rf "$tmp"
    oc label secret "$AUTOMOUNT_SECRET" -n "$uns" \
        controller.devfile.io/mount-to-devworkspace=true controller.devfile.io/watch-secret=true \
        app.kubernetes.io/part-of=ai-coding-demo app.kubernetes.io/component=$COMPONENT \
        app.kubernetes.io/managed-by=rhoai-toolkit --overwrite >/dev/null
    oc annotate secret "$AUTOMOUNT_SECRET" -n "$uns" controller.devfile.io/mount-as=env --overwrite >/dev/null
    print_success "Secret $uns/$AUTOMOUNT_SECRET ready (env: RHOAI_MODEL_URL/ID/CONTEXT/TOKEN)"
}

################################################################################
# Offline render
################################################################################

render_all() {
    local dir="$RENDER_DIR" u slug uns
    mkdir -p "$dir"
    compute_devfile_url
    local ds_ver="${DEVSPACES_VERSION:-3.30}"
    export NAMESPACE MODEL_NAME MODEL_URI MAX_MODEL_LEN
    NAMESPACE="$NAMESPACE" ca_envsubst_file "$CA_MANIFESTS/namespace.yaml.tmpl" '${NAMESPACE}' > "$dir/namespace.yaml"
    NAMESPACE="$NAMESPACE" MODEL_NAME="$MODEL_NAME" MODEL_URI="$MODEL_URI" MAX_MODEL_LEN="$MAX_MODEL_LEN" ca_render_model_isvc > "$dir/inferenceservice.yaml"
    UDI_IMAGE="registry.redhat.io/devspaces/udi-rhel9:${ds_ver}" WITH_OPENCODE="$DO_WITH_OPENCODE"
    export UDI_IMAGE WITH_OPENCODE
    ca_envsubst_file "$MANIFESTS_DIR/buildconfig.yaml.tmpl" \
        '${NAMESPACE} ${UDI_IMAGE} ${CLAUDE_CODE_VERSION} ${CLAUDE_CODE_NPM_INTEGRITY} ${CLAUDE_CODE_LINUX_X64_NPM_INTEGRITY} ${WITH_OPENCODE} ${OPENCODE_VERSION} ${OPENCODE_SHA256} ${TTYD_VERSION} ${TTYD_SHA256}' \
        > "$dir/buildconfig.yaml"
    NAMESPACE="$NAMESPACE" MODEL_NAME="$MODEL_NAME" ROLE_NAME="ai-coding-client-${MODEL_NAME}" COMPONENT="model" \
        ca_envsubst_file "$CA_MANIFESTS/model-client-role.yaml.tmpl" '${NAMESPACE} ${MODEL_NAME} ${ROLE_NAME} ${COMPONENT}' > "$dir/model-client-role.yaml"
    for u in $(user_list); do
        slug=$(ca_slug "$u"); uns="${slug}-devspaces"
        NAMESPACE="$NAMESPACE" SA_NAME="cc-${slug}" COMPONENT="$COMPONENT" \
            ca_envsubst_file "$CA_MANIFESTS/model-client-sa.yaml.tmpl" '${NAMESPACE} ${SA_NAME} ${COMPONENT}' > "$dir/user-${slug}-sa.yaml"
        NAMESPACE="$NAMESPACE" ROLE_NAME="ai-coding-client-${MODEL_NAME}" SA_NAME="cc-${slug}" COMPONENT="$COMPONENT" \
            ca_envsubst_file "$CA_MANIFESTS/model-client-rolebinding.yaml.tmpl" '${NAMESPACE} ${ROLE_NAME} ${SA_NAME} ${COMPONENT}' > "$dir/user-${slug}-rolebinding.yaml"
        NAMESPACE="$NAMESPACE" RB_NAME="ai-coding-puller-${slug}" SUBJECT_GROUP="system:serviceaccounts:${uns}" COMPONENT="$COMPONENT" \
            ca_envsubst_file "$CA_MANIFESTS/image-puller-rolebinding.yaml.tmpl" '${NAMESPACE} ${RB_NAME} ${SUBJECT_GROUP} ${COMPONENT}' > "$dir/user-${slug}-puller.yaml"
    done
    if [ "$DO_NO_SAMPLES" = false ]; then
        DEVSPACES_NS="${DEVSPACES_NS:-openshift-devspaces}" DEVFILE_URL="$DEVFILE_URL" \
            ca_envsubst_file "$MANIFESTS_DIR/getting-started-samples.yaml.tmpl" '${DEVSPACES_NS} ${DEVFILE_URL} ${CLAUDE_ICON_B64}' > "$dir/getting-started-samples.yaml"
    fi
    if [ "$DO_TERMINAL_EDITOR" = true ]; then
        DEVSPACES_NS="${DEVSPACES_NS:-openshift-devspaces}" WORKSPACE_IMAGE="$WORKSPACE_IMAGE_REF" \
            ca_envsubst_file "$MANIFESTS_DIR/editor-claude-terminal.yaml.tmpl" '${DEVSPACES_NS} ${WORKSPACE_IMAGE} ${CLAUDE_ICON_B64}' > "$dir/editor-claude-terminal.yaml"
    fi
    print_success "Rendered to $dir:"
    ls "$dir"
}

if [ -n "$RENDER_DIR" ]; then
    render_all
    exit 0
fi

################################################################################
# Actions
################################################################################

show_status() {
    print_header "Dev Spaces + Claude Code demo status"
    ca_require_login
    discover_devspaces
    echo "Dev Spaces: subscription=$DEVSPACES_SUB_EXISTS (toolkit-created: $DEVSPACES_SUB_MANAGED) checluster=${DEVSPACES_NS:-none}/${DEVSPACES_CHECLUSTER:-none} (toolkit-created: $DEVSPACES_CHE_MANAGED) version=${DEVSPACES_VERSION:-?}"
    [ -n "$DEVSPACES_HOST" ] && echo "Dev Spaces URL: $DEVSPACES_HOST"
    echo; echo "Namespace $NAMESPACE:"
    oc get inferenceservice,bc,is,builds,sa,rolebinding -n "$NAMESPACE" -l app.kubernetes.io/part-of=ai-coding-demo 2>&1 || true
    echo; echo "Automount Secrets (all namespaces):"
    oc get secret -A -l "app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=$COMPONENT,controller.devfile.io/mount-to-devworkspace=true" 2>&1 || true
    echo; echo "Sample tile / CA bundle ConfigMaps:"
    oc get configmap -A -l "rhoai-toolkit.io/created-by=$CREATED_BY" 2>&1 || true
}

do_delete() {
    print_header "Removing Dev Spaces demo resources (labelled)"
    ca_require_login
    local sel="app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=$COMPONENT"
    print_step "Per-user automount Secrets, token Secrets, ServiceAccounts, RoleBindings (all namespaces)..."
    oc delete secret,serviceaccount,rolebinding -A -l "$sel" --ignore-not-found
    print_step "Workspace BuildConfig/ImageStream..."
    oc delete bc,is -n "$NAMESPACE" -l "$sel" --ignore-not-found
    print_step "Samples tile and CA bundle ConfigMaps created by this demo..."
    oc delete configmap -A -l "rhoai-toolkit.io/created-by=$CREATED_BY,app.kubernetes.io/part-of=che.eclipse.org" --ignore-not-found
    print_info "Kept: user namespaces, the CheCluster, the Dev Spaces Subscription, the model (use --delete-model)."
}

do_delete_model() {
    print_header "Removing the dedicated model"
    ca_require_login
    local sel="app.kubernetes.io/part-of=ai-coding-demo,app.kubernetes.io/component=model"
    oc delete inferenceservice,servingruntime,role -n "$NAMESPACE" -l "$sel" --ignore-not-found
    print_info "Existing client tokens no longer work; the Role that authorised them is gone."
}

do_purge() {
    print_header "Purge"
    ca_require_login
    do_delete
    do_delete_model
    local left
    left=$(oc get all,bc,is,inferenceservice,servingruntime,sa,role,rolebinding,secret,configmap -n "$NAMESPACE" \
        -l app.kubernetes.io/part-of=ai-coding-demo -o name 2>/dev/null || true)
    if [ -n "$left" ]; then
        print_warning "Namespace $NAMESPACE keeps other components' resources; not deleting it:"
        echo "$left"
        return 0
    fi
    if [ "$(oc get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)" = "rhoai-toolkit" ]; then
        oc delete namespace "$NAMESPACE" --ignore-not-found
    else
        print_warning "Namespace $NAMESPACE was not created by this toolkit; leaving it"
    fi
}

do_uninstall_devspaces() {
    print_header "Uninstalling Dev Spaces (only if installed by this toolkit)"
    ca_require_login
    discover_devspaces
    if [ -n "$DEVSPACES_CHECLUSTER" ]; then
        if [ "$DEVSPACES_CHE_MANAGED" = true ]; then
            oc delete checluster "$DEVSPACES_CHECLUSTER" -n "$DEVSPACES_NS" --ignore-not-found --timeout=300s
        else
            print_warning "CheCluster $DEVSPACES_NS/$DEVSPACES_CHECLUSTER was not created by this toolkit; leaving it"
        fi
    fi
    if [ "$DEVSPACES_SUB_EXISTS" = true ]; then
        if [ "$DEVSPACES_SUB_MANAGED" = true ]; then
            local csv
            csv=$(oc get subscription devspaces -n openshift-operators -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
            oc delete subscription devspaces -n openshift-operators --ignore-not-found
            [ -n "$csv" ] && oc delete csv "$csv" -n openshift-operators --ignore-not-found
        else
            print_warning "The Dev Spaces Subscription was not created by this toolkit; leaving it"
        fi
    fi
    if [ "$DEVSPACES_CHE_MANAGED" = true ] && [ "$DEVSPACES_NS" = "openshift-devspaces" ]; then
        oc delete namespace openshift-devspaces --ignore-not-found
    fi
    print_info "User namespaces (<user>-devspaces) are never deleted."
}

do_revoke_user() {
    local user="$REVOKE_USER" slug uns sa
    print_header "Revoking $user"
    ca_require_login
    slug=$(ca_slug "$user"); sa="cc-${slug}"
    require_devspaces_discovered
    oc delete rolebinding "${sa}-model-client" -n "$MODEL_NS" --ignore-not-found
    oc delete secret "${sa}-token" -n "$MODEL_NS" --ignore-not-found
    oc delete serviceaccount "$sa" -n "$MODEL_NS" --ignore-not-found
    oc delete rolebinding "ai-coding-puller-${slug}" -n "$NAMESPACE" --ignore-not-found
    if uns=$(user_namespace "$user"); then
        oc delete secret "$AUTOMOUNT_SECRET" -n "$uns" --ignore-not-found
        print_info "Restart the user's running workspaces so the env vars disappear."
    fi
    print_success "Revoked $user (the token is invalid once its ServiceAccount is deleted)"
}

# Rotate/revoke need the CheCluster namespace and the user-namespace template (CA ConfigMap, user
# namespaces); without them oc would write into the current context's namespace.
require_devspaces_discovered() {
    discover_devspaces
    if [ -z "${DEVSPACES_NS:-}" ]; then
        print_error "No CheCluster found: Dev Spaces is not installed (run with --install-devspaces first)"
        exit 1
    fi
}

do_rotate_tokens() {
    print_header "Rotating tokens"
    ca_require_login
    local u slug
    [ -z "$USERS" ] && { print_error "--rotate-tokens needs --users"; exit 1; }
    require_devspaces_discovered
    resolve_model_context
    ensure_ca_configmap
    for u in $(user_list); do
        slug=$(ca_slug "$u")
        # A legacy SA token JWT only carries the SA name/UID and the Secret name (no Secret UID, no iat),
        # so recreating the Secret alone mints a byte-identical token and the old one stays valid
        # (seen live on OCP 4.22). Recreate the ServiceAccount: its new UID invalidates the old token.
        oc delete secret "cc-${slug}-token" -n "$MODEL_NS" --ignore-not-found --wait=true >/dev/null
        oc delete serviceaccount "cc-${slug}" -n "$MODEL_NS" --ignore-not-found --wait=true >/dev/null
        provision_user "$u"
    done
    print_warning "Running workspaces keep the old token in their environment: restart them. The model proxy caches auth results, so the old token keeps working for ~1-2 minutes."
}

################################################################################
# Main deploy flow
################################################################################

do_deploy() {
    print_header "Dev Spaces + Claude Code on OpenShift AI (demo; not supported by Anthropic)"
    ca_require_login
    ca_require_rhoai35

    # 1. Dev Spaces
    discover_devspaces
    if [ "$DO_INSTALL_DS" = true ]; then
        install_devspaces_operator
    elif [ -z "$DEVSPACES_CHECLUSTER" ]; then
        print_error "No CheCluster found. Re-run with --install-devspaces (never installs over an existing one)."
        exit 1
    fi
    check_devspaces_version
    print_success "Dev Spaces $DEVSPACES_VERSION in namespace $DEVSPACES_NS (${DEVSPACES_HOST})"

    # 2. Model
    ca_require_gpu_if_needed
    ca_ensure_namespace "$NAMESPACE"
    if [ "$DO_DEPLOY_MODEL" = true ] && [ -z "$MODEL_ISVC" ]; then
        export MODEL_NAME MODEL_URI MAX_MODEL_LEN NAMESPACE
        ca_deploy_model
        ca_wait_model "$NAMESPACE" "$MODEL_NAME" 900 || exit 1
    fi
    resolve_model_context
    print_info "Model: $MODEL_NS/$MODEL_NAME id=$MODEL_ID context=$MODEL_CONTEXT endpoint=$MODEL_URL"

    # 3. Workspace image (binary build)
    build_workspace_image

    # 4. CA bundle, per-user token + automount Secret
    ensure_ca_configmap
    local u first_user=""
    for u in $(user_list); do
        provision_user "$u"
        [ -z "$first_user" ] && first_user="$u"
    done

    # 5. Probe the Anthropic messages API (route endpoint only; the internal one is not reachable from here)
    if [ -n "$first_user" ]; then
        if [ "$ENDPOINT" = "route" ]; then
            ca_probe_messages "$MODEL_ROUTE_URL" "$CA_TOKEN" "$MODEL_ID" || print_warning "Claude Code will not work against this model image (no /v1/messages)."
        else
            print_info "Internal endpoint: skipping the host-side probe. From a workspace: curl -H \"Authorization: Bearer \$RHOAI_MODEL_TOKEN\" -d '{...}' \$RHOAI_MODEL_URL/messages/count_tokens"
        fi
    fi

    # 6. Samples tile + factory URL
    compute_devfile_url
    if [ "$DO_NO_SAMPLES" = false ]; then
        DEVSPACES_NS="$DEVSPACES_NS" DEVFILE_URL="$DEVFILE_URL" \
            ca_envsubst_file "$MANIFESTS_DIR/getting-started-samples.yaml.tmpl" '${DEVSPACES_NS} ${DEVFILE_URL} ${CLAUDE_ICON_B64}' | oc apply -f - >/dev/null
        print_success "Samples tile ConfigMap applied in $DEVSPACES_NS"
    fi
    local editor_param=""
    if [ "$DO_TERMINAL_EDITOR" = true ]; then
        DEVSPACES_NS="$DEVSPACES_NS" WORKSPACE_IMAGE="$WORKSPACE_IMAGE_REF" \
            ca_envsubst_file "$MANIFESTS_DIR/editor-claude-terminal.yaml.tmpl" '${DEVSPACES_NS} ${WORKSPACE_IMAGE} ${CLAUDE_ICON_B64}' | oc apply -f - >/dev/null
        print_success "Editor 'Claude Code Terminal' registered in $DEVSPACES_NS (Create Workspace > Choose an Editor)"
        editor_param="?che-editor=${TERMINAL_EDITOR_ID}"
    fi
    echo
    print_success "Done. Open a workspace:"
    echo "  Factory URL: ${DEVSPACES_HOST%/}/#${DEVFILE_URL}${editor_param}"
    echo "  Then run the devfile command 'claude-check', or: claude -p 'say hi'"
}

# GPU gate only when the demo deploys its own model
ca_require_gpu_if_needed() {
    if [ "$DO_DEPLOY_MODEL" = true ] && [ -z "$MODEL_ISVC" ]; then
        if ! oc get crd inferenceservices.serving.kserve.io &>/dev/null; then
            print_error "KServe CRD inferenceservices.serving.kserve.io not found"
            exit 1
        fi
        ca_require_gpu
    fi
}

build_workspace_image() {
    local ctx udi
    if [ "$DO_REBUILD" = false ] && [ -n "$(ca_istag_digest "$NAMESPACE" claude-code-workspace:stable)" ]; then
        print_success "Workspace image claude-code-workspace:stable exists (use --rebuild-image to rebuild)"
        return 0
    fi
    udi="registry.redhat.io/devspaces/udi-rhel9:${DEVSPACES_VERSION}"
    export NAMESPACE UDI_IMAGE="$udi" WITH_OPENCODE="$DO_WITH_OPENCODE"
    print_step "Applying BuildConfig (UDI base: $udi)..."
    ca_envsubst_file "$MANIFESTS_DIR/buildconfig.yaml.tmpl" \
        '${NAMESPACE} ${UDI_IMAGE} ${CLAUDE_CODE_VERSION} ${CLAUDE_CODE_NPM_INTEGRITY} ${CLAUDE_CODE_LINUX_X64_NPM_INTEGRITY} ${WITH_OPENCODE} ${OPENCODE_VERSION} ${OPENCODE_SHA256} ${TTYD_VERSION} ${TTYD_SHA256}' \
        | oc apply -f - >/dev/null
    ctx=$(mktemp -d)
    ca_assemble_context "$ctx" "$SCRIPT_DIR/image/Containerfile" "$ROOT_DIR/demo/lib/coding-agents/bin" "$ROOT_DIR/demo/lib/coding-agents/config"
    ca_start_binary_build claude-code-workspace "$NAMESPACE" "$ctx"
    rm -rf "$ctx"
}

################################################################################
# Dispatch
################################################################################

if [ "$DO_STATUS" = true ]; then show_status; exit 0; fi
if [ "$DO_UNINSTALL_DS" = true ]; then do_uninstall_devspaces; exit 0; fi
if [ "$DO_PURGE" = true ]; then do_purge; exit 0; fi
if [ "$DO_DELETE" = true ] || [ "$DO_DELETE_MODEL" = true ]; then
    [ "$DO_DELETE" = true ] && do_delete
    [ "$DO_DELETE_MODEL" = true ] && do_delete_model
    exit 0
fi
if [ -n "$REVOKE_USER" ]; then do_revoke_user; exit 0; fi
if [ "$DO_ROTATE" = true ]; then do_rotate_tokens; exit 0; fi
do_deploy
