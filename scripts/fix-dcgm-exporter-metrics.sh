#!/bin/bash
################################################################################
# Pin dcgm-exporter to a 4.8.x image so RHOAI 3.5 GPU dashboards keep working
#
# GPU Operator 26.7.x deploys dcgm-exporter 4.9.x, which renames DCGM metrics
# (RHAI-139289, KCS 7150817, TRK-036). This pins spec.dcgmExporter on each
# ClusterPolicy to 4.6.1-4.8.4-distroless. Reversible with --revert.
#
# @name: Fix dcgm-exporter Metrics
# @category: gpu
# @params: [--revert] [--status] [--force] [--dry-run]
# @prerequisites: cluster-admin access; GPU Operator installed
# @description: Pin (or unpin) dcgm-exporter on the GPU Operator ClusterPolicy
################################################################################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/utils/colors.sh"
source "$ROOT_DIR/lib/functions/dcgm-exporter.sh"

MODE="apply"
FORCE=""

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Pin dcgm-exporter to ${DCGM_EXPORTER_PIN_VERSION} on the GPU Operator ClusterPolicy"
    echo "(workaround for the dcgm-exporter 4.9 metric rename, RHAI-139289)."
    echo ""
    echo "Options:"
    echo "  --revert    Remove the pin (back to the GPU Operator default)"
    echo "  --status    Show the default exporter version and pin state (read-only)"
    echo "  --force     Pin even if not needed, or replace/clear a custom override"
    echo "  --dry-run   Print the patch and target without applying it"
    echo "  -h, --help  Show this help"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --revert) MODE="revert" ;;
        --status) MODE="status" ;;
        --force) FORCE="--force" ;;
        --dry-run) DCGM_EXPORTER_DRY_RUN=true ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
done

if ! oc whoami &>/dev/null; then
    print_error "Not logged in to an OpenShift cluster (oc whoami failed)"
    exit 1
fi

case "$MODE" in
    apply) dcgm_exporter_pin_apply $FORCE ;;
    revert) dcgm_exporter_pin_revert $FORCE ;;
    status) dcgm_exporter_pin_status ;;
esac
