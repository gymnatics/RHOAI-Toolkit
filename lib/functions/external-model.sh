#!/bin/bash
################################################################################
# external-model.sh -- helpers for scripts/deploy-external-model.sh
#
# Validation, preset loading, and template rendering for MaaS external models
# (ExternalProvider / ExternalModel / MaaSModelRef / MaaSSubscription /
# MaaSAuthPolicy). YAML lives in lib/manifests/maas/external-models/generic/;
# this file only validates input and substitutes variables with envsubst
# (explicit variable lists, never a blanket envsubst).
#
# Validation functions return non-zero and print to stderr on failure.
# Bash 3.2 compatible (macOS).
################################################################################

# Use a local variable to avoid overwriting caller's SCRIPT_DIR
_EM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$_EM_LIB_DIR/lib/utils/os-compat.sh" 2>/dev/null || true

EM_MANIFEST_ROOT="$_EM_LIB_DIR/lib/manifests/maas/external-models"
EM_GENERIC_DIR="$EM_MANIFEST_ROOT/generic"
EM_PRESET_DIR="$EM_MANIFEST_ROOT/presets"

# Documented defaults (live CRD values are preferred when discoverable).
EM_API_FORMATS_ACCEPTED="openai-chat messages openai-responses vertex-messages"
EM_API_FORMATS_CRD_LISTED="openai-chat messages"
EM_AUTH_TYPES_DEFAULT="apikey simple sigv4 oauth2"
EM_BUILTIN_PROVIDERS="openai anthropic azure vertex bedrock"

em_err()  { echo "ERROR: $*" >&2; }
em_warn() { echo "WARNING: $*" >&2; }

################################################################################
# Validation
################################################################################

# DNS-1123 label: provider name, secret name (no dots), namespace.
em_validate_dns1123_label() {
    local v="$1" what="${2:-name}"
    if [ -z "$v" ] || [ "${#v}" -gt 63 ] || ! printf '%s' "$v" | grep -Eq '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'; then
        em_err "Invalid $what '$v': must be a DNS-1123 label (lowercase alphanumerics and '-', start/end alphanumeric, max 63 chars)"
        return 1
    fi
}

# DNS-1123 subdomain (dots allowed, e.g. gemini-2.5-flash). Limited to 63
# because the name is also used as a label value.
em_validate_dns1123_subdomain() {
    local v="$1" what="${2:-name}"
    if [ -z "$v" ] || [ "${#v}" -gt 63 ] || ! printf '%s' "$v" | grep -Eq '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$' || printf '%s' "$v" | grep -Eq '\.\.|\.-|-\.'; then
        em_err "Invalid $what '$v': must be a DNS-1123 subdomain (lowercase alphanumerics, '-' or '.', start/end alphanumeric, max 63 chars)"
        return 1
    fi
}

# Normalize a user-supplied endpoint into the bare FQDN the CRD accepts.
# Sets EM_ENDPOINT. The CRD takes no scheme, path, or port (RHOAI 3.5.4).
em_normalize_endpoint() {
    local raw="$1" ep stripped_path=""
    ep="$raw"
    ep="${ep#*://}"
    case "$ep" in
        */*) stripped_path="/${ep#*/}"; ep="${ep%%/*}" ;;
    esac
    ep="${ep%%\?*}"
    ep="${ep%%#*}"
    case "$ep" in
        *:*)
            local port="${ep##*:}"
            if [ "$port" != "443" ]; then
                em_err "Endpoint '$raw' uses port ':$port'. Non-443 ports and plaintext endpoints are not supported: the RHOAI 3.5 ExternalProvider CRD has no port/TLS field"
                return 1
            fi
            ep="${ep%:*}"
            ;;
    esac
    ep=$(printf '%s' "$ep" | tr '[:upper:]' '[:lower:]')
    if [ -z "$ep" ] || [ "${#ep}" -gt 253 ] || ! printf '%s' "$ep" | grep -Eq '^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$'; then
        em_err "Invalid endpoint '$raw': must be a fully-qualified host name (no scheme, path, or port)"
        return 1
    fi
    if [ -n "$stripped_path" ] && [ "$stripped_path" != "/" ]; then
        echo "Hint: stripped path '$stripped_path' from the endpoint; pass the API path with --path (e.g. --path ${stripped_path%/}/chat/completions)" >&2
    fi
    EM_ENDPOINT="$ep"
}

em_validate_path() {
    local v="$1"
    case "$v" in
        /*) ;;
        *) em_err "Invalid path '$v': must start with '/'"; return 1 ;;
    esac
    if printf '%s' "$v" | grep -Eq '[[:space:]"\\]' || printf '%s' "$v" | LC_ALL=C grep -q '[[:cntrl:]]'; then
        em_err "Invalid path '$v': no whitespace, quotes, backslashes or control characters"
        return 1
    fi
    case "$v" in
        *"{"*) em_warn "Path '$v' contains {key} placeholders; config maps are not supported by this generator yet -- the placeholder will not be filled" ;;
    esac
}

em_validate_weight() {
    local v="$1"
    if ! printf '%s' "$v" | grep -Eq '^[0-9]+$' || [ "${#v}" -gt 3 ] || [ "$v" -gt 100 ]; then
        em_err "Invalid weight '$v': must be an integer 0..100"
        return 1
    fi
    [ "$v" -eq 0 ] && em_warn "weight 0 disables this provider reference"
    return 0
}

# N/W with N in 1..1000000000 and W matching ^[1-9][0-9]{0,3}(s|m|h)$.
em_validate_limit() {
    local v="$1" n w
    case "$v" in
        */*) n="${v%%/*}"; w="${v#*/}" ;;
        *) em_err "Invalid token limit '$v': expected N/W (e.g. 10000/1h)"; return 1 ;;
    esac
    if ! printf '%s' "$n" | grep -Eq '^[1-9][0-9]{0,9}$' || [ "$n" -gt 1000000000 ]; then
        em_err "Invalid token limit '$v': N must be an integer 1..1000000000"
        return 1
    fi
    if ! printf '%s' "$w" | grep -Eq '^[1-9][0-9]{0,3}(s|m|h)$'; then
        em_err "Invalid token limit window '$w' in '$v': must match ^[1-9][0-9]{0,3}(s|m|h)\$ (e.g. 1h, 24h; '1d' is not accepted)"
        return 1
    fi
}

em_validate_api_format() {
    local v="$1" f ok=false
    for f in $EM_API_FORMATS_ACCEPTED; do [ "$f" = "$v" ] && ok=true; done
    if [ "$ok" != true ]; then
        em_err "Invalid apiFormat '$v': accepted values are: $EM_API_FORMATS_ACCEPTED"
        return 1
    fi
    local listed=false
    for f in $EM_API_FORMATS_CRD_LISTED; do [ "$f" = "$v" ] && listed=true; done
    [ "$listed" != true ] && em_warn "apiFormat '$v' is not listed by this cluster's CRD description ($EM_API_FORMATS_CRD_LISTED); it is documented by Red Hat but may be rejected"
    [ "$v" != "openai-chat" ] && em_warn "apiFormat '$v' is not metered by subscription token limits (only openai-chat usage.total_tokens is counted)"
    [ "$v" = "messages" ] && em_warn "any ExternalModel with apiFormat 'messages' enables x-api-key auth cluster-wide"
    return 0
}

# Usage: em_validate_auth_type <type> <secret_name_was_given: true|false>
em_validate_auth_type() {
    local v="$1" given="${2:-false}" t ok=false allowed
    allowed="${EM_AUTH_ENUM:-$EM_AUTH_TYPES_DEFAULT}"
    for t in $allowed; do [ "$t" = "$v" ] && ok=true; done
    if [ "$ok" != true ]; then
        em_err "Invalid auth type '$v': accepted values are: $allowed"
        return 1
    fi
    if [ "$v" != "apikey" ] && [ "$given" != true ]; then
        em_err "auth type '$v' is bring-your-own-secret: pass --secret-name <existing secret> (the secret layout for '$v' is not generated by this script)"
        return 1
    fi
}

# Reject characters that would break double-quoted YAML scalars.
em_validate_freetext() {
    local v="$1" what="${2:-value}"
    if [ -z "$v" ]; then
        em_err "Empty $what"
        return 1
    fi
    if printf '%s' "$v" | grep -q '["\\]' || printf '%s' "$v" | LC_ALL=C grep -q '[[:cntrl:]]' || [ "$(printf '%s' "$v" | wc -l | tr -d ' ')" -gt 0 ]; then
        em_err "Invalid $what '$v': must not contain double quotes, backslashes, newlines or control characters"
        return 1
    fi
}

em_default_path_for_format() {
    case "$1" in
        messages) echo "/v1/messages" ;;
        openai-responses) echo "/v1/responses" ;;
        *) echo "/v1/chat/completions" ;;
    esac
}

em_infer_api_format_from_path() {
    case "$1" in
        */messages) echo "messages" ;;
        */responses) echo "openai-responses" ;;
        *) echo "openai-chat" ;;
    esac
}

################################################################################
# Presets and discovery
################################################################################

# Load presets/<name>.conf into EM_P_<KEY> variables (allow-list; never sourced).
em_load_preset() {
    local name="$1" file k v
    file="$EM_PRESET_DIR/$name.conf"
    if [ ! -f "$file" ]; then
        em_err "Unknown preset '$name' (see --list-providers)"
        return 1
    fi
    while IFS='=' read -r k v || [ -n "$k" ]; do
        case "$k" in
            ''|'#'*) continue ;;
            PROVIDER_NAME|PROVIDER_TYPE|LEGACY_PROVIDER|ENDPOINT|API_FORMAT|API_PATH|TARGET_MODEL|MODEL_NAME|CLIENT_MODEL_NAME|SECRET_NAME|API_KEY_ENV|MIN_RHOAI|NOTE)
                v="${v%\"}"; v="${v#\"}"
                printf -v "EM_P_$k" '%s' "$v"
                ;;
        esac
    done < "$file"
}

# Echo the enum (space separated) at a CRD jsonpath, or nothing when not
# logged in / not found. Usage: em_discover_enum <crd> <jsonpath>
em_discover_enum() {
    local crd="$1" jp="$2" out
    command -v oc >/dev/null 2>&1 || return 0
    oc whoami --request-timeout=5s >/dev/null 2>&1 || return 0
    out=$(oc get crd "$crd" --request-timeout=5s -o jsonpath="$jp" 2>/dev/null) || return 0
    printf '%s' "$out" | tr -d '[]"' | tr ',' ' '
}

################################################################################
# Rendering
################################################################################

# Render one template with an explicit variable list (e.g. '${A} ${B}').
# Fails if a listed variable is unset or if any ${EM_ placeholder survives.
em_render() {
    local tmpl="$1" varlist="$2" v out
    for v in $(printf '%s' "$varlist" | tr -d '${}'); do
        if [ -z "${!v+x}" ]; then
            em_err "em_render: variable $v is not set (template $(basename "$tmpl"))"
            return 1
        fi
    done
    out=$(
        for v in $(printf '%s' "$varlist" | tr -d '${}'); do export "$v"; done
        envsubst "$varlist" < "$tmpl"
    ) || return 1
    if printf '%s' "$out" | grep -q '\${EM_'; then
        em_err "em_render: unrendered placeholder left in $(basename "$tmpl")"
        return 1
    fi
    printf '%s\n' "$out"
}

# Join rendered fragments. Usage: em_render_list_block <fragment> <empty_pad> items...
# Items for token-rate-limit are N/W; all others are plain subjects.
em_render_list_block() {
    local frag="$1" pad="$2" item out="" piece
    shift 2
    if [ "$#" -eq 0 ]; then
        printf '%s[]' "$pad"
        return 0
    fi
    for item in "$@"; do
        case "$frag" in
            *token-rate-limit*)
                EM_LIMIT="${item%%/*}"
                EM_WINDOW="${item#*/}"
                piece=$(em_render "$EM_GENERIC_DIR/fragments/$frag" '${EM_LIMIT} ${EM_WINDOW}') || return 1
                ;;
            *)
                EM_SUBJECT="$item"
                piece=$(em_render "$EM_GENERIC_DIR/fragments/$frag" '${EM_SUBJECT}') || return 1
                ;;
        esac
        if [ -z "$out" ]; then out="$piece"; else out="$out
$piece"; fi
    done
    printf '%s' "$out"
}

# Render every object for the current EM_* settings.
# Usage: em_render_all <outdir|->
# Expects EM_IS_35 (true|false), EM_RENDER_NAMESPACE (true|false),
# EM_SKIP_GOVERNANCE (true|false), the scalar EM_* variables, and arrays
# EM_TOKEN_LIMITS EM_OWNER_GROUPS EM_OWNER_USERS EM_AUTH_GROUPS EM_AUTH_USERS.
em_render_all() {
    local out="$1" doc name files=""
    local g="$EM_GENERIC_DIR"

    EM_TOKEN_LIMITS_BLOCK=$(em_render_list_block token-rate-limit.yaml.tmpl "        " "${EM_TOKEN_LIMITS[@]}") || return 1
    EM_OWNER_GROUPS_BLOCK=$(em_render_list_block subject-group.yaml.tmpl "      " "${EM_OWNER_GROUPS[@]}") || return 1
    EM_OWNER_USERS_BLOCK=$(em_render_list_block subject-user.yaml.tmpl "      " "${EM_OWNER_USERS[@]}") || return 1
    EM_AUTH_GROUPS_BLOCK=$(em_render_list_block subject-group.yaml.tmpl "      " "${EM_AUTH_GROUPS[@]}") || return 1
    EM_AUTH_USERS_BLOCK=$(em_render_list_block subject-user.yaml.tmpl "      " "${EM_AUTH_USERS[@]}") || return 1

    [ "$out" != "-" ] && mkdir -p "$out"

    _em_emit() { # name tmpl varlist
        local doc
        doc=$(em_render "$g/$2" "$3") || return 1
        if [ "$out" = "-" ]; then
            printf '%s\n' "$doc"
        else
            printf '%s\n' "$doc" > "$out/$1"
            files="$files $1"
        fi
    }

    if [ "$EM_RENDER_NAMESPACE" = true ]; then
        _em_emit namespace.yaml namespace.yaml.tmpl '${EM_NAMESPACE}' || return 1
    fi
    if [ "$EM_IS_35" = true ]; then
        _em_emit external-provider.yaml external-provider.yaml.tmpl \
            '${EM_PROVIDER_NAME} ${EM_NAMESPACE} ${EM_PROVIDER_TYPE} ${EM_ENDPOINT} ${EM_AUTH_TYPE} ${EM_SECRET_NAME}' || return 1
        _em_emit external-model.yaml external-model.yaml.tmpl \
            '${EM_MODEL_NAME} ${EM_NAMESPACE} ${EM_CLIENT_MODEL_NAME} ${EM_PROVIDER_NAME} ${EM_TARGET_MODEL} ${EM_API_FORMAT} ${EM_API_PATH} ${EM_WEIGHT}' || return 1
    else
        _em_emit external-model.yaml external-model-34.yaml.tmpl \
            '${EM_MODEL_NAME} ${EM_NAMESPACE} ${EM_LEGACY_PROVIDER} ${EM_TARGET_MODEL} ${EM_ENDPOINT} ${EM_SECRET_NAME}' || return 1
    fi
    _em_emit maas-model-ref.yaml maas-model-ref.yaml.tmpl '${EM_MODEL_NAME} ${EM_NAMESPACE}' || return 1
    if [ "$EM_SKIP_GOVERNANCE" != true ]; then
        _em_emit maas-subscription.yaml maas-subscription.yaml.tmpl \
            '${EM_SUBSCRIPTION_NAME} ${EM_MAAS_NAMESPACE} ${EM_MODEL_NAME} ${EM_NAMESPACE} ${EM_TOKEN_LIMITS_BLOCK} ${EM_OWNER_GROUPS_BLOCK} ${EM_OWNER_USERS_BLOCK} ${EM_PRIORITY}' || return 1
        _em_emit maas-auth-policy.yaml maas-auth-policy.yaml.tmpl \
            '${EM_AUTH_POLICY_NAME} ${EM_MAAS_NAMESPACE} ${EM_MODEL_NAME} ${EM_NAMESPACE} ${EM_AUTH_GROUPS_BLOCK} ${EM_AUTH_USERS_BLOCK}' || return 1
    fi

    if [ "$out" != "-" ]; then
        # shellcheck disable=SC2086 # $files is a space-separated list of plain file names
        EM_KUSTOMIZE_RESOURCES=$(em_render_list_block kustomize-resource.yaml.tmpl "  " $files) || return 1
        export EM_KUSTOMIZE_RESOURCES
        em_render "$EM_GENERIC_DIR/kustomization.yaml.tmpl" '${EM_KUSTOMIZE_RESOURCES}' > "$out/kustomization.yaml" || return 1
    fi
}

# Names of ExternalModels (inference.opendatahub.io) in <ns> referencing
# <provider>, excluding an optional <exclude_model>.
# Usage: em_provider_in_use <ns> <provider> [exclude_model]
em_provider_in_use() {
    local ns="$1" provider="$2" exclude="${3:-}"
    oc get externalmodels.inference.opendatahub.io -n "$ns" \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.externalProviderRefs[*].ref.name}{"\n"}{end}' 2>/dev/null \
        | awk -v p="$provider" -v x="$exclude" '{ if ($1 == x) next; for (i = 2; i <= NF; i++) if ($i == p) { print $1; break } }'
}
