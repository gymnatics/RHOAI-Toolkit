#!/bin/bash
################################################################################
# RHOAI Version Detection and Compatibility Utility
################################################################################
# This script provides functions to detect RHOAI version and configure
# components appropriately based on version differences.
#
# Usage:
#   source "$SCRIPT_DIR/lib/utils/rhoai-version.sh"
#   detect_rhoai_version
#   if is_rhoai_33_or_higher; then
#       # Use 3.3+ specific configuration
#   fi
################################################################################

# Colors (use existing if defined)
RED="${RED:-\033[0;31m}"
GREEN="${GREEN:-\033[0;32m}"
YELLOW="${YELLOW:-\033[1;33m}"
BLUE="${BLUE:-\033[0;34m}"
CYAN="${CYAN:-\033[0;36m}"
MAGENTA="${MAGENTA:-\033[0;35m}"
NC="${NC:-\033[0m}"

# Global variables set by detection functions
RHOAI_VERSION=""
RHOAI_MAJOR_VERSION=""
RHOAI_MINOR_VERSION=""

################################################################################
# Version Detection
################################################################################

# Detect RHOAI version from cluster
# Sets: RHOAI_VERSION, RHOAI_MAJOR_VERSION, RHOAI_MINOR_VERSION
detect_rhoai_version() {
    # Skip if already detected
    if [ -n "$RHOAI_VERSION" ] && [ "$RHOAI_VERSION" != "unknown" ]; then
        return 0
    fi
    
    # Try to get version from CSV
    local csv_version=$(oc get csv -n redhat-ods-operator -o jsonpath='{.items[?(@.spec.displayName=="Red Hat OpenShift AI")].spec.version}' 2>/dev/null | head -1)
    
    if [ -n "$csv_version" ]; then
        RHOAI_VERSION="$csv_version"
        RHOAI_MAJOR_VERSION=$(echo "$csv_version" | cut -d. -f1)
        RHOAI_MINOR_VERSION=$(echo "$csv_version" | cut -d. -f2)
    else
        # Fallback: detect based on features
        if oc get crd llminferenceservices.serving.kserve.io &>/dev/null 2>&1; then
            # LLMInferenceService CRD exists - this is 3.x
            local dsc_spec=$(oc get datasciencecluster default-dsc -o json 2>/dev/null)
            # 3.6 indicators (checked first; "modelsAsService" is not a substring of
            # "modelsAsAService", so the 3.5+ grep below would miss a v3 DSC):
            # DSC CRD serves v3, DSC has "aiHub", or subscription channel is 3.6.
            local dsc_v3_served=$(oc get crd datascienceclusters.datasciencecluster.opendatahub.io -o jsonpath='{.spec.versions[?(@.name=="v3")].served}' 2>/dev/null)
            local channel36=$(oc get subscription rhods-operator -n redhat-ods-operator -o jsonpath='{.spec.channel}' 2>/dev/null)
            if [ "$dsc_v3_served" = "true" ] || \
               echo "$dsc_spec" | grep -q '"aiHub"' 2>/dev/null || \
               echo "$channel36" | grep -q "3\.6" 2>/dev/null; then
                RHOAI_VERSION="3.6.x"
                RHOAI_MAJOR_VERSION="3"
                RHOAI_MINOR_VERSION="6"
            elif echo "$dsc_spec" | grep -q "modelsAsService" 2>/dev/null; then
                local channel=$(oc get subscription rhods-operator -n redhat-ods-operator -o jsonpath='{.spec.channel}' 2>/dev/null)

                # Check for 3.5-specific indicators first (most specific):
                # 1. DSC has "ogx" component but NOT "llamastackoperator"
                #    (llamastackoperator was renamed to ogx in 3.5 - OGX Operator)
                # 2. Channel contains "3.5"
                # 3. mcplifecycleoperator is a first-class DSC component in 3.5
                local has_ogx=false
                local has_llamastack=false
                local has_mcplifecycle=false
                echo "$dsc_spec" | grep -q '"ogx"' 2>/dev/null && has_ogx=true
                echo "$dsc_spec" | grep -q '"llamastackoperator"' 2>/dev/null && has_llamastack=true
                echo "$dsc_spec" | grep -q '"mcplifecycleoperator"' 2>/dev/null && has_mcplifecycle=true

                if { [ "$has_ogx" = true ] && [ "$has_llamastack" = false ]; } || \
                   [ "$has_mcplifecycle" = true ] || \
                   echo "$channel" | grep -q "3.5" 2>/dev/null; then
                    RHOAI_VERSION="3.5.x"
                    RHOAI_MAJOR_VERSION="3"
                    RHOAI_MINOR_VERSION="5"
                # Check for 3.4-specific indicators:
                # 1. MaaS subscription CRDs (only in 3.4+)
                # 2. Channel contains "3.4"
                elif oc get crd maassubscriptions.maas.opendatahub.io &>/dev/null 2>&1; then
                    RHOAI_VERSION="3.4.x"
                    RHOAI_MAJOR_VERSION="3"
                    RHOAI_MINOR_VERSION="4"
                elif echo "$channel" | grep -q "3.4" 2>/dev/null; then
                    RHOAI_VERSION="3.4.x"
                    RHOAI_MAJOR_VERSION="3"
                    RHOAI_MINOR_VERSION="4"
                else
                    RHOAI_VERSION="3.3.x"
                    RHOAI_MAJOR_VERSION="3"
                    RHOAI_MINOR_VERSION="3"
                fi
            elif echo "$dsc_spec" | grep -q "modelsAsService" 2>/dev/null; then
                RHOAI_VERSION="3.3.x"
                RHOAI_MAJOR_VERSION="3"
                RHOAI_MINOR_VERSION="3"
            else
                RHOAI_VERSION="3.x"
                RHOAI_MAJOR_VERSION="3"
                RHOAI_MINOR_VERSION="0"
            fi
        elif oc get datasciencecluster &>/dev/null 2>&1; then
            # DSC exists but no LLMInferenceService - likely 2.x
            RHOAI_VERSION="2.x"
            RHOAI_MAJOR_VERSION="2"
            RHOAI_MINOR_VERSION="0"
        else
            RHOAI_VERSION="unknown"
            RHOAI_MAJOR_VERSION="0"
            RHOAI_MINOR_VERSION="0"
        fi
    fi
    
    echo -e "${CYAN}Detected RHOAI version: $RHOAI_VERSION${NC}"
}

# Get full version string
get_rhoai_version() {
    detect_rhoai_version
    echo "$RHOAI_VERSION"
}

# Get major.minor version (e.g., "3.3")
get_rhoai_major_minor() {
    detect_rhoai_version
    echo "${RHOAI_MAJOR_VERSION}.${RHOAI_MINOR_VERSION}"
}

################################################################################
# DSC component path helpers (DSC v2 vs v3 layout)
################################################################################
# RHOAI 3.6 serves DataScienceCluster v3 where several components moved:
#   dashboard -> dashboard.standard, modelregistry -> aiHub,
#   feastoperator -> data.featureStore, modelsAsService -> aigateway.modelsAsAService,
#   trainingoperator / llamastackoperator removed.
# Logical names: dashboard, modelregistry, feast, maas, llamastack, trainingoperator

# Print the jq path array (JSON) for a logical component. Returns 2 if the
# component does not exist on the detected version.
dsc_component_path() {
    local logical="$1"
    if is_rhoai_36_or_higher; then
        case "$logical" in
            dashboard)     echo '["dashboard","standard"]' ;;
            modelregistry) echo '["aiHub"]' ;;
            feast)         echo '["data","featureStore"]' ;;
            maas)          echo '["aigateway","modelsAsAService"]' ;;
            trustyai)      echo '["trustyai"]' ;;
            llamastack|trainingoperator) return 2 ;;
            *) return 2 ;;
        esac
    else
        case "$logical" in
            dashboard)     echo '["dashboard"]' ;;
            modelregistry) echo '["modelregistry"]' ;;
            feast)         echo '["feastoperator"]' ;;
            maas)
                if is_rhoai_35_or_higher; then
                    echo '["aigateway","modelsAsAService"]'
                else
                    echo '["kserve","modelsAsService"]'
                fi
                ;;
            trustyai)      echo '["trustyai"]' ;;
            llamastack)    echo '["llamastackoperator"]' ;;
            trainingoperator) echo '["trainingoperator"]' ;;
            *) return 2 ;;
        esac
    fi
}

# Print the managementState of a logical component ("unset" if absent,
# "unsupported" if the component does not exist on this version).
dsc_component_state() {
    local logical="$1" path
    path=$(dsc_component_path "$logical") || { echo "unsupported"; return 0; }
    oc get datasciencecluster default-dsc -o json 2>/dev/null | \
        jq -r --argjson p "$path" '.spec.components | getpath($p).managementState // "unset"' 2>/dev/null || echo "unset"
}

# Patch the managementState of a logical component (merge patch built with jq).
dsc_set_component_state() {
    local logical="$1" state="$2" path
    path=$(dsc_component_path "$logical") || return 2
    jq -n --argjson p "$path" --arg s "$state" \
        '{spec:{components:{}}} | setpath(["spec","components"]+$p+["managementState"]; $s)' | \
        oc patch datasciencecluster default-dsc --type=merge --patch-file /dev/stdin
}

# Set the TrustyAI LMEval policy on the DSC (merge patch; never touches managementState).
# Usage: dsc_set_lmeval_policy <online allow|deny> [<code allow|deny>]
dsc_set_lmeval_policy() {
    local online="$1" code="${2:-}" path
    case "$online" in allow|deny) ;; *) echo "dsc_set_lmeval_policy: online must be allow|deny" >&2; return 2 ;; esac
    if [ -n "$code" ]; then
        case "$code" in allow|deny) ;; *) echo "dsc_set_lmeval_policy: code must be allow|deny" >&2; return 2 ;; esac
    fi
    path=$(dsc_component_path trustyai) || return 2
    jq -n --argjson p "$path" --arg o "$online" --arg c "$code" \
        '{spec:{components:{}}}
         | setpath(["spec","components"]+$p+["eval","lmeval","permitOnline"]; $o)
         | if $c != "" then setpath(["spec","components"]+$p+["eval","lmeval","permitCodeExecution"]; $c) else . end' | \
        oc patch datasciencecluster default-dsc --type=merge --patch-file /dev/stdin
}

# Return 0 if LMEvalJobs may download from the internet (DSC permitOnline=allow,
# or the operator configmap reports permitOnline=true).
dsc_lmeval_online_allowed() {
    local path v
    path=$(dsc_component_path trustyai) || path='["trustyai"]'
    v=$(oc get datasciencecluster default-dsc -o json 2>/dev/null | \
        jq -r --argjson p "$path" '.spec.components | getpath($p).eval.lmeval.permitOnline // ""' 2>/dev/null)
    [ "$v" = "allow" ] && return 0
    v=$(oc get configmap trustyai-dsc-config -n redhat-ods-applications \
        -o jsonpath='{.data.eval\.lmeval\.permitOnline}' 2>/dev/null)
    [ "$v" = "true" ]
}

# Print the DSC status condition type that reports readiness of a component.
dsc_condition_name() {
    local logical="$1"
    if is_rhoai_36_or_higher; then
        case "$logical" in
            modelregistry) echo "AIHubReady" ;;
            feast)         echo "DataReady" ;;
            maasportal)    echo "MaaSPortalAvailable" ;;
            *) return 2 ;;
        esac
    else
        case "$logical" in
            modelregistry) echo "ModelRegistryReady" ;;
            feast)         echo "FeastOperatorReady" ;;
            *) return 2 ;;
        esac
    fi
}

################################################################################
# Version Comparison Functions
################################################################################

# Generic numeric comparison: rhoai_version_ge X.Y
# Returns 0 if detected RHOAI version >= X.Y. Returns 1 for non-numeric
# detections ("3.x", "unknown", "2.x" vs 3.y is numeric and handled normally).
# Accepts "3.5.x" style detected versions (only major/minor are compared).
rhoai_version_ge() {
    local want_major="${1%%.*}"
    local want_minor="${1#*.}"
    want_minor="${want_minor%%.*}"
    detect_rhoai_version >/dev/null 2>&1
    case "$RHOAI_VERSION" in
        *[!0-9.x]*|"") return 1 ;;
    esac
    case "$RHOAI_MINOR_VERSION" in
        ""|*[!0-9]*) return 1 ;;
    esac
    case "$RHOAI_MAJOR_VERSION" in
        ""|*[!0-9]*) return 1 ;;
    esac
    # "3.x" (no usable minor) is treated as unknown
    case "$RHOAI_VERSION" in
        *.x)
            # Only "N.M.x" is usable; "N.x" is not
            case "${RHOAI_VERSION%.x}" in
                *.*) : ;;
                *) return 1 ;;
            esac
            ;;
    esac
    if [ "$RHOAI_MAJOR_VERSION" -gt "$want_major" ]; then
        return 0
    elif [ "$RHOAI_MAJOR_VERSION" -eq "$want_major" ] && [ "$RHOAI_MINOR_VERSION" -ge "$want_minor" ]; then
        return 0
    fi
    return 1
}

# Check if RHOAI version is 3.6 or higher
# Returns: 0 if >= 3.6, 1 otherwise
is_rhoai_36_or_higher() { rhoai_version_ge 3.6; }

# Check if RHOAI version is 3.5 or higher
# Returns: 0 if >= 3.5, 1 otherwise
is_rhoai_35_or_higher() {
    detect_rhoai_version

    if [ "$RHOAI_MAJOR_VERSION" -gt 3 ]; then
        return 0
    elif [ "$RHOAI_MAJOR_VERSION" -eq 3 ] && [ "$RHOAI_MINOR_VERSION" -ge 5 ]; then
        return 0
    fi
    return 1
}

# Check if RHOAI version is 3.4 or higher
# Returns: 0 if >= 3.4, 1 otherwise
is_rhoai_34_or_higher() {
    detect_rhoai_version

    if [ "$RHOAI_MAJOR_VERSION" -gt 3 ]; then
        return 0
    elif [ "$RHOAI_MAJOR_VERSION" -eq 3 ] && [ "$RHOAI_MINOR_VERSION" -ge 4 ]; then
        return 0
    fi
    return 1
}

# Check if RHOAI version is 3.3 or higher
# Returns: 0 if >= 3.3, 1 otherwise
is_rhoai_33_or_higher() {
    detect_rhoai_version
    
    if [ "$RHOAI_MAJOR_VERSION" -gt 3 ]; then
        return 0
    elif [ "$RHOAI_MAJOR_VERSION" -eq 3 ] && [ "$RHOAI_MINOR_VERSION" -ge 3 ]; then
        return 0
    fi
    return 1
}

# Check if RHOAI version is 3.2 or higher
# Returns: 0 if >= 3.2, 1 otherwise
is_rhoai_32_or_higher() {
    detect_rhoai_version
    
    if [ "$RHOAI_MAJOR_VERSION" -gt 3 ]; then
        return 0
    elif [ "$RHOAI_MAJOR_VERSION" -eq 3 ] && [ "$RHOAI_MINOR_VERSION" -ge 2 ]; then
        return 0
    fi
    return 1
}

# Check if RHOAI version is 3.x
# Returns: 0 if 3.x, 1 otherwise
is_rhoai_3x() {
    detect_rhoai_version
    [ "$RHOAI_MAJOR_VERSION" -eq 3 ]
}

# Check if RHOAI version is 2.x
# Returns: 0 if 2.x, 1 otherwise
is_rhoai_2x() {
    detect_rhoai_version
    [ "$RHOAI_MAJOR_VERSION" -eq 2 ]
}

################################################################################
# MaaS Configuration (Version-Aware)
################################################################################

# Get the MaaS infrastructure namespace.
# RHOAI 3.5+: redhat-ai-gateway-infra (hosts maas-api, maas-controller, maas-db-config)
# RHOAI 3.4:  redhat-ods-applications
get_maas_infra_namespace() {
    detect_rhoai_version

    if is_rhoai_35_or_higher; then
        # Try dynamic discovery first (from MaasTenantConfig), fall back to default
        local infra_ns
        infra_ns=$(oc get maastenantconfig default-tenant -n models-as-a-service \
            -o jsonpath='{.status.infraNamespace}' 2>/dev/null)
        echo "${infra_ns:-redhat-ai-gateway-infra}"
    else
        echo "redhat-ods-applications"
    fi
}

# Get MaaS endpoint based on RHOAI version
# Sets: MAAS_ENDPOINT, MAAS_NAMESPACE
# Returns: 0 if found, 1 if not found
get_maas_endpoint() {
    detect_rhoai_version
    
    MAAS_ENDPOINT=""
    MAAS_NAMESPACE=""
    
    if is_rhoai_35_or_higher; then
        # RHOAI 3.5+: MaaS uses aigateway.modelsAsAService (NOT kserve.modelsAsService,
        # which is frozen/deprecated but still respected through ~3.6), MaasTenantConfig
        # (NOT Tenant, which is 3.4-only), and the infra namespace may be
        # redhat-ai-gateway-infra rather than redhat-ods-applications.
        echo -e "${BLUE}Checking RHOAI 3.5+ MaaS (aigateway.modelsAsAService)...${NC}"

        local maas_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.aigateway.modelsAsAService.managementState}' 2>/dev/null)

        if [ "$maas_state" = "Managed" ]; then
            MAAS_NAMESPACE="models-as-a-service"

            local gateway_host=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.spec.listeners[0].hostname}' 2>/dev/null)

            if [ -n "$gateway_host" ]; then
                MAAS_ENDPOINT="$gateway_host"
            else
                local cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
                if [ -n "$cluster_domain" ]; then
                    MAAS_ENDPOINT="maas.${cluster_domain}"
                fi
            fi

            if [ -n "$MAAS_ENDPOINT" ]; then
                # 3.5+ uses MaasTenantConfig, not the 3.4-only Tenant CRD
                local tenant_ready=$(oc get maastenantconfig default-tenant -n models-as-a-service \
                    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
                local tenant_info=""
                [ "$tenant_ready" = "True" ] && tenant_info=" (MaasTenantConfig: Ready)" || tenant_info=" (MaasTenantConfig: ${tenant_ready:-pending})"
                echo -e "${GREEN}✓ MaaS endpoint (3.5+ aigateway): $MAAS_ENDPOINT${tenant_info}${NC}"
                return 0
            fi
        else
            echo -e "${YELLOW}MaaS not enabled in RHOAI 3.5+${NC}"
            echo "Enable with: aigateway.modelsAsAService.managementState: Managed in DataScienceCluster"
        fi
    elif is_rhoai_34_or_higher; then
        # RHOAI 3.4: MaaS uses subscription CRDs, maas-default-gateway, models-as-a-service namespace
        echo -e "${BLUE}Checking RHOAI 3.4 MaaS (subscription-based)...${NC}"
        
        local maas_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.kserve.modelsAsService.managementState}' 2>/dev/null)
        
        if [ "$maas_state" = "Managed" ]; then
            MAAS_NAMESPACE="models-as-a-service"
            
            # 3.4 uses maas-default-gateway
            local gateway_host=$(oc get gateway maas-default-gateway -n openshift-ingress -o jsonpath='{.spec.listeners[0].hostname}' 2>/dev/null)
            
            if [ -n "$gateway_host" ]; then
                MAAS_ENDPOINT="$gateway_host"
            else
                local cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
                if [ -n "$cluster_domain" ]; then
                    MAAS_ENDPOINT="maas.${cluster_domain}"
                fi
            fi
            
            if [ -n "$MAAS_ENDPOINT" ]; then
                # Check Tenant status (3.4-only CRD)
                local tenant_ready=$(oc get tenant default-tenant -n models-as-a-service \
                    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
                local tenant_info=""
                [ "$tenant_ready" = "True" ] && tenant_info=" (Tenant: Ready)" || tenant_info=" (Tenant: ${tenant_ready:-pending})"
                echo -e "${GREEN}✓ MaaS endpoint (3.4 subscription-based): $MAAS_ENDPOINT${tenant_info}${NC}"
                return 0
            fi
        else
            echo -e "${YELLOW}MaaS not enabled in RHOAI 3.4${NC}"
            echo "Enable with: modelsAsService.managementState: Managed in DataScienceCluster"
        fi
    elif is_rhoai_33_or_higher; then
        # RHOAI 3.3: MaaS Tech Preview, tier-based, uses inference gateway
        echo -e "${BLUE}Checking RHOAI 3.3 integrated MaaS (tier-based)...${NC}"
        
        local maas_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.kserve.modelsAsService.managementState}' 2>/dev/null)
        
        if [ "$maas_state" = "Managed" ]; then
            MAAS_NAMESPACE="redhat-ods-applications"
            
            local gateway_host=$(oc get gateway openshift-ai-inference -n openshift-ingress -o jsonpath='{.spec.listeners[0].hostname}' 2>/dev/null)
            
            if [ -n "$gateway_host" ]; then
                MAAS_ENDPOINT="$gateway_host"
            else
                local cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
                if [ -n "$cluster_domain" ]; then
                    MAAS_ENDPOINT="inference-gateway.${cluster_domain}"
                fi
            fi
            
            if [ -n "$MAAS_ENDPOINT" ]; then
                echo -e "${GREEN}✓ MaaS endpoint (3.3 tier-based): $MAAS_ENDPOINT${NC}"
                return 0
            fi
        else
            echo -e "${YELLOW}MaaS not enabled in RHOAI 3.3${NC}"
            echo "Enable with: modelsAsService.managementState: Managed in DataScienceCluster"
        fi
    else
        # RHOAI 3.2 and earlier: Check for legacy MaaS namespace
        echo -e "${BLUE}Checking legacy MaaS setup...${NC}"
        
        if oc get namespace maas-api &>/dev/null; then
            MAAS_NAMESPACE="maas-api"
            MAAS_ENDPOINT=$(oc get route maas-api -n maas-api -o jsonpath='{.spec.host}' 2>/dev/null)
            
            if [ -n "$MAAS_ENDPOINT" ]; then
                echo -e "${GREEN}✓ MaaS endpoint (legacy): $MAAS_ENDPOINT${NC}"
                return 0
            fi
        else
            echo -e "${YELLOW}Legacy MaaS namespace not found${NC}"
            echo "Setup with: ./scripts/setup-maas.sh"
        fi
    fi
    
    echo -e "${RED}✗ MaaS endpoint not found${NC}"
    return 1
}

################################################################################
# Dashboard URL (Version-Aware)
################################################################################

# Get Dashboard URL based on RHOAI version
get_dashboard_url() {
    detect_rhoai_version
    
    local dashboard_url=""
    
    if is_rhoai_34_or_higher; then
        # RHOAI 3.4+: Dashboard URL changed to rh-ai (data-science-gateway redirects)
        local cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
        dashboard_url="https://rh-ai.${cluster_domain}"
    elif is_rhoai_33_or_higher; then
        # RHOAI 3.3: data-science-gateway URL format
        local cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
        dashboard_url="https://data-science-gateway.${cluster_domain}"
    else
        # RHOAI 3.2 and earlier: Legacy dashboard URL
        dashboard_url=$(oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='https://{.spec.host}' 2>/dev/null)
        
        if [ -z "$dashboard_url" ]; then
            local cluster_domain=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
            dashboard_url="https://rhods-dashboard-redhat-ods-applications.${cluster_domain}"
        fi
    fi
    
    echo "$dashboard_url"
}

################################################################################
# Feast/Feature Store Configuration (Version-Aware)
################################################################################

# Get the correct FeatureStore CR configuration based on RHOAI version
# RHOAI 3.3 requires additional labels and annotations for UI visibility
get_featurestore_labels() {
    detect_rhoai_version
    
    # Base label required for all versions
    echo "feature-store-ui: enabled"
    
    if is_rhoai_33_or_higher; then
        # RHOAI 3.3+ may require additional labels for dashboard discovery
        echo "opendatahub.io/dashboard: \"true\""
    fi
}

# Check if FeatureStore has correct labels for dashboard visibility
check_featurestore_labels() {
    local namespace="$1"
    local name="$2"
    
    detect_rhoai_version
    
    local labels=$(oc get featurestore "$name" -n "$namespace" -o jsonpath='{.metadata.labels}' 2>/dev/null)
    
    # Check for required label
    if ! echo "$labels" | grep -q "feature-store-ui"; then
        echo -e "${YELLOW}⚠ FeatureStore '$name' is missing 'feature-store-ui: enabled' label${NC}"
        echo "This may prevent it from appearing in the RHOAI dashboard."
        return 1
    fi
    
    return 0
}

# Fix FeatureStore labels for dashboard visibility
fix_featurestore_labels() {
    local namespace="$1"
    local name="$2"
    
    detect_rhoai_version
    
    echo -e "${BLUE}Fixing FeatureStore labels for $name in $namespace...${NC}"
    
    # Add required label
    oc label featurestore "$name" -n "$namespace" feature-store-ui=enabled --overwrite
    
    if is_rhoai_33_or_higher; then
        # Add additional labels for 3.3+
        oc label featurestore "$name" -n "$namespace" opendatahub.io/dashboard=true --overwrite 2>/dev/null || true
    fi
    
    echo -e "${GREEN}✓ Labels updated${NC}"
}

# Check and fix FeatureStore registry configuration
# RHOAI 3.3 requires restAPI: true for dashboard integration
check_featurestore_registry() {
    local namespace="$1"
    local name="$2"
    
    detect_rhoai_version
    
    local rest_api=$(oc get featurestore "$name" -n "$namespace" -o jsonpath='{.spec.services.registry.local.server.restAPI}' 2>/dev/null)
    
    if [ "$rest_api" != "true" ]; then
        echo -e "${YELLOW}⚠ FeatureStore '$name' has restAPI disabled${NC}"
        echo "This prevents the Feature Store from appearing in the RHOAI dashboard."
        return 1
    fi
    
    return 0
}

# Fix FeatureStore registry configuration
fix_featurestore_registry() {
    local namespace="$1"
    local name="$2"
    
    echo -e "${BLUE}Enabling restAPI for FeatureStore $name in $namespace...${NC}"
    
    oc patch featurestore "$name" -n "$namespace" --type=merge -p '{
        "spec": {
            "services": {
                "registry": {
                    "local": {
                        "server": {
                            "restAPI": true
                        }
                    }
                }
            }
        }
    }'
    
    echo -e "${GREEN}✓ Registry restAPI enabled${NC}"
}

# Check whether the Feast RBAC permissions.py (if present) restricts access
# to a namespace that doesn't match where the FeatureStore is actually
# deployed. The RHRolun/banking-feature-store demo (branch: rbac) hardcodes
# prod_namespaces = ["banking"] (a Feast *project* name, not a namespace),
# so NamespaceBasedPolicy denies every DESCRIBE/list call unless the target
# namespace happens to literally be "banking". Symptom: pods are Running,
# labels/restAPI/services are all correct, but the registry returns 403
# ("User is not added into the permitted namespaces") and the FeatureStore
# is silently absent from the dashboard.
check_featurestore_rbac_namespace() {
    local namespace="$1"
    local name="$2"

    local feast_pod
    feast_pod=$(oc get pods -n "$namespace" -o name 2>/dev/null | grep "feast-$name" | head -1 | sed 's|pod/||')
    if [ -z "$feast_pod" ]; then
        return 0  # No pod to check yet; other checks will flag this
    fi

    local perms_file="/feast-data/${name}/feature_repo/permissions.py"
    if ! oc exec -n "$namespace" "$feast_pod" -c registry -- test -f "$perms_file" 2>/dev/null; then
        return 0  # No permissions.py (not using RBAC policy, or different repo layout)
    fi

    local current_value
    current_value=$(oc exec -n "$namespace" "$feast_pod" -c registry -- \
        sh -c "grep -o 'prod_namespaces = \[.*\]' '$perms_file' 2>/dev/null | head -1")

    if [ -n "$current_value" ] && ! echo "$current_value" | grep -q "\"$namespace\""; then
        echo -e "${YELLOW}⚠ permissions.py RBAC namespace mismatch: $current_value (expected \"$namespace\")${NC}"
        echo "  This causes the registry to deny DESCRIBE/list with 'User is not added into the permitted namespaces',"
        echo "  which makes the FeatureStore disappear from the dashboard even though pods are healthy."
        return 1
    fi

    return 0
}

# Fix the Feast RBAC permissions.py namespace mismatch in-place on the
# feast-data PVC (no git fork/push required) and re-apply so it takes effect.
fix_featurestore_rbac_namespace() {
    local namespace="$1"
    local name="$2"

    local feast_pod
    feast_pod=$(oc get pods -n "$namespace" -o name 2>/dev/null | grep "feast-$name" | head -1 | sed 's|pod/||')
    if [ -z "$feast_pod" ]; then
        echo -e "${YELLOW}⚠ No Feast pod found - cannot patch permissions.py${NC}"
        return 1
    fi

    local perms_file="/feast-data/${name}/feature_repo/permissions.py"
    if ! oc exec -n "$namespace" "$feast_pod" -c registry -- test -f "$perms_file" 2>/dev/null; then
        echo -e "${BLUE}No permissions.py found - nothing to patch${NC}"
        return 0
    fi

    echo -e "${BLUE}Patching permissions.py RBAC namespace for $name in $namespace...${NC}"
    oc exec -n "$namespace" "$feast_pod" -c registry -- cp "$perms_file" "${perms_file}.bak" 2>/dev/null

    if oc exec -n "$namespace" "$feast_pod" -c registry -- \
        sed -i "s/prod_namespaces = \[.*\]/prod_namespaces = [\"$namespace\"]/" "$perms_file"; then
        echo -e "${GREEN}✓ permissions.py patched: prod_namespaces = [\"$namespace\"]${NC}"
        echo -e "${BLUE}Re-running feast apply to register the fix...${NC}"
        oc exec -n "$namespace" "$feast_pod" -c registry -- sh -c "cd $(dirname "$perms_file") && feast apply"
    else
        echo -e "${RED}✗ Failed to patch permissions.py${NC}"
        return 1
    fi
}

# Diagnose FeatureStore visibility issues
diagnose_featurestore() {
    local namespace="$1"
    local name="$2"
    
    detect_rhoai_version
    
    echo ""
    echo -e "${CYAN}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║  FeatureStore Diagnostic: $name                               ${NC}"
    echo -e "${CYAN}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    
    echo -e "${BLUE}RHOAI Version:${NC} $RHOAI_VERSION"
    echo ""
    
    # Check if FeatureStore exists
    if ! oc get featurestore "$name" -n "$namespace" &>/dev/null; then
        echo -e "${RED}✗ FeatureStore '$name' not found in namespace '$namespace'${NC}"
        return 1
    fi
    echo -e "${GREEN}✓ FeatureStore exists${NC}"
    
    # Check labels
    local issues=0
    if ! check_featurestore_labels "$namespace" "$name"; then
        issues=$((issues + 1))
    else
        echo -e "${GREEN}✓ Labels are correct${NC}"
    fi
    
    # Check registry configuration
    if ! check_featurestore_registry "$namespace" "$name"; then
        issues=$((issues + 1))
    else
        echo -e "${GREEN}✓ Registry restAPI is enabled${NC}"
    fi
    
    # Check for Feast pod
    local feast_pod=$(oc get pods -n "$namespace" -o name 2>/dev/null | grep "feast-$name" | head -1)
    if [ -z "$feast_pod" ]; then
        echo -e "${YELLOW}⚠ No Feast pod found for '$name'${NC}"
        issues=$((issues + 1))
    else
        local pod_status=$(oc get "$feast_pod" -n "$namespace" -o jsonpath='{.status.phase}' 2>/dev/null)
        if [ "$pod_status" = "Running" ]; then
            echo -e "${GREEN}✓ Feast pod is running${NC}"
        else
            echo -e "${YELLOW}⚠ Feast pod status: $pod_status${NC}"
            issues=$((issues + 1))
        fi
    fi
    
    # Check for services
    local registry_svc=$(oc get svc -n "$namespace" -o name 2>/dev/null | grep "feast-$name-registry" | head -1)
    if [ -z "$registry_svc" ]; then
        echo -e "${YELLOW}⚠ Registry service not found${NC}"
        issues=$((issues + 1))
    else
        echo -e "${GREEN}✓ Registry service exists${NC}"
    fi
    
    local rest_svc=$(oc get svc -n "$namespace" -o name 2>/dev/null | grep "feast-$name-registry-rest" | head -1)
    if [ -z "$rest_svc" ]; then
        echo -e "${YELLOW}⚠ Registry REST service not found (required for dashboard)${NC}"
        issues=$((issues + 1))
    else
        echo -e "${GREEN}✓ Registry REST service exists${NC}"
    fi
    
    # Check RBAC permissions.py namespace mismatch (silent dashboard-visibility killer)
    if ! check_featurestore_rbac_namespace "$namespace" "$name"; then
        issues=$((issues + 1))
    else
        echo -e "${GREEN}✓ RBAC permissions.py namespace matches (or not in use)${NC}"
    fi
    
    # Summary
    echo ""
    if [ $issues -eq 0 ]; then
        echo -e "${GREEN}✓ No issues detected${NC}"
        echo ""
        echo "If FeatureStore still doesn't appear in dashboard:"
        echo "  1. Wait a few minutes for the dashboard to refresh"
        echo "  2. Check namespace permissions in RHOAI dashboard"
        echo "  3. Verify feast apply was run successfully"
    else
        echo -e "${YELLOW}⚠ Found $issues issue(s)${NC}"
        echo ""
        read -p "Would you like to attempt automatic fixes? (y/N): " fix_issues
        if [[ "$fix_issues" =~ ^[Yy]$ ]]; then
            fix_featurestore_labels "$namespace" "$name"
            fix_featurestore_registry "$namespace" "$name"
            fix_featurestore_rbac_namespace "$namespace" "$name"
            echo ""
            echo -e "${GREEN}Fixes applied. Wait a few minutes for changes to take effect.${NC}"
        fi
    fi
    
    return $issues
}

################################################################################
# Istio Version Detection (Service Mesh Operator Aware)
################################################################################

# Get the default Istio version supported by the installed Service Mesh operator.
# SM 3.4.0+ dropped v1.26.x support; latest supported is v1.30.1.
# SM 3.3.x supports v1.26.2.
get_default_istio_version() {
    local sm_csv_name
    sm_csv_name=$(oc get csv -n openshift-operators --no-headers 2>/dev/null \
        | grep "servicemeshoperator3" | head -1 | awk '{print $1}')

    if [ -n "$sm_csv_name" ]; then
        local sm_version="${sm_csv_name##servicemeshoperator3.v}"
        local sm_major_minor="${sm_version%.*}"
        case "$sm_major_minor" in
            3.3) echo "v1.26.2" ;;
            *)   echo "v1.30.1" ;;
        esac
    else
        echo "v1.30.1"
    fi
}

################################################################################
# Model Serving CRD Detection
################################################################################
#
# RHOAI 3.3 Model Serving CR Reference:
#   - LLMInferenceService (v1alpha1): ONLY for llm-d runtime, required for MaaS
#   - InferenceService (v1beta1): All other runtimes (vLLM, OpenVINO, Caikit-TGIS, NIM, etc.)
#
# The CR type is determined by the RUNTIME choice, not the RHOAI version.
# When deploying, the script/user chooses the runtime and uses the appropriate CR.
# See lib/functions/model-deployment.sh for the actual deployment logic.
################################################################################

# Check if llm-d runtime is available on the cluster (LLMInferenceService CRD exists)
is_llmd_available() {
    oc get crd llminferenceservices.serving.kserve.io &>/dev/null
}

# Check if standard KServe is available (InferenceService CRD exists)
is_kserve_available() {
    oc get crd inferenceservices.serving.kserve.io &>/dev/null
}

# List all deployed models (both InferenceService and LLMInferenceService)
# Returns: namespace/name/kind for each deployed model
list_deployed_models() {
    local ns="${1:-}"
    local ns_flag=""
    [ -n "$ns" ] && ns_flag="-n $ns" || ns_flag="-A"
    
    # Get InferenceServices
    if is_kserve_available; then
        oc get inferenceservice $ns_flag -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}/InferenceService{"\n"}{end}' 2>/dev/null
    fi
    
    # Get LLMInferenceServices
    if is_llmd_available; then
        oc get llminferenceservice $ns_flag -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}/LLMInferenceService{"\n"}{end}' 2>/dev/null
    fi
}

################################################################################
# Print RHOAI Environment Info
################################################################################

print_rhoai_info() {
    detect_rhoai_version
    
    echo ""
    echo -e "${CYAN}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║  RHOAI Environment Info                                        ║${NC}"
    echo -e "${CYAN}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  RHOAI Version:    ${GREEN}$RHOAI_VERSION${NC}"
    echo -e "  Major.Minor:      ${GREEN}${RHOAI_MAJOR_VERSION}.${RHOAI_MINOR_VERSION}${NC}"
    
    local dashboard_url=$(get_dashboard_url)
    echo -e "  Dashboard URL:    ${GREEN}$dashboard_url${NC}"
    
    if get_maas_endpoint >/dev/null 2>&1; then
        echo -e "  MaaS Endpoint:    ${GREEN}$MAAS_ENDPOINT${NC}"
    else
        echo -e "  MaaS:             ${YELLOW}Not configured${NC}"
    fi
    
    # Check key components
    local feast_state=$(dsc_component_state feast 2>/dev/null || echo "Unknown")
    local kserve_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.kserve.managementState}' 2>/dev/null || echo "Unknown")
    
    echo ""
    echo -e "  ${BLUE}Component Status:${NC}"
    echo -e "    KServe:         $([ "$kserve_state" = "Managed" ] && echo "${GREEN}$kserve_state${NC}" || echo "${YELLOW}$kserve_state${NC}")"
    echo -e "    Feast:          $([ "$feast_state" = "Managed" ] && echo "${GREEN}$feast_state${NC}" || echo "${YELLOW}$feast_state${NC}")"

    if is_rhoai_35_or_higher; then
        # llamastackoperator was renamed to ogx (OGX Operator) in 3.5
        local ogx_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.ogx.managementState}' 2>/dev/null || echo "Unknown")
        echo -e "    OGX:            $([ "$ogx_state" = "Managed" ] && echo "${GREEN}$ogx_state${NC}" || echo "${YELLOW}$ogx_state${NC}")"

        local mcplifecycle_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.mcplifecycleoperator.managementState}' 2>/dev/null || echo "Unknown")
        echo -e "    MCP Lifecycle:  $([ "$mcplifecycle_state" = "Managed" ] && echo "${GREEN}$mcplifecycle_state${NC}" || echo "${YELLOW}$mcplifecycle_state${NC}")"
    else
        local llamastack_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.llamastackoperator.managementState}' 2>/dev/null || echo "Unknown")
        echo -e "    LlamaStack:     $([ "$llamastack_state" = "Managed" ] && echo "${GREEN}$llamastack_state${NC}" || echo "${YELLOW}$llamastack_state${NC}")"
    fi
    
    if is_rhoai_33_or_higher; then
        # 3.5+: aigateway.modelsAsAService (3.6: same path); 3.3/3.4: kserve.modelsAsService
        local maas_state=$(dsc_component_state maas 2>/dev/null || echo "Unknown")
        local maas_label="MaaS"
        if is_rhoai_34_or_higher; then
            maas_label="MaaS (GA)"
        else
            maas_label="MaaS (TP)"
        fi
        echo -e "    ${maas_label}:       $([ "$maas_state" = "Managed" ] && echo "${GREEN}$maas_state${NC}" || echo "${YELLOW}$maas_state${NC}")"

        if is_rhoai_34_or_higher && [ "$maas_state" = "Managed" ]; then
            # 3.4-specific: check Tenant and CRD status
            local tenant_ready=$(oc get tenant default-tenant -n models-as-a-service \
                -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "N/A")
            echo -e "    MaaS Tenant:    $([ "$tenant_ready" = "True" ] && echo "${GREEN}Ready${NC}" || echo "${YELLOW}${tenant_ready}${NC}")"

            local sub_count=$(oc get maassubscriptions -n models-as-a-service --no-headers 2>/dev/null | wc -l | tr -d ' ')
            echo -e "    Subscriptions:  ${BLUE}${sub_count}${NC}"
        fi

        if is_rhoai_35_or_higher && [ "$maas_state" = "Managed" ]; then
            local telemetry=$(oc get maastenantconfig default-tenant -n models-as-a-service \
                -o jsonpath='{.spec.telemetry.enabled}' 2>/dev/null || echo "N/A")
            echo -e "    Telemetry:      $([ "$telemetry" = "true" ] && echo "${GREEN}Enabled${NC}" || echo "${YELLOW}${telemetry}${NC}")"
        fi
    fi

    local mlflow_state=$(oc get datasciencecluster default-dsc -o jsonpath='{.spec.components.mlflowoperator.managementState}' 2>/dev/null || echo "Unknown")
    echo -e "    MLflow:         $([ "$mlflow_state" = "Managed" ] && echo "${GREEN}$mlflow_state${NC}" || echo "${YELLOW}$mlflow_state${NC}")"
    
    echo ""
}
