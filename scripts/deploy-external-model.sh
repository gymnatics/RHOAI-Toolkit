#!/bin/bash
################################################################################
# Deploy a MaaS External Model (any OpenAI-compatible / Anthropic-style provider)
################################################################################
# Renders ExternalProvider / ExternalModel / MaaSModelRef / MaaSSubscription /
# MaaSAuthPolicy from user input (flags or TTY prompts) using the generic
# templates in lib/manifests/maas/external-models/generic/. Presets
# (openai, gemini, bedrock, anthropic, openrouter) only supply defaults.
# Manifests stay the source of truth (see .cursor/rules/manifests-source-of-truth.mdc);
# this script handles validation, secret creation (imperative -- the API key is
# never written to a manifest or passed on a command line) and version-aware
# CRD selection (ExternalProvider is RHOAI 3.5+; 3.4 uses a standalone ExternalModel).
#
# Usage:
#   ./scripts/deploy-external-model.sh --provider openai --api-key-file ~/openai.key
#   OPENROUTER_API_KEY=... ./scripts/deploy-external-model.sh --provider openrouter
#   ./scripts/deploy-external-model.sh --name my-model --provider-type openai \
#       --endpoint https://api.example.com --path /v1/chat/completions \
#       --target-model vendor/model --api-key-file ./key
#   ./scripts/deploy-external-model.sh --provider openai --dry-run
#   ./scripts/deploy-external-model.sh --list-providers
#   ./scripts/deploy-external-model.sh --delete --name my-model
#
# Offline tests: tests/test-external-model-render.sh
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh" 2>/dev/null || {
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
}
source "$ROOT_DIR/lib/utils/rhoai-version.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/external-model.sh"

DRY_RUN=false

# Messages go to stderr during --dry-run so stdout stays pure YAML.
_say() {
    if [ "$DRY_RUN" = true ]; then echo -e "$1" >&2; else echo -e "$1"; fi
}
print_step() { _say "${CYAN}▶ $1${NC}"; }
print_success() { _say "${GREEN}✓ $1${NC}"; }
print_error() { echo -e "${RED}✗ $1${NC}" >&2; }
print_warning() { _say "${YELLOW}⚠ $1${NC}"; }
print_info() { _say "${BLUE}ℹ $1${NC}"; }

# ---- defaults / state --------------------------------------------------------
PRESET=""
F_NAME=""; F_CLIENT_MODEL_NAME=""; F_NAMESPACE=""; F_MAAS_NAMESPACE=""
F_PROVIDER_NAME=""; F_PROVIDER_TYPE=""; F_ENDPOINT=""; F_API_FORMAT=""
F_API_PATH=""; F_TARGET_MODEL=""; F_WEIGHT=""; F_AUTH_TYPE=""; F_SECRET_NAME=""
F_API_KEY_FILE=""; F_API_KEY=""; F_SUBSCRIPTION_NAME=""; F_AUTH_POLICY_NAME=""
F_PRIORITY=""; F_RHOAI_VERSION=""; F_OUTPUT_DIR=""
F_PORT=""; F_TLS=""
TOKEN_LIMITS_IN=(); OWNER_GROUPS_IN=(); OWNER_USERS_IN=(); AUTH_GROUPS_IN=(); AUTH_USERS_IN=()
SKIP_GOVERNANCE=false; DELETE_MODE=false; KEEP_PROVIDER=false; LIST_PROVIDERS=false
TIMEOUT=120; YES=false; FORCE=false

# Help text (lines starting with '#| ' are printed by usage()):
#| Usage: deploy-external-model.sh [options]
#|
#| Provider (preset or fully custom):
#|   --provider|--preset <name>   Preset defaults: openai, gemini, bedrock, anthropic, openrouter
#|   --name <model>               MaaS model name (default: preset, else derived from --target-model)
#|   --client-model-name <n>      Model id clients send (ExternalModel spec.modelName; default: --name)
#|   --provider-name <n>          ExternalProvider name (default: preset, else endpoint host with dots->dashes)
#|   --provider-type <t>          ExternalProvider spec.provider (free-form; built-ins: openai anthropic azure vertex bedrock)
#|   --endpoint <host>            Upstream FQDN (scheme/path are stripped; only port 443 is supported)
#|   --api-format <f>             openai-chat (default) | messages | openai-responses | vertex-messages
#|   --path <path>                Upstream API path (default by format, e.g. /v1/chat/completions)
#|   --target-model <id>          Model id at the provider
#|   --weight <0-100>             Provider ref weight (default 100)
#|   --port 443 / --tls true      Accepted only with their single supported value
#|   -n, --namespace <ns>         Namespace for provider/model objects (default external-models)
#|   --maas-namespace <ns>        MaaS namespace (default models-as-a-service)
#|
#| Credentials (never passed in argv by default):
#|   --auth-type <t>              apikey (default) | simple | sigv4 | oauth2 (non-apikey: bring your own secret)
#|   --secret-name <n>            Secret name (default <provider-name>-api-key)
#|   --api-key-file <file>        Read the API key from a file
#|   env EXTERNAL_MODEL_API_KEY   or the preset's env var (e.g. OPENAI_API_KEY)
#|   --api-key <key>              DEPRECATED: visible in process list and shell history
#|   (no key given on a TTY: prompted silently; an existing secret is reused and re-labelled)
#|
#| Governance:
#|   --subscription-name <n>      default <name>-free
#|   --auth-policy-name <n>       default <name>-access
#|   --token-limit <N/W>          repeatable, e.g. 10000/1h or 1000000/24h (default 10000/1h)
#|   --group <g> / --user <u>     subscription owners, repeatable (default group system:authenticated)
#|   --auth-group <g> / --auth-user <u>   auth policy subjects (default: same as owners)
#|   --priority <n>               default 10
#|   --skip-governance            do not create MaaSSubscription / MaaSAuthPolicy
#|
#| Behaviour:
#|   --dry-run                    render to stdout (or --output-dir); never renders the Secret
#|   --output-dir <dir>           with --dry-run: one file per object plus kustomization.yaml
#|   --rhoai-version <3.4|3.5|3.6> skip cluster version detection
#|   --delete                     remove the model (needs --name or --provider <preset>)
#|   --keep-provider              with --delete: keep ExternalProvider and secret
#|   --list-providers             show presets, built-in provider types, apiFormat and auth.type values
#|   --timeout <s>                wait for MaaSModelRef Ready (default 120)
#|   --yes|--non-interactive      never prompt
#|   --force                      override safety checks (3.4 gates, shared provider/secret overwrite)
#|   -h, --help
usage() {
    sed -n 's/^#| \{0,1\}//p' "${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --provider|--preset) PRESET="$2"; shift 2 ;;
        --name) F_NAME="$2"; shift 2 ;;
        --client-model-name) F_CLIENT_MODEL_NAME="$2"; shift 2 ;;
        -n|--namespace) F_NAMESPACE="$2"; shift 2 ;;
        --maas-namespace) F_MAAS_NAMESPACE="$2"; shift 2 ;;
        --provider-name) F_PROVIDER_NAME="$2"; shift 2 ;;
        --provider-type) F_PROVIDER_TYPE="$2"; shift 2 ;;
        --endpoint) F_ENDPOINT="$2"; shift 2 ;;
        --port) F_PORT="$2"; shift 2 ;;
        --tls) F_TLS="$2"; shift 2 ;;
        --api-format) F_API_FORMAT="$2"; shift 2 ;;
        --path) F_API_PATH="$2"; shift 2 ;;
        --target-model) F_TARGET_MODEL="$2"; shift 2 ;;
        --weight) F_WEIGHT="$2"; shift 2 ;;
        --auth-type) F_AUTH_TYPE="$2"; shift 2 ;;
        --secret-name) F_SECRET_NAME="$2"; shift 2 ;;
        --api-key-file) F_API_KEY_FILE="$2"; shift 2 ;;
        --api-key) F_API_KEY="$2"; shift 2 ;;
        --subscription-name) F_SUBSCRIPTION_NAME="$2"; shift 2 ;;
        --auth-policy-name) F_AUTH_POLICY_NAME="$2"; shift 2 ;;
        --token-limit) TOKEN_LIMITS_IN+=("$2"); shift 2 ;;
        --group) OWNER_GROUPS_IN+=("$2"); shift 2 ;;
        --user) OWNER_USERS_IN+=("$2"); shift 2 ;;
        --auth-group) AUTH_GROUPS_IN+=("$2"); shift 2 ;;
        --auth-user) AUTH_USERS_IN+=("$2"); shift 2 ;;
        --priority) F_PRIORITY="$2"; shift 2 ;;
        --skip-governance) SKIP_GOVERNANCE=true; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        --output-dir) F_OUTPUT_DIR="$2"; shift 2 ;;
        --rhoai-version) F_RHOAI_VERSION="$2"; shift 2 ;;
        --delete) DELETE_MODE=true; shift ;;
        --keep-provider) KEEP_PROVIDER=true; shift ;;
        --list-providers) LIST_PROVIDERS=true; shift ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --yes|--non-interactive) YES=true; shift ;;
        --force) FORCE=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) print_error "Unknown option: $1"; usage >&2; exit 1 ;;
    esac
done

AUTH_ENUM_CRD="externalproviders.inference.opendatahub.io"
AUTH_ENUM_JP='{.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.auth.properties.type.enum}'

################################################################################
# --list-providers (works offline)
################################################################################
if [ "$LIST_PROVIDERS" = true ]; then
    echo "Presets (lib/manifests/maas/external-models/presets/):"
    printf '  %-11s %-15s %-42s %-14s %-9s %s\n' NAME TYPE ENDPOINT FORMAT MIN_RHOAI NOTE
    for f in "$EM_PRESET_DIR"/*.conf; do
        p=$(basename "$f" .conf)
        EM_P_PROVIDER_TYPE=""; EM_P_ENDPOINT=""; EM_P_API_FORMAT=""; EM_P_MIN_RHOAI=""; EM_P_NOTE=""
        em_load_preset "$p"
        printf '  %-11s %-15s %-42s %-14s %-9s %s\n' "$p" "$EM_P_PROVIDER_TYPE" "$EM_P_ENDPOINT" "$EM_P_API_FORMAT" "$EM_P_MIN_RHOAI" "$EM_P_NOTE"
    done
    echo ""
    echo "ExternalProvider spec.provider: free-form string (no CRD enum)."
    echo "  Built-ins with provider-specific auth headers: $EM_BUILTIN_PROVIDERS"
    echo "  Any other value falls back to 'Authorization: Bearer <key>'."
    echo "  (bedrock-openai = Bedrock Mantle with an ABSK key; 'bedrock' itself is SigV4.)"
    echo ""
    echo "apiFormat values accepted by this script (* = listed by the 3.5.4 CRD description):"
    for f in $EM_API_FORMATS_ACCEPTED; do
        mark=" "; for l in $EM_API_FORMATS_CRD_LISTED; do [ "$l" = "$f" ] && mark="*"; done
        echo "  $mark $f"
    done
    echo ""
    live=$(em_discover_enum "$AUTH_ENUM_CRD" "$AUTH_ENUM_JP")
    if [ -n "$live" ]; then
        echo "auth.type (live enum from this cluster): $live"
    else
        echo "auth.type live enum unavailable (not logged in or CRD missing); documented set: $EM_AUTH_TYPES_DEFAULT"
    fi
    echo "  apikey = script creates the secret; simple/sigv4/oauth2 = bring your own secret (--secret-name)."
    exit 0
fi

################################################################################
# Input resolution: preset < flags
################################################################################
if [ "$F_PORT" != "" ] && [ "$F_PORT" != "443" ]; then
    print_error "Non-443 ports and plaintext endpoints are not supported: the RHOAI 3.5 ExternalProvider CRD has no port/TLS field"
    exit 1
fi
if [ "$F_TLS" != "" ] && [ "$F_TLS" != "true" ]; then
    print_error "Non-443 ports and plaintext endpoints are not supported: the RHOAI 3.5 ExternalProvider CRD has no port/TLS field (--tls false refused)"
    exit 1
fi
if [ -n "$F_OUTPUT_DIR" ] && [ "$DRY_RUN" != true ]; then
    print_error "--output-dir requires --dry-run"
    exit 1
fi

EM_P_PROVIDER_NAME=""; EM_P_PROVIDER_TYPE=""; EM_P_LEGACY_PROVIDER=""; EM_P_ENDPOINT=""
EM_P_API_FORMAT=""; EM_P_API_PATH=""; EM_P_TARGET_MODEL=""; EM_P_MODEL_NAME=""
EM_P_CLIENT_MODEL_NAME=""; EM_P_SECRET_NAME=""; EM_P_API_KEY_ENV=""; EM_P_MIN_RHOAI=""; EM_P_NOTE=""
if [ -n "$PRESET" ]; then
    em_load_preset "$PRESET" || exit 1
fi

INTERACTIVE=false
if [ -t 0 ] && [ "$YES" != true ]; then INTERACTIVE=true; fi

# ask <varname> <label> [default] -- only when interactive
ask() {
    local var="$1" label="$2" def="${3:-}" ans
    if [ "$INTERACTIVE" != true ]; then return 0; fi
    if [ -n "$def" ]; then read -r -p "$label [$def]: " ans; ans="${ans:-$def}"; else read -r -p "$label: " ans; fi
    printf -v "$var" '%s' "$ans"
}

EM_NAMESPACE="${F_NAMESPACE:-external-models}"
EM_MAAS_NAMESPACE="${F_MAAS_NAMESPACE:-models-as-a-service}"

################################################################################
# RHOAI version
################################################################################
if [ -n "$F_RHOAI_VERSION" ]; then
    if ! printf '%s' "$F_RHOAI_VERSION" | grep -Eq '^[0-9]+\.[0-9]+$'; then
        print_error "--rhoai-version must look like 3.4, 3.5 or 3.6"
        exit 1
    fi
    export RHOAI_VERSION="${F_RHOAI_VERSION}.0"
    export RHOAI_MAJOR_VERSION="${F_RHOAI_VERSION%%.*}"
    export RHOAI_MINOR_VERSION="${F_RHOAI_VERSION#*.}"
    EM_VERSION_PRECISE=false   # X.Y only: the patch level is unknown
    LOGGED_IN=false
    oc whoami --request-timeout=5s &>/dev/null && LOGGED_IN=true
else
    LOGGED_IN=false
    EM_VERSION_PRECISE=false
    oc whoami --request-timeout=5s &>/dev/null && LOGGED_IN=true
    if [ "$LOGGED_IN" = true ]; then
        detect_rhoai_version 1>&2 2>/dev/null || true
        # A full X.Y.Z (e.g. from the installed CSV) lets the 3.6.0-only gates below be exact
        if printf '%s' "$RHOAI_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then EM_VERSION_PRECISE=true; fi
        if [ -z "$RHOAI_MAJOR_VERSION" ] || [ "$RHOAI_MAJOR_VERSION" = "0" ] || [ "$RHOAI_VERSION" = "unknown" ]; then
            if oc get crd externalproviders.inference.opendatahub.io &>/dev/null; then
                print_warning "RHOAI version detection failed; ExternalProvider CRD present -> assuming 3.5+ path"
                export RHOAI_VERSION="3.5.0"; export RHOAI_MAJOR_VERSION=3; export RHOAI_MINOR_VERSION=5
            else
                print_error "Could not detect the RHOAI version and the ExternalProvider CRD is absent. Pass --rhoai-version 3.4|3.5|3.6."
                exit 1
            fi
        fi
    elif [ "$DRY_RUN" = true ]; then
        print_warning "Not logged in and no --rhoai-version: rendering for RHOAI 3.5 (pass --rhoai-version 3.4 for the legacy path)"
        export RHOAI_VERSION="3.5.0"; export RHOAI_MAJOR_VERSION=3; export RHOAI_MINOR_VERSION=5
    else
        print_error "Not logged in to OpenShift. Run: oc login <cluster-url> (or use --dry-run)"
        exit 1
    fi
fi
if [ "$DRY_RUN" != true ] && [ "$LOGGED_IN" != true ]; then
    print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
    exit 1
fi
IS_35=false
if is_rhoai_35_or_higher 2>/dev/null; then IS_35=true; fi
EM_IS_35="$IS_35"

if [ "$IS_35" = true ]; then
    # ipp-managed label is kept on 3.6 too: payload-processing (IPP) is absent on fresh
    # 3.6 installs, but the label is harmless and still selects the secret for the provider.
    MANAGED_LABEL="inference.llm-d.ai/ipp-managed=true"
else
    MANAGED_LABEL="inference.networking.k8s.io/bbr-managed=true"
fi
CREATED_LABEL_KEY="rhoai-toolkit.io/secret-created-by"
CREATED_LABEL="${CREATED_LABEL_KEY}=deploy-external-model"

################################################################################
# Names (needed by delete and apply)
################################################################################
MODEL_NAME_DEFAULT="${F_NAME:-$EM_P_MODEL_NAME}"
if [ -z "$MODEL_NAME_DEFAULT" ] && [ -n "$F_TARGET_MODEL" ]; then
    MODEL_NAME_DEFAULT=$(printf '%s' "$F_TARGET_MODEL" | tr '[:upper:]' '[:lower:]' | tr '/_:' '---' | sed 's/^-*//; s/-*$//')
fi

################################################################################
# Delete
################################################################################
if [ "$DELETE_MODE" = true ]; then
    EM_MODEL_NAME="$MODEL_NAME_DEFAULT"
    if [ -z "$EM_MODEL_NAME" ]; then
        print_error "--delete needs --name <model> or --provider <preset>"
        exit 1
    fi
    em_validate_dns1123_subdomain "$EM_MODEL_NAME" "model name" || exit 1
    SUB_NAME="${F_SUBSCRIPTION_NAME:-${EM_MODEL_NAME}-free}"
    POL_NAME="${F_AUTH_POLICY_NAME:-${EM_MODEL_NAME}-access}"

    run() {
        if [ "$DRY_RUN" = true ]; then echo "oc $*"; else oc "$@"; fi
    }

    DEL_PROVIDER=""; DEL_SECRET=""
    if [ "$IS_35" = true ]; then
        DEL_PROVIDER=$(oc get externalmodels.inference.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" -o jsonpath='{.spec.externalProviderRefs[0].ref.name}' 2>/dev/null || true)
        [ -z "$DEL_PROVIDER" ] && DEL_PROVIDER="${F_PROVIDER_NAME:-$EM_P_PROVIDER_NAME}"
        if [ -n "$DEL_PROVIDER" ]; then
            DEL_SECRET=$(oc get externalproviders.inference.opendatahub.io "$DEL_PROVIDER" -n "$EM_NAMESPACE" -o jsonpath='{.spec.auth.secretRef.name}' 2>/dev/null || true)
            [ -z "$DEL_SECRET" ] && DEL_SECRET="${F_SECRET_NAME:-${EM_P_SECRET_NAME:-${DEL_PROVIDER}-api-key}}"
        fi
    else
        DEL_SECRET=$(oc get externalmodel.maas.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" -o jsonpath='{.spec.credentialRef.name}' 2>/dev/null || true)
        [ -z "$DEL_SECRET" ] && DEL_SECRET="${F_SECRET_NAME:-$EM_P_SECRET_NAME}"
    fi

    OTHERS=""
    if [ "$IS_35" = true ] && [ -n "$DEL_PROVIDER" ]; then
        OTHERS=$(em_provider_in_use "$EM_NAMESPACE" "$DEL_PROVIDER" "$EM_MODEL_NAME" | tr '\n' ' ')
    elif [ "$IS_35" = false ] && [ -n "$DEL_SECRET" ]; then
        # 3.4: models share a secret through credentialRef (several models per preset are routine).
        OTHERS=$(oc get externalmodel.maas.opendatahub.io -n "$EM_NAMESPACE" -o json 2>/dev/null \
            | jq -r --arg s "$DEL_SECRET" --arg m "$EM_MODEL_NAME" \
                '.items[] | select(.spec.credentialRef.name == $s and .metadata.name != $m) | .metadata.name' \
            | tr '\n' ' ' || true)
        DEL_PROVIDER="$DEL_SECRET"
    fi

    if [ "$DRY_RUN" = true ]; then
        print_info "Planned deletes (dry-run, nothing executed):"
    else
        print_step "Removing external model '$EM_MODEL_NAME'..."
    fi
    run delete maassubscription,maasauthpolicy -n "$EM_MAAS_NAMESPACE" -l "rhoai-toolkit.io/external-model=$EM_MODEL_NAME" --ignore-not-found
    run delete maassubscription "$SUB_NAME" -n "$EM_MAAS_NAMESPACE" --ignore-not-found
    run delete maasauthpolicy "$POL_NAME" -n "$EM_MAAS_NAMESPACE" --ignore-not-found
    run delete maasmodelref "$EM_MODEL_NAME" -n "$EM_NAMESPACE" --ignore-not-found
    if [ "$IS_35" = true ]; then
        run delete externalmodels.inference.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" --ignore-not-found
        if [ "$DRY_RUN" = true ] || oc get externalmodel.maas.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" >/dev/null 2>&1; then
            print_info "A legacy maas.opendatahub.io ExternalModel of the same name owns the migrated objects; deleting it garbage-collects them (RHAI-135116). Full delete is intended here."
            run delete externalmodel.maas.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" --ignore-not-found
        fi
    else
        run delete externalmodel.maas.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" --ignore-not-found
    fi

    if [ "$KEEP_PROVIDER" = true ]; then
        print_info "--keep-provider: leaving ExternalProvider and secret in place"
    elif [ -n "$OTHERS" ]; then
        print_info "Provider '$DEL_PROVIDER' still used by: $OTHERS-- keeping ExternalProvider and secret"
    else
        if [ "$IS_35" = true ] && [ -n "$DEL_PROVIDER" ]; then
            run delete externalproviders.inference.opendatahub.io "$DEL_PROVIDER" -n "$EM_NAMESPACE" --ignore-not-found
        elif [ "$IS_35" = true ]; then
            print_info "Provider unknown (ExternalModel not found); pass --provider-name to include provider/secret cleanup"
        fi
        if [ -n "$DEL_SECRET" ]; then
            # Only secrets this script created; a reused, pre-existing secret is the user's.
            if [ "$DRY_RUN" = true ]; then
                echo "oc delete secret $DEL_SECRET -n $EM_NAMESPACE --ignore-not-found   # only if labelled $CREATED_LABEL"
            elif [ "$(oc get secret "$DEL_SECRET" -n "$EM_NAMESPACE" -o jsonpath="{.metadata.labels['rhoai-toolkit\.io/secret-created-by']}" 2>/dev/null)" = "deploy-external-model" ]; then
                oc delete secret "$DEL_SECRET" -n "$EM_NAMESPACE" --ignore-not-found
            elif oc get secret "$DEL_SECRET" -n "$EM_NAMESPACE" >/dev/null 2>&1; then
                print_info "Keeping secret '$DEL_SECRET': it was not created by this script (reused)"
            fi
        fi
    fi
    [ "$DRY_RUN" = true ] || print_success "External model '$EM_MODEL_NAME' removed"
    exit 0
fi

################################################################################
# Resolve remaining inputs (create/apply/dry-run)
################################################################################
EM_ENDPOINT_IN="${F_ENDPOINT:-$EM_P_ENDPOINT}"
EM_PROVIDER_TYPE="${F_PROVIDER_TYPE:-$EM_P_PROVIDER_TYPE}"
EM_TARGET_MODEL="${F_TARGET_MODEL:-$EM_P_TARGET_MODEL}"

ask EM_ENDPOINT_IN "Endpoint host (e.g. api.example.com)" "$EM_ENDPOINT_IN"
ask EM_PROVIDER_TYPE "Provider type (openai, anthropic, azure, vertex, bedrock, or custom)" "$EM_PROVIDER_TYPE"
ask EM_TARGET_MODEL "Target model id at the provider" "$EM_TARGET_MODEL"

MISSING=""
[ -z "$EM_ENDPOINT_IN" ] && MISSING="$MISSING --endpoint"
[ -z "$EM_PROVIDER_TYPE" ] && MISSING="$MISSING --provider-type"
[ -z "$EM_TARGET_MODEL" ] && MISSING="$MISSING --target-model"
if [ -n "$MISSING" ]; then
    print_error "Missing required input:$MISSING (pass flags, use --provider <preset>, or run on a TTY for prompts)"
    exit 1
fi

em_normalize_endpoint "$EM_ENDPOINT_IN" || exit 1
em_validate_freetext "$EM_PROVIDER_TYPE" "provider type" || exit 1
em_validate_freetext "$EM_TARGET_MODEL" "target model" || exit 1

# Model name
if [ -z "$MODEL_NAME_DEFAULT" ]; then
    MODEL_NAME_DEFAULT=$(printf '%s' "$EM_TARGET_MODEL" | tr '[:upper:]' '[:lower:]' | tr '/_:' '---' | sed 's/^-*//; s/-*$//')
fi
ask MODEL_NAME_DEFAULT "MaaS model name" "$MODEL_NAME_DEFAULT"
EM_MODEL_NAME="$MODEL_NAME_DEFAULT"
EM_CLIENT_MODEL_NAME="${F_CLIENT_MODEL_NAME:-${EM_P_CLIENT_MODEL_NAME:-$EM_MODEL_NAME}}"
if [ -n "$F_NAME" ] && [ -z "$F_CLIENT_MODEL_NAME" ]; then
    # An explicit --name overrides the preset's name; keep the preset client id only when the name matches the preset.
    [ "$F_NAME" != "$EM_P_MODEL_NAME" ] && EM_CLIENT_MODEL_NAME="$F_NAME"
fi
em_validate_dns1123_subdomain "$EM_MODEL_NAME" "model name" || exit 1
em_validate_freetext "$EM_CLIENT_MODEL_NAME" "client model name" || exit 1

# Provider name
if [ -n "$F_PROVIDER_NAME" ]; then
    EM_PROVIDER_NAME="$F_PROVIDER_NAME"
elif [ -n "$EM_P_PROVIDER_NAME" ] && [ -z "$F_ENDPOINT" ]; then
    EM_PROVIDER_NAME="$EM_P_PROVIDER_NAME"
elif [ -n "$EM_P_PROVIDER_NAME" ]; then
    EM_PROVIDER_NAME="$EM_P_PROVIDER_NAME"
else
    EM_PROVIDER_NAME=$(printf '%s' "$EM_ENDPOINT" | tr '.' '-')
fi
em_validate_dns1123_label "$EM_PROVIDER_NAME" "provider name" || exit 1
em_validate_dns1123_label "$EM_NAMESPACE" "namespace" || exit 1
em_validate_dns1123_label "$EM_MAAS_NAMESPACE" "MaaS namespace" || exit 1

# Auth + secret
EM_AUTH_TYPE="${F_AUTH_TYPE:-apikey}"
SECRET_GIVEN=false
[ -n "$F_SECRET_NAME" ] && SECRET_GIVEN=true
if [ -n "$F_SECRET_NAME" ]; then
    EM_SECRET_NAME="$F_SECRET_NAME"
elif [ -n "$F_PROVIDER_NAME" ] || [ -z "$EM_P_SECRET_NAME" ]; then
    EM_SECRET_NAME="${EM_PROVIDER_NAME}-api-key"
else
    EM_SECRET_NAME="$EM_P_SECRET_NAME"
fi
em_validate_dns1123_label "$EM_SECRET_NAME" "secret name" || exit 1
if [ "$LOGGED_IN" = true ]; then
    EM_AUTH_ENUM=$(em_discover_enum "$AUTH_ENUM_CRD" "$AUTH_ENUM_JP")
else
    EM_AUTH_ENUM=""
fi
em_validate_auth_type "$EM_AUTH_TYPE" "$SECRET_GIVEN" || exit 1

# Format / path / weight
if [ -n "$F_API_FORMAT" ]; then
    EM_API_FORMAT="$F_API_FORMAT"
elif [ -n "$F_API_PATH" ]; then
    EM_API_FORMAT=$(em_infer_api_format_from_path "$F_API_PATH")
elif [ -n "$EM_P_API_FORMAT" ]; then
    EM_API_FORMAT="$EM_P_API_FORMAT"
else
    EM_API_FORMAT="openai-chat"
fi
if [ -n "$F_API_PATH" ]; then
    EM_API_PATH="$F_API_PATH"
elif [ -n "$EM_P_API_PATH" ] && [ "$EM_API_FORMAT" = "$EM_P_API_FORMAT" ]; then
    EM_API_PATH="$EM_P_API_PATH"
else
    EM_API_PATH=$(em_default_path_for_format "$EM_API_FORMAT")
fi
EM_WEIGHT="${F_WEIGHT:-100}"
EM_PRIORITY="${F_PRIORITY:-10}"
em_validate_api_format "$EM_API_FORMAT" || exit 1
em_validate_path "$EM_API_PATH" || exit 1
em_validate_weight "$EM_WEIGHT" || exit 1
if ! printf '%s' "$EM_PRIORITY" | grep -Eq '^[0-9]{1,9}$'; then
    print_error "Invalid priority '$EM_PRIORITY': must be a non-negative integer"
    exit 1
fi
EM_LEGACY_PROVIDER="${EM_P_LEGACY_PROVIDER:-$EM_PROVIDER_TYPE}"
[ "$EM_LEGACY_PROVIDER" = "-" ] && EM_LEGACY_PROVIDER="$EM_PROVIDER_TYPE"

built_in=false
for b in $EM_BUILTIN_PROVIDERS; do [ "$b" = "$EM_PROVIDER_TYPE" ] && built_in=true; done
if [ "$built_in" != true ]; then
    em_warn "provider type '$EM_PROVIDER_TYPE' is not a built-in ($EM_BUILTIN_PROVIDERS); requests fall back to 'Authorization: Bearer <key>'"
fi

# Governance
EM_SUBSCRIPTION_NAME="${F_SUBSCRIPTION_NAME:-${EM_MODEL_NAME}-free}"
EM_AUTH_POLICY_NAME="${F_AUTH_POLICY_NAME:-${EM_MODEL_NAME}-access}"
em_validate_dns1123_subdomain "$EM_SUBSCRIPTION_NAME" "subscription name" || exit 1
em_validate_dns1123_subdomain "$EM_AUTH_POLICY_NAME" "auth policy name" || exit 1

EM_TOKEN_LIMITS=(); EM_OWNER_GROUPS=(); EM_OWNER_USERS=(); EM_AUTH_GROUPS=(); EM_AUTH_USERS=()
if [ "${#TOKEN_LIMITS_IN[@]}" -eq 0 ]; then TOKEN_LIMITS_IN=("10000/1h"); fi
for x in "${TOKEN_LIMITS_IN[@]}"; do em_validate_limit "$x" || exit 1; EM_TOKEN_LIMITS+=("$x"); done
if [ "${#OWNER_GROUPS_IN[@]}" -eq 0 ] && [ "${#OWNER_USERS_IN[@]}" -eq 0 ]; then
    OWNER_GROUPS_IN=("system:authenticated")
fi
if [ "${#AUTH_GROUPS_IN[@]}" -eq 0 ] && [ "${#AUTH_USERS_IN[@]}" -eq 0 ]; then
    AUTH_GROUPS_IN=("${OWNER_GROUPS_IN[@]}")
    AUTH_USERS_IN=("${OWNER_USERS_IN[@]}")
fi
for x in "${OWNER_GROUPS_IN[@]}"; do em_validate_freetext "$x" "group" || exit 1; EM_OWNER_GROUPS+=("$x"); done
for x in "${OWNER_USERS_IN[@]}"; do em_validate_freetext "$x" "user" || exit 1; EM_OWNER_USERS+=("$x"); done
for x in "${AUTH_GROUPS_IN[@]}"; do em_validate_freetext "$x" "auth group" || exit 1; EM_AUTH_GROUPS+=("$x"); done
for x in "${AUTH_USERS_IN[@]}"; do em_validate_freetext "$x" "auth user" || exit 1; EM_AUTH_USERS+=("$x"); done
EM_SKIP_GOVERNANCE="$SKIP_GOVERNANCE"

# Version gates (3.4 legacy path)
if [ "$IS_35" != true ] && [ "$FORCE" != true ]; then
    if [ "$PRESET" = "gemini" ]; then
        print_error "Gemini is broken on RHOAI 3.4 (RHOAIENG-68592): the BBR provider hardcodes /v1/chat/completions"
        print_error "but Gemini requires /v1beta/openai/chat/completions. Upgrade to RHOAI 3.5+, or pass --force (will fail with HTTP 404)."
        exit 1
    fi
    if [ "$EM_P_MIN_RHOAI" = "3.5" ]; then
        print_error "Preset '$PRESET' needs RHOAI 3.5+ (detected 3.4). Pass --force to render anyway."
        exit 1
    fi
    if [ "$EM_API_FORMAT" != "openai-chat" ] || [ "$EM_API_PATH" != "/v1/chat/completions" ] || [ "$EM_AUTH_TYPE" != "apikey" ]; then
        print_error "RHOAI 3.4 supports only apiFormat openai-chat, path /v1/chat/completions and auth type apikey. Pass --force to render anyway."
        exit 1
    fi
fi

# RHOAI 3.6.0 only (RHAI-153741, fix expected in 3.6.1): ExternalProvider oauth2 / sigv4 auth
# (Vertex AI, native Bedrock SigV4) does not work. Block unless --force when the version is
# exactly 3.6.0; warn when 3.6 is known only as X.Y (patch level unknown). 3.6.1+ and 3.5 pass.
if is_rhoai_36_or_higher 2>/dev/null && { [ "$EM_AUTH_TYPE" = "oauth2" ] || [ "$EM_AUTH_TYPE" = "sigv4" ]; }; then
    if [ "$EM_VERSION_PRECISE" = true ] && [ "$RHOAI_VERSION" = "3.6.0" ]; then
        if [ "$FORCE" != true ]; then
            print_error "auth type '$EM_AUTH_TYPE' (Bedrock SigV4 / Vertex AI OAuth2) does not work on RHOAI 3.6.0 (RHAI-153741, fix expected in 3.6.1)."
            print_error "Use an API-key provider (e.g. the bedrock preset with a Bedrock API key) or pass --force to render anyway."
            exit 1
        fi
        print_warning "--force: rendering auth type '$EM_AUTH_TYPE' on RHOAI 3.6.0 (RHAI-153741); expect the provider to fail."
    elif [ "$RHOAI_VERSION" = "3.6.0" ] || [ "$EM_VERSION_PRECISE" != true ]; then
        print_warning "auth type '$EM_AUTH_TYPE' is broken on RHOAI 3.6.0 (RHAI-153741, fix expected in 3.6.1); patch level not determined, verify your version."
    fi
fi

print_info "External models are Technology Preview in RHOAI 3.4 and 3.5; on 3.6 they are served via ExternalProvider/ExternalModel."
if [ -n "$EM_P_NOTE" ]; then print_warning "Preset '$PRESET': $EM_P_NOTE"; fi

NS_MANIFEST="$EM_MANIFEST_ROOT/namespace.yaml"
EM_RENDER_NAMESPACE=false
if [ "$EM_NAMESPACE" != "external-models" ]; then EM_RENDER_NAMESPACE=true; fi

################################################################################
# Dry-run
################################################################################
if [ "$DRY_RUN" = true ]; then
    if [ -n "$F_OUTPUT_DIR" ]; then
        em_render_all "$F_OUTPUT_DIR" || exit 1
        print_success "Rendered to $F_OUTPUT_DIR (apply with: oc apply -k $F_OUTPUT_DIR)"
    else
        em_render_all - || exit 1
    fi
    _dry_notes() {
        echo "# The credential Secret is never rendered. Create it separately:"
        echo "#   oc create secret generic $EM_SECRET_NAME -n $EM_NAMESPACE --from-file=api-key=<file containing the key>"
        echo "#   oc label secret $EM_SECRET_NAME -n $EM_NAMESPACE $MANAGED_LABEL --overwrite"
        if [ "$EM_NAMESPACE" = "external-models" ]; then
            echo "# Namespace external-models: apply lib/manifests/maas/external-models/namespace.yaml first if it does not exist."
        fi
    }
    if [ -n "$F_OUTPUT_DIR" ]; then _dry_notes >&2; else _dry_notes; fi
    exit 0
fi

################################################################################
# Apply
################################################################################
if [ "$LOGGED_IN" != true ]; then
    print_error "Not logged in to OpenShift. Run: oc login <cluster-url>"
    exit 1
fi

# Resolve the API key (apikey auth only). Flags first, then env, then preset env, then prompt.
API_KEY=""
if [ "$EM_AUTH_TYPE" = "apikey" ]; then
    if [ -n "$F_API_KEY_FILE" ]; then
        if [ ! -r "$F_API_KEY_FILE" ]; then print_error "Cannot read --api-key-file '$F_API_KEY_FILE'"; exit 1; fi
        API_KEY=$(tr -d '\r\n' < "$F_API_KEY_FILE")
    elif [ -n "$F_API_KEY" ]; then
        print_warning "--api-key is deprecated: the key is visible in the process list and shell history. Use --api-key-file or EXTERNAL_MODEL_API_KEY."
        API_KEY="$F_API_KEY"
    elif [ -n "${EXTERNAL_MODEL_API_KEY:-}" ]; then
        API_KEY="$EXTERNAL_MODEL_API_KEY"
    elif [ -n "$EM_P_API_KEY_ENV" ] && [ -n "${!EM_P_API_KEY_ENV:-}" ]; then
        API_KEY="${!EM_P_API_KEY_ENV}"
    fi
fi

SECRET_EXISTS=false
if oc get secret "$EM_SECRET_NAME" -n "$EM_NAMESPACE" -o name >/dev/null 2>&1; then SECRET_EXISTS=true; fi

if [ "$EM_AUTH_TYPE" = "apikey" ] && [ -z "$API_KEY" ] && [ "$SECRET_EXISTS" != true ]; then
    if [ "$INTERACTIVE" = true ]; then
        read -r -s -p "API key for '$EM_SECRET_NAME' (input hidden): " API_KEY
        echo ""
    fi
    if [ -z "$API_KEY" ]; then
        print_error "No API key provided and secret '$EM_SECRET_NAME' does not exist in '$EM_NAMESPACE'. Use --api-key-file, EXTERNAL_MODEL_API_KEY${EM_P_API_KEY_ENV:+, $EM_P_API_KEY_ENV}, or run on a TTY."
        exit 1
    fi
fi
if [ "$EM_AUTH_TYPE" != "apikey" ] && [ "$SECRET_EXISTS" != true ]; then
    print_error "auth type '$EM_AUTH_TYPE' is bring-your-own-secret: secret '$EM_SECRET_NAME' not found in '$EM_NAMESPACE'"
    exit 1
fi

# Shared-provider safety checks (3.5)
if [ "$IS_35" = true ] && [ "$FORCE" != true ]; then
    OTHER_USERS=$(em_provider_in_use "$EM_NAMESPACE" "$EM_PROVIDER_NAME" "$EM_MODEL_NAME" | tr '\n' ' ')
    if [ -n "$OTHER_USERS" ]; then
        EXISTING=$(oc get externalproviders.inference.opendatahub.io "$EM_PROVIDER_NAME" -n "$EM_NAMESPACE" -o jsonpath='{.spec.endpoint} {.spec.provider}' 2>/dev/null || true)
        if [ -n "$EXISTING" ] && [ "$EXISTING" != "$EM_ENDPOINT $EM_PROVIDER_TYPE" ]; then
            print_error "ExternalProvider '$EM_PROVIDER_NAME' is used by: ${OTHER_USERS}and has a different endpoint/type ('$EXISTING'). Use a distinct --provider-name or pass --force."
            exit 1
        fi
        if [ -n "$API_KEY" ] && [ "$SECRET_EXISTS" = true ]; then
            print_error "Secret '$EM_SECRET_NAME' is shared with: ${OTHER_USERS}-- a new key would overwrite it. Use a distinct --provider-name/--secret-name or pass --force."
            exit 1
        fi
    fi
fi

echo ""
_say "${CYAN}Deploy external model: $EM_MODEL_NAME (provider $EM_PROVIDER_NAME @ $EM_ENDPOINT)${NC}"
echo ""

print_step "Ensuring namespace '$EM_NAMESPACE' exists..."
if [ "$EM_RENDER_NAMESPACE" = true ]; then
    if oc get namespace "$EM_NAMESPACE" >/dev/null 2>&1; then
        print_warning "Namespace '$EM_NAMESPACE' already exists; adding maas.opendatahub.io/gateway-access and opendatahub.io/dashboard labels"
    fi
    em_render "$EM_GENERIC_DIR/namespace.yaml.tmpl" '${EM_NAMESPACE}' | oc apply -f -
else
    oc apply -f "$NS_MANIFEST"
fi
print_success "Namespace ready"

# A provider (and its secret) is shared by every model on it, so the secret carries only the provider
# label. CREATED_LABEL marks secrets this script created: --delete and cleanup-maas.sh remove only
# those, never a pre-existing secret that was merely reused (--secret-name, sigv4/oauth2/simple).
TOOLKIT_LABELS=(app.kubernetes.io/managed-by=rhoai-toolkit "rhoai-toolkit.io/external-provider=$EM_PROVIDER_NAME")
SECRET_LABELS=("${TOOLKIT_LABELS[@]}")
if [ "$EM_AUTH_TYPE" = "apikey" ] && [ -n "$API_KEY" ]; then
    SECRET_LABELS+=("$CREATED_LABEL")
    print_step "Creating credential secret '$EM_SECRET_NAME' (imperative -- not committed to manifests)..."
    OLD_UMASK=$(umask); umask 077
    KEY_TMP=$(mktemp)
    umask "$OLD_UMASK"
    trap 'rm -f "$KEY_TMP"' EXIT
    printf '%s' "$API_KEY" > "$KEY_TMP"
    oc create secret generic "$EM_SECRET_NAME" --from-file=api-key="$KEY_TMP" -n "$EM_NAMESPACE" --dry-run=client -o yaml | oc apply -f -
    rm -f "$KEY_TMP"
    API_KEY=""
else
    print_step "Re-using existing secret '$EM_SECRET_NAME'..."
fi
oc label secret "$EM_SECRET_NAME" -n "$EM_NAMESPACE" "$MANAGED_LABEL" "${SECRET_LABELS[@]}" --overwrite
print_success "Secret labeled ($MANAGED_LABEL)"

print_step "Applying ExternalProvider/ExternalModel and MaaS governance..."
EM_RENDER_NAMESPACE=false
RENDERED=$(em_render_all -) || exit 1
printf '%s\n' "$RENDERED" | oc apply -f -
print_success "Manifests applied"

echo ""
print_step "Waiting for MaaSModelRef to reach Ready (timeout ${TIMEOUT}s)..."
elapsed=0; step=5
if [ "$TIMEOUT" -lt 5 ]; then step=1; fi
phase=""
while [ "$elapsed" -lt "$TIMEOUT" ]; do
    phase=$(oc get maasmodelref "$EM_MODEL_NAME" -n "$EM_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [ "$phase" = "Ready" ]; then break; fi
    sleep "$step"
    elapsed=$((elapsed + step))
done
if [ "$phase" = "Ready" ]; then
    print_success "MaaSModelRef '$EM_MODEL_NAME' is Ready"
else
    print_warning "MaaSModelRef not Ready yet -- check: oc get maasmodelref $EM_MODEL_NAME -n $EM_NAMESPACE"
fi
if [ "$IS_35" = true ]; then
    print_info "ExternalProvider status: $(oc get externalproviders.inference.opendatahub.io "$EM_PROVIDER_NAME" -n "$EM_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    print_info "ExternalModel status:    $(oc get externalmodels.inference.opendatahub.io "$EM_MODEL_NAME" -n "$EM_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
fi
print_warning "Ready does not prove credential injection (wrong secret label still shows Ready) -- run the inference test below."

CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)
echo ""
print_info "Test inference:"
echo "  MAAS_GW=\"https://maas.${CLUSTER_DOMAIN}\""
echo "  API_KEY=\$(curl -sk -X POST \"\${MAAS_GW}/maas-api/v1/api-keys\" \\"
echo "    -H \"Authorization: Bearer \$(oc whoami -t)\" \\"
echo "    -d '{\"name\":\"test\",\"subscription\":\"${EM_SUBSCRIPTION_NAME}\",\"expiresIn\":\"1h\"}' | jq -r '.key')"
if [ "$IS_35" = true ]; then
    case "$EM_API_FORMAT" in
        messages)
            echo "  curl -sk \"\${MAAS_GW}/v1/messages\" -H \"x-api-key: \$API_KEY\" -H 'Content-Type: application/json' -H 'anthropic-version: 2023-06-01' \\"
            echo "    -d '{\"model\":\"${EM_CLIENT_MODEL_NAME}\",\"max_tokens\":64,\"messages\":[{\"role\":\"user\",\"content\":\"Say hello\"}]}'" ;;
        openai-responses)
            echo "  curl -sk \"\${MAAS_GW}/v1/responses\" -H \"Authorization: Bearer \$API_KEY\" -H 'Content-Type: application/json' \\"
            echo "    -d '{\"model\":\"${EM_CLIENT_MODEL_NAME}\",\"input\":\"Say hello\"}'" ;;
        *)
            echo "  curl -sk \"\${MAAS_GW}/v1/chat/completions\" -H \"Authorization: Bearer \$API_KEY\" -H 'Content-Type: application/json' \\"
            echo "    -d '{\"model\":\"${EM_CLIENT_MODEL_NAME}\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hello\"}]}'" ;;
    esac
else
    echo "  curl -sk \"\${MAAS_GW}/${EM_NAMESPACE}/${EM_MODEL_NAME}/v1/chat/completions\" -H \"Authorization: Bearer \$API_KEY\" -H 'Content-Type: application/json' \\"
    echo "    -d '{\"model\":\"${EM_TARGET_MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hello\"}]}'"
    print_info "(3.4 per-model path not re-verified by this script)"
fi

if is_rhoai_36_or_higher 2>/dev/null; then
    echo ""
    print_info "RHOAI 3.6: the dashboard externalModels flag is frozen (RHAI-151180); the toolkit does not set it. Manage external models via CLI/API."
elif [ "$IS_35" = true ]; then
    DASH=$(oc get odhdashboardconfig -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.dashboardConfig.externalModels}{"\n"}{end}' 2>/dev/null || true)
    echo "$DASH" | while read -r dns dname dval; do
        if [ -n "$dname" ] && [ "$dval" = "false" ]; then
            echo ""
            print_info "Dashboard external models flag is false (Technology Preview in 3.5, removed in 3.6). To show them in the UI:"
            echo "  oc patch odhdashboardconfig $dname -n $dns --type merge -p '{\"spec\":{\"dashboardConfig\":{\"externalModels\":true}}}'"
        fi
    done
fi
