#!/bin/bash
################################################################################
# External Demo Management (pinned, standalone demo repositories)
################################################################################
# Functions for fetching, validating and running demos that live in their own
# repositories. Demos are registered in lib/external-demos.conf with a release
# TAG and the COMMIT_SHA that tag must resolve to. See the demo repo contract
# in docs/guides/EXTERNAL-DEMOS.md (demo.yaml + top-level deploy.sh).
#
# Usage:
#   source lib/functions/external-demos.sh
#   ext_demo_parse_row my-demo          # sets EXT_DEMO_URL/TAG/SHA/DESC
#   ext_demo_fetch_pinned "$dir" "$EXT_DEMO_URL" "$EXT_DEMO_TAG" "$EXT_DEMO_SHA"
#   ext_demo_load_manifest "$dir" my-demo   # sets EXT_DEMO_JSON
#
# Needs: git, yq v4 (mikefarah), jq, envsubst. bash 3.2 compatible.
# Offline tests: tests/test-external-demos.sh
################################################################################

_EXTDEMO_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Source colors if not already loaded
if ! type print_step &>/dev/null; then
    source "$_EXTDEMO_LIB_DIR/lib/utils/colors.sh"
fi
source "$_EXTDEMO_LIB_DIR/lib/utils/os-compat.sh" 2>/dev/null || true
# Note: rhoai-version.sh resets RHOAI_VERSION* globals on source, so callers
# must set them (e.g. from --rhoai-version) after sourcing this file.
source "$_EXTDEMO_LIB_DIR/lib/utils/rhoai-version.sh" 2>/dev/null || true

EXTERNAL_DEMOS_CONF="${EXTERNAL_DEMOS_CONF:-$_EXTDEMO_LIB_DIR/lib/external-demos.conf}"
EXTERNAL_REPOS_LEGACY_CONF="${EXTERNAL_REPOS_LEGACY_CONF:-$_EXTDEMO_LIB_DIR/lib/external-repos.conf}"
EXT_DEMO_REGISTRATION_TEMPLATE="${EXT_DEMO_REGISTRATION_TEMPLATE:-$_EXTDEMO_LIB_DIR/lib/manifests/demo/external-demo-registration.yaml}"
EXT_DEMO_NAME_RE='^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$'

# Result globals
EXT_DEMO_URL=""; EXT_DEMO_TAG=""; EXT_DEMO_SHA=""; EXT_DEMO_DESC=""
EXT_DEMO_JSON=""
EXT_DEMO_RHOAI_MM=""
REC_TAG=""; REC_SHA=""; REC_NS=""

# --- registry ----------------------------------------------------------------

# Print data rows (comments and blanks removed)
ext_demo_rows() {
    [ -f "$EXTERNAL_DEMOS_CONF" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$EXTERNAL_DEMOS_CONF" 2>/dev/null || true
}

# ext_demo_has <name>: 0 if a row with that NAME exists
ext_demo_has() {
    ext_demo_rows | cut -d'|' -f1 | grep -qxF "$1"
}

# ext_demo_parse_row <name>: sets EXT_DEMO_URL/TAG/SHA/DESC; fails on a bad row
ext_demo_parse_row() {
    local name="$1" row count
    if ! printf '%s' "$name" | grep -Eq "$EXT_DEMO_NAME_RE"; then
        print_error "Invalid demo name '$name' (must match $EXT_DEMO_NAME_RE)"
        return 1
    fi
    count=$(ext_demo_rows | cut -d'|' -f1 | grep -cxF "$name" || true)
    if [ "${count:-0}" -eq 0 ]; then
        print_error "External demo '$name' not found in $EXTERNAL_DEMOS_CONF"
        return 1
    fi
    if [ "$count" -gt 1 ]; then
        print_error "Duplicate registry rows for '$name' in $EXTERNAL_DEMOS_CONF"
        return 1
    fi
    row=$(ext_demo_rows | grep "^${name}|" | head -1)
    EXT_DEMO_URL=$(printf '%s' "$row" | cut -d'|' -f2)
    EXT_DEMO_TAG=$(printf '%s' "$row" | cut -d'|' -f3)
    EXT_DEMO_SHA=$(printf '%s' "$row" | cut -d'|' -f4)
    EXT_DEMO_DESC=$(printf '%s' "$row" | cut -d'|' -f5-)
    if [ -z "$EXT_DEMO_URL" ]; then
        print_error "Registry row '$name': empty repository URL"
        return 1
    fi
    if [ -z "$EXT_DEMO_TAG" ]; then
        print_error "Registry row '$name': empty TAG (every demo must be pinned to a tag)"
        return 1
    fi
    if ! printf '%s' "$EXT_DEMO_SHA" | grep -Eq '^[0-9a-f]{40}$'; then
        print_error "Registry row '$name': COMMIT_SHA must be 40 lowercase hex characters"
        return 1
    fi
    return 0
}

# List registered demos. No network, no oc.
ext_demo_list() {
    local rows row n
    rows=$(ext_demo_rows)
    if [ -z "$rows" ]; then
        echo "No external demos registered (see $EXTERNAL_DEMOS_CONF)"
        return 0
    fi
    printf '%-28s %-10s %-10s %s\n' "NAME" "TAG" "SHA" "DESCRIPTION"
    printf '%s\n' "$rows" | while IFS= read -r row; do
        n=$(printf '%s' "$row" | cut -d'|' -f1)
        printf '%-28s %-10s %-10s %s\n' "$n" \
            "$(printf '%s' "$row" | cut -d'|' -f3)" \
            "$(printf '%s' "$row" | cut -d'|' -f4 | cut -c1-8)" \
            "$(printf '%s' "$row" | cut -d'|' -f5-)"
    done
    return 0
}

# --- git fetch ---------------------------------------------------------------

_ext_demo_git() {
    local dir="$1"; shift
    GIT_TERMINAL_PROMPT=0 git -c advice.detachedHead=false -C "$dir" "$@"
}

_ext_demo_init() {
    local dir="$1" url="$2"
    mkdir -p "$dir" || return 1
    GIT_TERMINAL_PROMPT=0 git init -q "$dir" >/dev/null 2>&1 || return 1
    _ext_demo_git "$dir" remote add origin "$url" || return 1
}

# ext_demo_fetch_pinned <dir> <url> <tag> <sha>: tag must resolve to sha
ext_demo_fetch_pinned() {
    local dir="$1" url="$2" tag="$3" sha="$4" resolved
    _ext_demo_init "$dir" "$url" || { print_error "git init failed for $url"; return 1; }
    if ! _ext_demo_git "$dir" fetch -q --depth 1 origin "refs/tags/${tag}:refs/tags/${tag}" 2>/dev/null; then
        print_error "Could not fetch tag '$tag' from $url (tag missing or repo unreachable)"
        return 1
    fi
    resolved=$(_ext_demo_git "$dir" rev-parse "refs/tags/${tag}^{commit}" 2>/dev/null)
    if [ "$resolved" != "$sha" ]; then
        print_error "SHA mismatch for tag '$tag': registry pins ${sha}, tag resolves to ${resolved:-<none>}"
        return 1
    fi
    _ext_demo_git "$dir" checkout -q --detach "$sha" || { print_error "checkout of $sha failed"; return 1; }
    return 0
}

# ext_demo_fetch_ref <dir> <url> <ref>: unpinned; sets EXT_DEMO_SHA
ext_demo_fetch_ref() {
    local dir="$1" url="$2" ref="$3"
    _ext_demo_init "$dir" "$url" || { print_error "git init failed for $url"; return 1; }
    if ! _ext_demo_git "$dir" fetch -q --depth 1 origin "$ref" 2>/dev/null; then
        print_error "Could not fetch ref '$ref' from $url"
        return 1
    fi
    EXT_DEMO_SHA=$(_ext_demo_git "$dir" rev-parse 'FETCH_HEAD^{commit}' 2>/dev/null)
    _ext_demo_git "$dir" checkout -q --detach FETCH_HEAD || return 1
    return 0
}

# ext_demo_fetch_sha <dir> <url> <sha>: fetch an exact commit (used by --cleanup)
ext_demo_fetch_sha() {
    local dir="$1" url="$2" sha="$3" got
    _ext_demo_init "$dir" "$url" || { print_error "git init failed for $url"; return 1; }
    if ! _ext_demo_git "$dir" fetch -q --depth 1 origin "$sha" 2>/dev/null; then
        print_error "Could not fetch commit $sha from $url"
        return 1
    fi
    got=$(_ext_demo_git "$dir" rev-parse 'FETCH_HEAD^{commit}' 2>/dev/null)
    if [ "$got" != "$sha" ]; then
        print_error "SHA mismatch fetching $sha (got ${got:-<none>})"
        return 1
    fi
    _ext_demo_git "$dir" checkout -q --detach "$sha" || return 1
    return 0
}

# --- demo.yaml ---------------------------------------------------------------

# _ext_demo_path_ok <dir> <relpath>: relative, no .. component, file exists
_ext_demo_path_ok() {
    local dir="$1" rel="$2"
    [ -n "$rel" ] || return 1
    case "$rel" in
        /*|..|../*|*/..|*/../*) return 1 ;;
    esac
    [ -f "$dir/$rel" ]
}

# ext_demo_load_manifest <dir> <expected-name>: validate demo.yaml, set EXT_DEMO_JSON
ext_demo_load_manifest() {
    local dir="$1" want="$2" yaml="$1/demo.yaml" json err ep script

    json="${dir}.demo.json"
    if [ ! -f "$yaml" ]; then
        print_error "demo.yaml not found in the demo repository"
        return 1
    fi
    if ! have_yq_v4; then
        print_error "yq v4 (mikefarah) is required to read demo.yaml"
        return 1
    fi
    if ! yq -o=json '.' "$yaml" > "$json" 2>/dev/null; then
        print_error "demo.yaml is not valid YAML"
        return 1
    fi
    EXT_DEMO_JSON="$json"

    if [ "$(jq -r '.schemaVersion | tostring' "$json")" != "1" ]; then
        print_error "demo.yaml: schemaVersion must be 1"
        return 1
    fi
    err=$(jq -r --arg re "$EXT_DEMO_NAME_RE" '
        if (.name | type) != "string" or (.name | test($re) | not) then "name missing or invalid" else empty end,
        if (.version | type) != "string" or (.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+([-+][0-9A-Za-z.-]+)?$") | not) then "version must be a semver string" else empty end,
        if (.rhoai.min | type) != "string" or (.rhoai.min | test("^[0-9]+\\.[0-9]+$") | not)
            then "rhoai.min must be a quoted string like \"3.6\" (unquoted YAML floats lose digits)" else empty end,
        if (.rhoai | has("max_tested")) and ((.rhoai.max_tested | type) != "string" or (.rhoai.max_tested | test("^[0-9]+\\.[0-9]+$") | not))
            then "rhoai.max_tested must be a quoted X.Y string" else empty end,
        if (.rhoai | has("tested")) and ((.rhoai.tested | type) != "array" or (.rhoai.tested | map(type == "string" and test("^[0-9]+\\.[0-9]+$")) | all | not))
            then "rhoai.tested must be a list of quoted X.Y strings" else empty end,
        if (.entrypoints.deploy | type) != "array" or (.entrypoints.deploy | length) == 0 or (.entrypoints.deploy | map(type == "string") | all | not)
            then "entrypoints.deploy must be a non-empty array of strings" else empty end
    ' "$json" 2>/dev/null | head -1)
    if [ -z "$err" ] && ! jq -e . "$json" >/dev/null 2>&1; then err="demo.yaml could not be parsed"; fi
    if [ -n "$err" ]; then
        print_error "demo.yaml: $err"
        return 1
    fi
    if [ "$(jq -r '.name' "$json")" != "$want" ]; then
        print_error "demo.yaml: name '$(jq -r '.name' "$json")' does not match registry name '$want'"
        return 1
    fi
    for ep in deploy verify cleanup; do
        script=$(jq -r --arg e "$ep" '.entrypoints[$e][0] // empty' "$json")
        [ -z "$script" ] && continue
        if ! _ext_demo_path_ok "$dir" "$script"; then
            print_error "demo.yaml: entrypoints.$ep[0] '$script' must be a relative path (no '..') to an existing file"
            return 1
        fi
    done
    return 0
}

# --- RHOAI version gate ------------------------------------------------------

# ext_demo_version_gate: compare the cluster (or --rhoai-version) RHOAI X.Y with
# demo.yaml rhoai.min / tested. Sets EXT_DEMO_RHOAI_MM. Env:
#   EXT_DEMO_ALLOW_UNKNOWN_VERSION=true  (dry-run) fall back to rhoai.min + WARN
ext_demo_version_gate() {
    local min cur_major cur_minor min_major min_minor tested max
    min=$(jq -r '.rhoai.min' "$EXT_DEMO_JSON")
    min_major="${min%%.*}"; min_minor="${min#*.}"

    case "$RHOAI_MAJOR_VERSION" in ""|*[!0-9]*) RHOAI_MAJOR_VERSION="" ;; esac
    case "$RHOAI_MINOR_VERSION" in ""|*[!0-9]*) RHOAI_MINOR_VERSION="" ;; esac
    if { [ -z "$RHOAI_MAJOR_VERSION" ] || [ "$RHOAI_MAJOR_VERSION" = "0" ]; } && \
       [ "$EXT_DEMO_ALLOW_UNKNOWN_VERSION" != true ]; then
        RHOAI_VERSION=""; RHOAI_MAJOR_VERSION=""; RHOAI_MINOR_VERSION=""
        detect_rhoai_version >/dev/null 2>&1 || true
        case "$RHOAI_MAJOR_VERSION" in ""|*[!0-9]*) RHOAI_MAJOR_VERSION="" ;; esac
        case "$RHOAI_MINOR_VERSION" in ""|*[!0-9]*) RHOAI_MINOR_VERSION="" ;; esac
    fi
    if [ -z "$RHOAI_MAJOR_VERSION" ] || [ "$RHOAI_MAJOR_VERSION" = "0" ]; then
        if [ "$EXT_DEMO_ALLOW_UNKNOWN_VERSION" = true ]; then
            print_warning "RHOAI version unknown (no --rhoai-version): gating against rhoai.min $min"
            EXT_DEMO_RHOAI_MM="$min"
            return 0
        fi
        print_error "Could not determine the RHOAI version. Pass --rhoai-version X.Y (for example 3.6)."
        return 1
    fi
    cur_major="$RHOAI_MAJOR_VERSION"; cur_minor="$RHOAI_MINOR_VERSION"
    EXT_DEMO_RHOAI_MM="${cur_major}.${cur_minor}"
    if [ "$cur_major" -lt "$min_major" ] || { [ "$cur_major" -eq "$min_major" ] && [ "$cur_minor" -lt "$min_minor" ]; }; then
        print_error "This demo requires RHOAI >= $min (cluster/flag is $EXT_DEMO_RHOAI_MM)"
        return 1
    fi
    tested=$(jq -r '(.rhoai.tested // []) | join(" ")' "$EXT_DEMO_JSON")
    max=$(jq -r '.rhoai.max_tested // empty' "$EXT_DEMO_JSON")
    if [ -n "$tested" ]; then
        case " $tested " in
            *" $EXT_DEMO_RHOAI_MM "*) ;;
            *) print_warning "RHOAI $EXT_DEMO_RHOAI_MM is not in rhoai.tested ($tested); continuing" ;;
        esac
    elif [ -n "$max" ]; then
        local mx_major="${max%%.*}" mx_minor="${max#*.}"
        if [ "$cur_major" -gt "$mx_major" ] || { [ "$cur_major" -eq "$mx_major" ] && [ "$cur_minor" -gt "$mx_minor" ]; }; then
            print_warning "RHOAI $EXT_DEMO_RHOAI_MM is newer than rhoai.max_tested $max; continuing"
        fi
    fi
    return 0
}

# --- prerequisites -----------------------------------------------------------

# Print what the demo declares (no oc). Used by --dry-run.
ext_demo_print_prereqs() {
    local ns="$1"
    print_info "Prerequisites declared by demo.yaml (not checked in --dry-run):"
    jq -r '(.prereqs.dsc_components // [])[] | "  DSC component: " + .' "$EXT_DEMO_JSON"
    jq -r '(.prereqs.operators // [])[] | "  operator: " + .' "$EXT_DEMO_JSON"
    jq -r 'if (.gpu.count // 0) > 0 then "  GPUs: " + (.gpu.count | tostring) else empty end' "$EXT_DEMO_JSON"
    jq -r --arg ns "$ns" '(.secrets_required // [])[] | "  required input: " + .name + " (env " + (.env // "-") + ", namespace " + $ns + ")"' "$EXT_DEMO_JSON"
}

# ext_demo_check_prereqs <namespace>: returns 1 if any FAIL
ext_demo_check_prereqs() {
    local ns="$1" fails=0 c st op gpus need sname senv csv_json dsc_json
    dsc_json=""

    for c in $(jq -r '(.prereqs.dsc_components // [])[]' "$EXT_DEMO_JSON"); do
        case "$c" in
            dashboard|modelregistry|feast|maas|trustyai|llamastack|trainingoperator)
                st=$(dsc_component_state "$c" 2>/dev/null)
                ;;
            *)
                [ -n "$dsc_json" ] || dsc_json=$(oc get datasciencecluster default-dsc -o json 2>/dev/null)
                st=$(printf '%s' "$dsc_json" | jq -r --arg n "$c" '.spec.components[$n].managementState // "unset"' 2>/dev/null)
                ;;
        esac
        if [ "$st" = "Managed" ]; then
            print_success "DSC component $c: Managed"
        else
            print_error "DSC component $c is '${st:-unset}' (must be Managed)"
            fails=$((fails + 1))
        fi
    done

    csv_json=""
    for op in $(jq -r '(.prereqs.operators // [])[]' "$EXT_DEMO_JSON"); do
        [ -n "$csv_json" ] || csv_json=$(oc get csv -A -o json 2>/dev/null || echo '{"items":[]}')
        if printf '%s' "$csv_json" | jq -e --arg p "$op" '[.items[]? | select(.metadata.name | startswith($p))] | length > 0' >/dev/null 2>&1; then
            print_success "Operator $op installed"
        else
            print_error "Operator '$op' not installed (no CSV with that name prefix)"
            fails=$((fails + 1))
        fi
    done

    need=$(jq -r '.gpu.count // 0' "$EXT_DEMO_JSON")
    if [ "$need" -gt 0 ] 2>/dev/null; then
        gpus=$(oc get nodes -o json 2>/dev/null | jq -r '[.items[]?.status.allocatable["nvidia.com/gpu"] // "0" | tonumber] | add // 0' 2>/dev/null)
        if [ "${gpus:-0}" -ge "$need" ] 2>/dev/null; then
            print_success "GPUs allocatable: ${gpus} (need $need)"
        else
            print_warning "Demo wants $need GPU(s); allocatable on cluster: ${gpus:-0}"
        fi
    fi

    local rows
    rows=$(jq -r '(.secrets_required // [])[] | .name + "\t" + (.env // "")' "$EXT_DEMO_JSON")
    if [ -n "$rows" ]; then
        while IFS="	" read -r sname senv; do
            [ -n "$sname" ] || continue
            if [ -n "$senv" ] && [ -n "$(printenv "$senv" 2>/dev/null)" ]; then
                print_success "Input $senv provided via environment"
            elif oc get secret "$sname" -n "$ns" >/dev/null 2>&1; then
                print_success "Secret $sname present in $ns"
            else
                print_error "Missing: secret '$sname' in $ns and env ${senv:-<none>} is not set"
                fails=$((fails + 1))
            fi
        done <<EOF2
$rows
EOF2
    fi

    [ "$fails" -eq 0 ]
}

# --- entrypoints -------------------------------------------------------------

# ext_demo_run_entrypoint <dir> <deploy|verify|cleanup> [extra args...]
# Env in: EXT_DEMO_NAMESPACE EXT_DEMO_REF EXT_DEMO_SHA EXT_DEMO_URL EXT_DEMO_DRY_RUN
# Returns the entrypoint's exit code.
ext_demo_run_entrypoint() {
    local dir="$1" which="$2" script a rc
    shift 2
    local args=()
    script=$(jq -r --arg e "$which" '.entrypoints[$e][0] // empty' "$EXT_DEMO_JSON")
    if [ -z "$script" ]; then
        print_error "demo.yaml has no entrypoints.$which"
        return 1
    fi
    if ! _ext_demo_path_ok "$dir" "$script"; then
        print_error "entrypoints.$which[0] '$script' is not a valid relative path"
        return 1
    fi
    # Skip the single empty line the heredoc yields when there are no extra args.
    while IFS= read -r a; do
        [ -n "$a" ] && args+=("$a")
    done <<EOF
$(jq -r --arg e "$which" '.entrypoints[$e][1:][]?' "$EXT_DEMO_JSON")
EOF
    [ $# -gt 0 ] && args+=("$@")

    export DEMO_NAMESPACE="$EXT_DEMO_NAMESPACE"
    export RHOAI_VERSION RHOAI_MM="$EXT_DEMO_RHOAI_MM"
    export DEMO_REF="$EXT_DEMO_REF" DEMO_SHA="$EXT_DEMO_SHA" DEMO_REPO_URL="$EXT_DEMO_URL"
    export DEMO_DRY_RUN="${EXT_DEMO_DRY_RUN:-false}" TOOLKIT_DIR="$_EXTDEMO_LIB_DIR"
    rc=0
    (cd "$dir" && bash "$script" ${args[@]+"${args[@]}"}) || rc=$?
    return $rc
}

# --- registration ConfigMap --------------------------------------------------

# ext_demo_render_registration <dir> <name> <ns> <url> <tag> <sha> <pinned>
# Prints the registration ConfigMap on stdout.
ext_demo_render_registration() {
    local dir="$1" name="$2" ns="$3" url="$4" tag="$5" sha="$6" pinned="$7"
    local out nss f
    out=$(EXT_DEMO_NAME="$name" EXT_DEMO_NAMESPACE="$ns" \
        envsubst '${EXT_DEMO_NAME} ${EXT_DEMO_NAMESPACE}' < "$EXT_DEMO_REGISTRATION_TEMPLATE") || return 1
    nss=$(jq -r '(.namespaces // []) | join(",")' "$EXT_DEMO_JSON")
    export EXT_V_REPO="$url" EXT_V_TAG="$tag" EXT_V_SHA="$sha" EXT_V_PINNED="$pinned"
    export EXT_V_DEMOVER="$(jq -r '.version' "$EXT_DEMO_JSON")"
    export EXT_V_RHOAI="${EXT_DEMO_RHOAI_MM:-}"
    export EXT_V_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    export EXT_V_NS="$nss"
    out=$(printf '%s\n' "$out" | yq '
        .data.repo = strenv(EXT_V_REPO) |
        .data.tag = strenv(EXT_V_TAG) |
        .data.sha = strenv(EXT_V_SHA) |
        .data.pinned = strenv(EXT_V_PINNED) |
        .data.demoVersion = strenv(EXT_V_DEMOVER) |
        .data.rhoaiVersion = strenv(EXT_V_RHOAI) |
        .data.deployedAt = strenv(EXT_V_AT) |
        .data.namespaces = strenv(EXT_V_NS)') || return 1
    for f in demo-specs.conf notebook-specs.conf; do
        if [ -f "$dir/toolkit-ops/$f" ]; then
            export EXT_V_FILE="$dir/toolkit-ops/$f"
            out=$(printf '%s\n' "$out" | F="$f" yq '.data[strenv(F)] = load_str(strenv(EXT_V_FILE))') || return 1
        fi
    done
    unset EXT_V_FILE
    printf '%s\n' "$out"
}

# ext_demo_read_registration <name> <namespace>: sets REC_TAG/REC_SHA/REC_NS; 1 if absent
ext_demo_read_registration() {
    local name="$1" ns="$2" json
    REC_TAG=""; REC_SHA=""; REC_NS=""
    json=$(oc get configmap "external-demo-${name}" -n "$ns" -o json 2>/dev/null) || return 1
    [ -n "$json" ] || return 1
    REC_TAG=$(printf '%s' "$json" | jq -r '.data.tag // empty')
    REC_SHA=$(printf '%s' "$json" | jq -r '.data.sha // empty')
    REC_NS="$ns"
    [ -n "$REC_SHA" ]
}
