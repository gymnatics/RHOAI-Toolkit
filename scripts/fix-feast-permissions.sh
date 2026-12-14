#!/bin/bash
################################################################################
# Re-apply the toolkit Feast permissions and re-materialize the online store
#
# The Feast operator keeps the feature repo and the online store on an emptyDir
# (/feast-data). After every pod restart (node stop, cluster resume) the
# upstream banking repo's permissions.py is back (namespace "banking" only) and
# the online store is empty: notebooks and the dashboard get "User is not added
# into the permitted namespaces" and online retrieval returns no values.
# This writes lib/manifests/feast/permissions.py.tmpl back, runs feast apply
# and feast materialize. Safe to re-run.
#
# @name: Fix Feast Permissions
# @category: demos
# @params: [-n namespace] [--name featurestore] [--status] [--no-materialize]
# @prerequisites: FeatureStore deployed by the toolkit (feast-demo); admin on the namespace
# @description: Restore toolkit Feast permissions and online store after a Feast pod restart
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/functions/feast.sh"

NAMESPACE="${FEAST_NS:-feast-demo}"
NAME="banking"
MODE="apply"
MATERIALIZE=true

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Restore the toolkit Feast permissions.py and the online store after the Feast pod restarted."
    echo ""
    echo "Options:"
    echo "  -n, --namespace NS   FeatureStore namespace (default: \$FEAST_NS or feast-demo)"
    echo "  --name NAME          FeatureStore / Feast project name (default: banking)"
    echo "  --status             Report whether the toolkit permissions are in place (read-only)"
    echo "  --no-materialize     Only restore permissions and run feast apply"
    echo "  -h, --help           Show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--namespace) NAMESPACE="$2"; shift ;;
        --name) NAME="$2"; shift ;;
        --status) MODE="status" ;;
        --no-materialize) MATERIALIZE=false ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
done

if ! oc whoami &>/dev/null; then
    print_error "Not logged in to an OpenShift cluster (oc whoami failed)"
    exit 1
fi

FEAST_POD="$(feast_find_pod "$NAMESPACE" "$NAME")"
if [ -z "$FEAST_POD" ]; then
    print_error "No feast-$NAME pod in namespace $NAMESPACE"
    exit 1
fi

if feast_has_toolkit_permissions "$NAMESPACE" "$FEAST_POD" "$NAME"; then
    print_success "Toolkit permissions.py in place ($NAMESPACE/$FEAST_POD)"
    HAS_PERMS=true
else
    print_warning "Upstream permissions.py is active (pod restarted since the toolkit deployed it)"
    HAS_PERMS=false
fi

if [ "$MODE" = status ]; then
    $HAS_PERMS
    exit $?
fi

print_step "Writing toolkit permissions.py (namespace=$NAMESPACE)..."
feast_write_toolkit_permissions "$NAMESPACE" "$FEAST_POD" "$NAME"
feast_apply_and_materialize "$NAMESPACE" "$FEAST_POD" "$NAME" "$MATERIALIZE"
if [ "$MATERIALIZE" = true ]; then
    print_success "Feast permissions restored and online store materialized"
else
    print_success "Feast permissions restored (online store not materialized)"
fi
