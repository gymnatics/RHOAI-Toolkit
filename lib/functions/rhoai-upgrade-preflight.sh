#!/bin/bash
################################################################################
# RHOAI 3.5.x -> 3.6 upgrade preflight (READ-ONLY)
################################################################################
# preflight_rhoai_36_upgrade [--json] [--print-workaround]
#
# Inspects a live RHOAI 3.5.x install and reports what blocks (or endangers) an
# OLM upgrade to 3.6. It NEVER changes the cluster: only `oc get` is used, and
# the RHAI-12854 workaround is printed for the operator to run by hand.
#
# Checks
#   (a) installed CSV is >= 3.5.3 (3.6.0 skipRange is >=3.5.3 <3.6.0)
#   (b) trainingoperator and kserve.wva are not Managed (removed in 3.6;
#       the upgrade is blocked while they are Managed)
#   (c) DSC CRD status.storedVersions does not contain v1; otherwise the
#       rhai-cli storage-version migration must run first
#   (d) kserve.modelsAsService is not Managed (moved to aigateway.modelsAsAService)
#   (e) records dashboard / feastoperator / modelregistry states so they can be
#       restored after the upgrade (RHAI-12854 can drop them to Removed)
#   (f) prints the RHAI-12854 workaround
#
# Return: 0 = no blockers, 1 = one or more blockers.
# Needs: oc, jq. Output: text (default) or one JSON document (--json).
################################################################################

# Numeric X.Y.Z compare helper: prints -1/0/1 for $1 <=> $2 (missing parts = 0)
_pf_ver_cmp() {
    local a="$1" b="$2" i x y
    for i in 1 2 3; do
        x=$(printf '%s' "$a" | cut -d. -f"$i" | tr -dc '0-9')
        y=$(printf '%s' "$b" | cut -d. -f"$i" | tr -dc '0-9')
        x=${x:-0}; y=${y:-0}
        if [ "$x" -lt "$y" ]; then echo -1; return; fi
        if [ "$x" -gt "$y" ]; then echo 1; return; fi
    done
    echo 0
}

_pf_print_workaround() {
    # Text lives in a data file (it contains commands for the operator to run by hand)
    cat "${ROOT_DIR:-.}/lib/manifests/rhoai/upgrade-36-workaround.txt"
}

preflight_rhoai_36_upgrade() {
    local json=false show_workaround=false arg
    for arg in "$@"; do
        case "$arg" in
            --json) json=true ;;
            --print-workaround) show_workaround=true ;;
        esac
    done

    local findings="" blockers=0
    # add <LEVEL> <id> <message>   (LEVEL: BLOCK | WARN | INFO | OK)
    _pf_add() {
        findings="${findings}$1|$2|$3
"
        [ "$1" = "BLOCK" ] && blockers=$((blockers + 1))
        return 0
    }

    if ! command -v oc >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        echo "preflight_rhoai_36_upgrade needs oc and jq" >&2
        return 1
    fi

    # (a) installed CSV version
    local csv_ver
    csv_ver=$(oc get csv -n redhat-ods-operator \
        -o jsonpath='{.items[?(@.spec.displayName=="Red Hat OpenShift AI")].spec.version}' 2>/dev/null | head -1)
    if [ -z "$csv_ver" ]; then
        _pf_add INFO csv "No RHOAI CSV found in redhat-ods-operator: nothing to upgrade (fresh install)"
    elif [ "$(_pf_ver_cmp "$csv_ver" 3.6.0)" -ge 0 ]; then
        _pf_add INFO csv "RHOAI $csv_ver is already 3.6 or newer: upgrade preflight not applicable"
    elif [ "$(_pf_ver_cmp "$csv_ver" 3.5.3)" -lt 0 ]; then
        _pf_add BLOCK csv "Installed RHOAI $csv_ver is older than 3.5.3; the 3.6.0 bundle skipRange is >=3.5.3 <3.6.0. Upgrade to the latest 3.5.z first"
    else
        _pf_add OK csv "Installed RHOAI $csv_ver is within the 3.6.0 skipRange (>=3.5.3 <3.6.0)"
    fi

    # DSC as stored (3.5 / v2 view)
    local dsc=""
    dsc=$(oc get datasciencecluster default-dsc -o json 2>/dev/null || true)
    if [ -z "$dsc" ] || ! printf '%s' "$dsc" | jq -e . >/dev/null 2>&1; then
        _pf_add WARN dsc "DataScienceCluster default-dsc not readable; skipped component checks (b), (d), (e)"
        dsc=""
    fi

    local st
    if [ -n "$dsc" ]; then
        # (b) components removed in 3.6
        st=$(printf '%s' "$dsc" | jq -r '.spec.components.trainingoperator.managementState // "unset"')
        if [ "$st" = "Managed" ]; then
            _pf_add BLOCK trainingoperator "trainingoperator is Managed; it is removed in 3.6 and blocks the upgrade. Set it to Removed before upgrading"
        else
            _pf_add OK trainingoperator "trainingoperator is $st"
        fi
        st=$(printf '%s' "$dsc" | jq -r '.spec.components.kserve.wva.managementState // "unset"')
        if [ "$st" = "Managed" ]; then
            _pf_add BLOCK kserve-wva "kserve.wva is Managed; it is removed in 3.6 and blocks the upgrade. Set it to Removed before upgrading"
        else
            _pf_add OK kserve-wva "kserve.wva is $st"
        fi

        # (d) legacy 3.4 MaaS field
        st=$(printf '%s' "$dsc" | jq -r '.spec.components.kserve.modelsAsService.managementState // "unset"')
        if [ "$st" = "Managed" ]; then
            _pf_add BLOCK kserve-modelsAsService "kserve.modelsAsService is Managed; MaaS moved to aigateway.modelsAsAService. Move it before upgrading"
        else
            _pf_add OK kserve-modelsAsService "kserve.modelsAsService is $st"
        fi

        # (e) states to restore after the upgrade (RHAI-12854)
        local dash_st feast_st mr_st
        dash_st=$(printf '%s' "$dsc" | jq -r '.spec.components.dashboard.managementState // "unset"')
        feast_st=$(printf '%s' "$dsc" | jq -r '.spec.components.feastoperator.managementState // "unset"')
        mr_st=$(printf '%s' "$dsc" | jq -r '.spec.components.modelregistry.managementState // "unset"')
        _pf_add INFO recorded-states "RECORD for post-upgrade restore (RHAI-12854): dashboard=$dash_st feastoperator=$feast_st modelregistry=$mr_st"
    fi

    # (c) DSC CRD stored versions
    local stored
    stored=$(oc get crd datascienceclusters.datasciencecluster.opendatahub.io \
        -o jsonpath='{.status.storedVersions}' 2>/dev/null || true)
    if printf '%s' "$stored" | grep -q '"v1"'; then
        _pf_add BLOCK stored-versions "DSC CRD status.storedVersions contains v1 ($stored). Run the storage migration first: rhai-cli migrate run --migration dsc.storage-version.migrate (image registry.redhat.io/rhoai/rhai-cli-rhel9:v3.6)"
    elif [ -n "$stored" ]; then
        _pf_add OK stored-versions "DSC CRD storedVersions $stored (no v1)"
    else
        _pf_add WARN stored-versions "Could not read DSC CRD storedVersions"
    fi

    # Output
    local line level id msg
    if [ "$json" = true ]; then
        printf '%s' "$findings" | jq -R -s --argjson blockers "$blockers" --arg csv "${csv_ver:-}" '
            { csv_version: $csv, blockers: $blockers,
              findings: ( split("\n") | map(select(length > 0) | split("|")
                  | {level: .[0], id: .[1], message: (.[2:] | join("|"))}) ) }'
    else
        echo "RHOAI 3.6 upgrade preflight (read-only)"
        while IFS='|' read -r level id msg; do
            [ -z "$level" ] && continue
            printf '  %-5s %-24s %s\n' "$level" "$id" "$msg"
        done <<EOF
$findings
EOF
        if [ "$blockers" -gt 0 ]; then
            echo "Result: $blockers blocker(s) -- resolve before upgrading to 3.6"
        else
            echo "Result: no blockers"
        fi
        echo ""
        _pf_print_workaround
    fi
    if [ "$json" = true ] && [ "$show_workaround" = true ]; then
        _pf_print_workaround >&2
    fi

    [ "$blockers" -eq 0 ]
}
