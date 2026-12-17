#!/bin/bash
################################################################################
# RHOAI 3.5.x -> 3.6 upgrade preflight (read-only)
################################################################################
# Usage:
#   ./scripts/preflight-rhoai-36-upgrade.sh                    # human-readable report
#   ./scripts/preflight-rhoai-36-upgrade.sh --json             # machine-readable
#   ./scripts/preflight-rhoai-36-upgrade.sh --print-workaround # only print the RHAI-12854 workaround
#
# Exit code: 0 = no blockers, 1 = blockers found (or oc/jq missing).
# Never modifies the cluster; see lib/functions/rhoai-upgrade-preflight.sh.
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$ROOT_DIR/lib/functions/rhoai-upgrade-preflight.sh"

ARGS=()
PRINT_WORKAROUND_ONLY=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --json) ARGS+=(--json); shift ;;
        --print-workaround) PRINT_WORKAROUND_ONLY=true; shift ;;
        -h|--help)
            sed -n '5,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

if [ "$PRINT_WORKAROUND_ONLY" = true ]; then
    _pf_print_workaround
    exit 0
fi

if ! oc whoami &>/dev/null; then
    echo "Not logged in to OpenShift. Run: oc login <cluster-url>" >&2
    exit 1
fi

preflight_rhoai_36_upgrade "${ARGS[@]}"
