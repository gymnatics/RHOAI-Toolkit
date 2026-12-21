#!/bin/bash
################################################################################
# Deploy an externally hosted demo (pinned demo repository)
################################################################################
# Fetches a demo repo at the tag + commit pinned in lib/external-demos.conf into
# a temp directory, validates its demo.yaml, checks the RHOAI version and the
# declared prerequisites, runs the demo's own deploy.sh entrypoint and records a
# registration ConfigMap (external-demo-<name>) so toolkit-ops and --cleanup know
# which commit is deployed. The temp clone is removed on exit.
#
# Usage:
#   ./scripts/deploy-external-demo.sh --list
#   ./scripts/deploy-external-demo.sh my-demo
#   ./scripts/deploy-external-demo.sh my-demo --rhoai-version 3.6 -n my-ns
#   ./scripts/deploy-external-demo.sh my-demo --verify
#   ./scripts/deploy-external-demo.sh my-demo --cleanup
#   ./scripts/deploy-external-demo.sh my-demo --dry-run > registration.yaml
#
# Offline tests: tests/test-external-demos.sh
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

#| Usage: deploy-external-demo.sh <name> [options] [-- entrypoint args]
#|        deploy-external-demo.sh --list
#|
#| Deploys a demo from its own repository, pinned in lib/external-demos.conf.
#|
#| Actions (default: deploy):
#|   --verify                 run the demo's verify entrypoint (no registration write)
#|   --cleanup                run the demo's cleanup entrypoint, then delete the registration
#|                            ConfigMap (uses the commit recorded at deploy time)
#|   --list                   show registered demos (no network, no cluster)
#|
#| Options:
#|   -n, --namespace <ns>     namespace (default: first entry of demo.yaml namespaces)
#|   --rhoai-version <X.Y>    skip cluster version detection (required when not logged in)
#|   --dry-run                no cluster access: run the entrypoint with DEMO_DRY_RUN=true,
#|                            print the registration ConfigMap on stdout (messages on stderr)
#|   --skip-prereqs           skip the DSC / operator / secret checks
#|   --ref <ref> --allow-unpinned   deploy a branch or commit instead of the pinned tag (dev only)
#|   --keep-tmp               keep the temporary clone and print its path
#|   -h, --help
#|   -- <args>                extra arguments appended to the entrypoint
usage() {
    sed -n 's/^#| \{0,1\}//p' "${BASH_SOURCE[0]}"
}

NAME=""; ACTION="deploy"; DO_LIST=false
F_NAMESPACE=""; F_RHOAI=""; DRY_RUN=false; SKIP_PREREQS=false
F_REF=""; ALLOW_UNPINNED=false; KEEP=false
EXTRA_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --verify) ACTION="verify"; shift ;;
        --cleanup) ACTION="cleanup"; shift ;;
        --list) DO_LIST=true; shift ;;
        -n|--namespace) F_NAMESPACE="$2"; shift 2 ;;
        --rhoai-version) F_RHOAI="$2"; shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        --skip-prereqs) SKIP_PREREQS=true; shift ;;
        --ref) F_REF="$2"; shift 2 ;;
        --allow-unpinned) ALLOW_UNPINNED=true; shift ;;
        --keep-tmp) KEEP=true; shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; EXTRA_ARGS=("$@"); break ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *)
            if [ -n "$NAME" ]; then echo "Unexpected argument: $1" >&2; exit 1; fi
            NAME="$1"; shift ;;
    esac
done

# --ref without --allow-unpinned is refused before any git call
if [ -n "$F_REF" ] && [ "$ALLOW_UNPINNED" != true ]; then
    echo "Refusing --ref: that deploys unpinned code. Add --allow-unpinned to confirm." >&2
    exit 1
fi
if [ "$ALLOW_UNPINNED" = true ] && [ -z "$F_REF" ]; then
    echo "--allow-unpinned needs --ref <ref>" >&2
    exit 1
fi

source "$ROOT_DIR/lib/utils/colors.sh" 2>/dev/null || {
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
}
source "$ROOT_DIR/lib/functions/external-demos.sh"

if [ "$DO_LIST" = true ]; then
    ext_demo_list
    exit $?
fi

if [ -z "$NAME" ]; then
    echo "Demo name required (see --list)" >&2
    usage >&2
    exit 1
fi

# In --dry-run stdout carries only the ConfigMap; everything else goes to stderr.
if [ "$DRY_RUN" = true ]; then
    exec 3>&1
    exec 1>&2
    export EXT_DEMO_ALLOW_UNKNOWN_VERSION=true
fi

for t in git jq envsubst; do
    command -v "$t" >/dev/null 2>&1 || { print_error "$t is required"; exit 1; }
done
if ! have_yq_v4; then
    print_error "yq v4 (mikefarah) is required"
    exit 1
fi

# --rhoai-version sets the version globals (after sourcing: rhoai-version.sh resets them)
if [ -n "$F_RHOAI" ]; then
    if ! printf '%s' "$F_RHOAI" | grep -Eq '^[0-9]+\.[0-9]+$'; then
        print_error "--rhoai-version must look like 3.6"
        exit 1
    fi
    RHOAI_VERSION="${F_RHOAI}.0"
    RHOAI_MAJOR_VERSION="${F_RHOAI%%.*}"
    RHOAI_MINOR_VERSION="${F_RHOAI#*.}"
    export RHOAI_VERSION RHOAI_MAJOR_VERSION RHOAI_MINOR_VERSION
fi

ext_demo_parse_row "$NAME" || exit 1
REG_TAG="$EXT_DEMO_TAG"; REG_SHA="$EXT_DEMO_SHA"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/rhoai-demo.XXXXXX") || { print_error "mktemp failed"; exit 1; }
trap '_rc=$?; [ "$KEEP" = true ] || rm -rf "$TMP"; exit $_rc' EXIT
trap 'exit 130' INT TERM
CLONE="$TMP/repo"

if [ "$DRY_RUN" != true ]; then
    if ! oc whoami --request-timeout=5s >/dev/null 2>&1; then
        print_error "Not logged in to OpenShift. Run: oc login <cluster-url> (or use --dry-run)"
        exit 1
    fi
fi

# ---- fetch --------------------------------------------------------------------
PINNED=true
EXT_DEMO_REF="$REG_TAG"
if [ -n "$F_REF" ]; then
    PINNED=false
    EXT_DEMO_REF="$F_REF"
    print_warning "UNPINNED: fetching ref '$F_REF' instead of the pinned tag $REG_TAG (not reproducible)"
    print_step "Fetching $EXT_DEMO_URL @ $F_REF"
    ext_demo_fetch_ref "$CLONE" "$EXT_DEMO_URL" "$F_REF" || exit 1
else
    print_step "Fetching $NAME $REG_TAG (${REG_SHA%"${REG_SHA#????????}"})"
    ext_demo_fetch_pinned "$CLONE" "$EXT_DEMO_URL" "$REG_TAG" "$REG_SHA" || exit 1
fi
[ "$KEEP" = true ] && print_info "Temporary clone kept at $CLONE"

ext_demo_load_manifest "$CLONE" "$NAME" || exit 1

NS="${F_NAMESPACE:-$(jq -r '.namespaces[0] // empty' "$EXT_DEMO_JSON")}"
if [ -z "$NS" ]; then
    print_error "No namespace: pass -n <ns> or declare namespaces in demo.yaml"
    exit 1
fi
EXT_DEMO_NAMESPACE="$NS"

# ---- cleanup: use the commit recorded at deploy time ---------------------------
if [ "$ACTION" = "cleanup" ] && [ "$DRY_RUN" != true ]; then
    if ext_demo_read_registration "$NAME" "$NS"; then
        if [ "$REC_SHA" != "$EXT_DEMO_SHA" ] && [ -z "$F_REF" ]; then
            print_info "Deployed commit ${REC_SHA%"${REC_SHA#????????}"} differs from the registry pin; cleaning up with the deployed version"
            REC_CLONE="$TMP/repo-recorded"
            REC_OK=false
            if [ -n "$REC_TAG" ] && ext_demo_fetch_pinned "$REC_CLONE" "$EXT_DEMO_URL" "$REC_TAG" "$REC_SHA" >/dev/null 2>&1; then
                REC_OK=true
            else
                rm -rf "$REC_CLONE"
                ext_demo_fetch_sha "$REC_CLONE" "$EXT_DEMO_URL" "$REC_SHA" && REC_OK=true
            fi
            [ "$REC_OK" = true ] || exit 1
            CLONE="$REC_CLONE"
            EXT_DEMO_SHA="$REC_SHA"
            [ -n "$REC_TAG" ] && EXT_DEMO_REF="$REC_TAG"
            ext_demo_load_manifest "$CLONE" "$NAME" || exit 1
        fi
    else
        print_warning "No registration found for $NAME in $NS; cleaning up with the registry pin"
    fi
fi

# ---- version gate + prereqs ------------------------------------------------------
ext_demo_version_gate || exit 1

if [ "$DRY_RUN" = true ]; then
    ext_demo_print_prereqs "$NS"
elif [ "$SKIP_PREREQS" = true ]; then
    print_warning "Skipping prerequisite checks (--skip-prereqs)"
elif [ "$ACTION" = "deploy" ]; then
    print_step "Checking prerequisites"
    ext_demo_check_prereqs "$NS" || { print_error "Prerequisites not met (override with --skip-prereqs)"; exit 1; }
fi

# ---- run the entrypoint ------------------------------------------------------------
export EXT_DEMO_REF EXT_DEMO_SHA EXT_DEMO_URL EXT_DEMO_NAMESPACE
EXT_DEMO_DRY_RUN=false
[ "$DRY_RUN" = true ] && EXT_DEMO_DRY_RUN=true
export EXT_DEMO_DRY_RUN

print_step "Running $ACTION entrypoint for $NAME in namespace $NS"
RC=0
ext_demo_run_entrypoint "$CLONE" "$ACTION" ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} || RC=$?
if [ "$RC" -ne 0 ]; then
    print_error "$ACTION entrypoint failed (exit $RC)"
    exit "$RC"
fi

# ---- registration ------------------------------------------------------------------
case "$ACTION" in
    deploy)
        if [ "$DRY_RUN" = true ]; then
            ext_demo_render_registration "$CLONE" "$NAME" "$NS" "$EXT_DEMO_URL" "$EXT_DEMO_REF" "$EXT_DEMO_SHA" "$PINNED" >&3 || exit 1
        else
            print_step "Recording registration (external-demo-$NAME)"
            ext_demo_render_registration "$CLONE" "$NAME" "$NS" "$EXT_DEMO_URL" "$EXT_DEMO_REF" "$EXT_DEMO_SHA" "$PINNED" | oc apply -f - || {
                print_error "Failed to record the registration ConfigMap"
                exit 1
            }
        fi
        print_success "$NAME deployed"
        ;;
    cleanup)
        if [ "$DRY_RUN" != true ]; then
            oc delete configmap "external-demo-${NAME}" -n "$NS" --ignore-not-found || exit 1
        fi
        print_success "$NAME cleaned up"
        ;;
    verify)
        print_success "$NAME verify passed"
        ;;
esac
exit 0
