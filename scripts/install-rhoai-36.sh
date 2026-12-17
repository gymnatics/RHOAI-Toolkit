#!/bin/bash
################################################################################
# RHOAI 3.6 Installation Script
# Installs Red Hat OpenShift AI 3.6 with all prerequisites
#
# Key changes from 3.5:
#   - DataScienceCluster API is now v3 (datasciencecluster.opendatahub.io/v3);
#     v2 is still served but deprecated. Component moves (see datasciencecluster-v3-36.yaml):
#       dashboard.managementState   -> dashboard.standard.managementState
#       modelregistry               -> aiHub (instancesNamespace, immutable while Managed)
#       feastoperator               -> data.featureStore (+ data.dataRegistry)
#       kserve.modelsAsService      -> aigateway.modelsAsAService
#     Removed: trainingoperator, llamastackoperator, kserve.wva, FMS Guardrails
#   - Status conditions renamed: AIHubReady, DataReady, MaaSPortalAvailable
#   - Channels: stable-3.6 and stable-3.x
#   - RHCL 1.5.1+ required (exactly one Kuadrant CR; higher operator memory); RHCL can
#     fail OPEN when the kuadrant operator starts before its dependencies (setup-maas.sh
#     runs ensure_kuadrant_not_fail_open after the MaaS gateway is Programmed)
#   - Dashboard flags: the external-models flag is frozen (RHAI-151180 rejects the whole
#     patch) and the connection-test flag is removed -- neither is written by this installer
#   - Upgrading an existing 3.5 install: this script refuses unless --upgrade-ack is given
#     and runs the read-only upgrade preflight first (RHAI-12854: the OLM 3.5 -> 3.6
#     upgrade can drop dashboard/feast/modelregistry states to Removed)
#   - OCP support 4.19-4.22 in the bundle index (llm-d needs 4.20+; RHCL 1.5 targets 4.20+)
#
# MaaS TLS (unchanged from 3.4/3.5):
#   - Uses OpenShift service-ca for Authorino TLS (NOT cert-manager Certificate)
#   - Gateway requires annotations: opendatahub.io/managed, authorino-tls-bootstrap
#   - Tenant CR auto-created in models-as-a-service namespace
#
# Reference: https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.6
################################################################################

set -e

# Script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Source utilities
source "$ROOT_DIR/lib/utils/colors.sh" 2>/dev/null || {
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    MAGENTA='\033[0;35m'
    NC='\033[0m'
}
source "$ROOT_DIR/lib/utils/common.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/redis-limitador.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/metallb.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/usage-logging.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/rhcl-install.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/install-common.sh" 2>/dev/null || true
source "$ROOT_DIR/lib/functions/pipeline-server.sh" 2>/dev/null || true
# Upgrade preflight (read-only) -- optional; the script works with or without it
[ -f "$ROOT_DIR/lib/functions/rhoai-upgrade-preflight.sh" ] && source "$ROOT_DIR/lib/functions/rhoai-upgrade-preflight.sh" 2>/dev/null

# Default options
SKIP_PREREQUISITES=false
SKIP_RHCL=false
SKIP_MAAS=false
SKIP_NODE_SCALING=false
SKIP_MAAS_DB=false
ENABLE_LLMD=true
ENABLE_VLLM_MAAS=false
ENABLE_OBSERVABILITY=false
ENABLE_TP_FEATURES=false
ENABLE_USAGE_LOGGING=false
UPGRADE_ACK=false
DEPLOY_GRAFANA=false
POSTGRES_CONNECTION=""
CLUSTER_DOMAIN=""
WAIT_TIMEOUT=600
RHOAI_CHANNEL=""

# Version identity, read by shared functions in install-common.sh
# (check_prerequisites' error/warning text, etc.) so they don't need
# per-version branching for cosmetic differences.
RHOAI_VERSION_LABEL="3.6"
RHOAI_MAX_VALIDATED_OCP="4.22"

# RHOAI 3.5+: MaaS infrastructure namespace changed from redhat-ods-applications
# to redhat-ai-gateway-infra. This namespace hosts maas-api, maas-controller,
# maas-db-config secret, and (optionally) the POC PostgreSQL deployment.
# After DSC reconciliation you can discover it dynamically:
#   oc get maastenantconfig default-tenant -n models-as-a-service \
#     -o jsonpath='{.status.infraNamespace}'
MAAS_INFRA_NS="redhat-ai-gateway-infra"
SETUP_PIPELINES=false
PIPELINE_NAMESPACE=""
SKIP_ADMIN_USER=false
CREATE_ADMIN_USER=""
SETUP_USERS=false
NUM_USERS=5
ADMIN_GROUP="rhods-admins"
USER_GROUP="rhods-users"
USER_PASSWORD="openshift"

################################################################################
# Helper Functions
################################################################################

print_banner() {
    echo ""
    echo -e "${MAGENTA}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║          RHOAI 3.6 Installation Script                         ║${NC}"
    echo -e "${MAGENTA}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --skip-prerequisites    Skip installing NFD, GPU, Kueue, cert-manager operators"
    echo "  --skip-rhcl            Skip RHCL/Kuadrant installation (no MaaS/llm-d auth)"
    echo "  --skip-maas            Skip MaaS configuration"
    echo "  --skip-node-scaling    Skip automatic worker/GPU node scaling"
    echo "  --no-llmd              Don't configure llm-d Gateway"
    echo "  --enable-vllm-maas     Enable vLLM runtime for MaaS (Technology Preview)"
    echo "  --enable-observability Enable MaaS observability dashboard (Technology Preview)"
    echo "  --enable-tp-features  Enable ALL Technology Preview dashboard features"
    echo "                         (Guardrails, Observability, Tracing, Skill Registry, etc.)"
    echo "                         Dashboard flag patches STACK: base, then TP, then observability."
    echo "  --upgrade-ack          Acknowledge running over an existing RHOAI 3.5.x install."
    echo "                         Without it the installer stops after the upgrade preflight."
    echo "  --deploy-grafana      Deploy standalone Grafana with GPU/vLLM dashboards"
    echo "  --enable-usage-logging Enable log-based MaaS usage dashboards (Loki Operator +"
    echo "                         MinIO/S3 + LokiStack; per-request token/user tracking)"
    echo "  --postgres-connection <url>  External PostgreSQL for MaaS (skips POC DB deployment)"
    echo "                         Format: postgresql://user:pass@host:5432/db?sslmode=require"
    echo "  --skip-maas-db         Skip MaaS PostgreSQL setup entirely"
    echo "  --skip-admin-user      Skip creating the htpasswd admin user"
    echo "  --channel <channel>    RHOAI channel (e.g., stable-3.6, stable-3.x). If not specified, will prompt."
    echo "  --domain <domain>      Cluster domain (e.g., cluster.example.com)"
    echo "  --timeout <seconds>    Wait timeout for operators (default: 600)"
    echo ""
    echo "AI Pipelines:"
    echo "  --setup-pipelines      Deploy a pipeline server (DSPA) with built-in MinIO + MariaDB"
    echo "  --pipeline-namespace <ns>  Namespace for pipeline server (default: prompts interactively)"
    echo ""
    echo "User Management:"
    echo "  --setup-users          Create demo users (user1..userN) with htpasswd + groups"
    echo "  --num-users <N>        Number of demo users to create (default: 5, implies --setup-users)"
    echo "  --admin-group <name>   Admin group name (default: rhods-admins). user1 goes here."
    echo "  --user-group <name>    Regular user group name (default: rhods-users). user2+ go here."
    echo "  --user-password <pw>   Password for all demo users (default: openshift)"
    echo ""
    echo "  -h, --help             Show this help message"
    echo ""
    echo "Example:"
    echo "  $0 --domain cluster.example.com"
    echo "  $0 --channel stable-3.6"
    echo "  $0 --channel stable-3.6 --enable-vllm-maas"
    echo "  $0 --channel stable-3.6 --enable-observability"
    echo "  $0 --postgres-connection 'postgresql://maas:secret@rds.example.com:5432/maas?sslmode=require'"
    echo "  $0 --setup-users --num-users 10 --user-password 'demo123'"
}

################################################################################
# RHOAI Channel Selection
################################################################################

select_rhoai_channel() {
    print_step "Fetching available RHOAI channels from cluster..."

    local channels_raw=$(oc get packagemanifest rhods-operator -n openshift-marketplace \
        -o jsonpath='{.status.channels[*].name}' 2>/dev/null)

    if [ -z "$channels_raw" ]; then
        print_warning "Unable to fetch RHOAI channels from cluster"
        # fall back to this script's own version
        print_info "Using default channel: stable-3.6"
        RHOAI_CHANNEL="stable-3.6"
        return 0
    fi

    local default_channel=$(oc get packagemanifest rhods-operator -n openshift-marketplace \
        -o jsonpath='{.status.defaultChannel}' 2>/dev/null)

    local channels=()
    while IFS= read -r channel; do
        [ -n "$channel" ] && channels+=("$channel")
    done < <(echo "$channels_raw" | tr ' ' '\n' | sort -V)

    if [ ${#channels[@]} -eq 0 ]; then
        print_warning "No channels found, using default: stable-3.6"
        RHOAI_CHANNEL="stable-3.6"
        return 0
    fi

    echo ""
    echo -e "${CYAN}Available RHOAI Channels:${NC}"
    echo ""

    local stable_channels=()
    local fast_channels=()
    local other_channels=()

    for channel in "${channels[@]}"; do
        if [[ "$channel" == stable* ]]; then
            stable_channels+=("$channel")
        elif [[ "$channel" == fast* ]]; then
            fast_channels+=("$channel")
        else
            other_channels+=("$channel")
        fi
    done

    local idx=1
    local channel_map=()

    if [ ${#fast_channels[@]} -gt 0 ]; then
        echo -e "${MAGENTA}Fast Channels (Latest/Preview):${NC}"
        for channel in "${fast_channels[@]}"; do
            local marker=""
            [ "$channel" = "$default_channel" ] && marker=" ${GREEN}[default]${NC}"
            echo -e "  ${YELLOW}$idx)${NC} $channel$marker"
            channel_map+=("$channel")
            ((idx++))
        done
        echo ""
    fi

    if [ ${#stable_channels[@]} -gt 0 ]; then
        echo -e "${MAGENTA}Stable Channels:${NC}"
        for channel in "${stable_channels[@]}"; do
            local marker=""
            [ "$channel" = "$default_channel" ] && marker=" ${GREEN}[default]${NC}"
            echo -e "  ${YELLOW}$idx)${NC} $channel$marker"
            channel_map+=("$channel")
            ((idx++))
        done
        echo ""
    fi

    if [ ${#other_channels[@]} -gt 0 ]; then
        echo -e "${MAGENTA}Other Channels:${NC}"
        for channel in "${other_channels[@]}"; do
            local marker=""
            [ "$channel" = "$default_channel" ] && marker=" ${GREEN}[default]${NC}"
            echo -e "  ${YELLOW}$idx)${NC} $channel$marker"
            channel_map+=("$channel")
            ((idx++))
        done
        echo ""
    fi

    echo -e "${CYAN}Channel Types:${NC}"
    echo "  • stable-3.6 : RHOAI 3.6 stream (default for this installer)"
    echo "  • stable-3.x : Rolling 3.x stream (follows the latest 3.x release)"
    echo "  • stable-X.Y : Other version streams (use the matching install script)"
    echo ""

    local default_idx=1
    for i in "${!channel_map[@]}"; do
        if [ "${channel_map[$i]}" = "stable-3.6" ]; then
            default_idx=$((i + 1))
            break
        elif [ "${channel_map[$i]}" = "$default_channel" ] && [ "$default_idx" -eq 1 ]; then
            default_idx=$((i + 1))
        fi
    done

    local max_idx=${#channel_map[@]}
    local choice=""

    while true; do
        read -p "Select channel (1-$max_idx) [default: $default_idx - ${channel_map[$((default_idx - 1))]}]: " choice
        choice=$(echo "$choice" | tr -d '[:space:]')

        if [ -z "$choice" ]; then
            choice=$default_idx
            break
        fi

        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$max_idx" ]; then
            break
        else
            print_error "Invalid selection. Please enter a number between 1 and $max_idx"
        fi
    done

    RHOAI_CHANNEL="${channel_map[$((choice - 1))]}"
    print_success "Selected channel: $RHOAI_CHANNEL"
}

################################################################################
# Installation Functions
################################################################################

################################################################################
# Admin User Creation
################################################################################

# wait_for_api_server() now lives in lib/functions/rhcl-install.sh (shared with
# install-rhoai-35.sh and scripts/setup-maas.sh).

# Retry a command up to N times with API server recovery between attempts

# install_servicemesh_operator(), approve_servicemesh_installplans(),
# approve_rhcl_installplans(), setup_istio_for_kuadrant(), and
# restart_kuadrant_operator() now live in lib/functions/rhcl-install.sh
# (shared with install-rhoai-35.sh and scripts/setup-maas.sh's phase1_rhcl).
#
# install_rhcl_operator(), setup_maas_database(), and configure_maas_tls()
# have been removed: this installer now delegates RHCL + Kuadrant + Istio +
# Gateway + PostgreSQL + Authorino TLS setup to
# "$ROOT_DIR/scripts/setup-maas.sh --called-from-installer --rhoai-version 3.6"
# (phases 1-2 pre-RHOAI, phases 3-5 post-RHOAI) -- see main() below. This
# removes ~350 lines of logic that was previously duplicated (and drifting)
# between the two scripts; setup-maas.sh is now the single source of truth
# for MaaS setup logic (see .cursor/rules/manifests-source-of-truth.mdc).

################################################################################
# MaaS Telemetry Configuration
# configure_maas_telemetry() has been removed: it duplicated setup-maas.sh's
# own patch logic for MaasTenantConfig.spec.telemetry and could drift
# independently. setup-maas.sh's --enable-observability flag (already passed
# through via maas_extra_flags below) now enables MaaS telemetry capture
# itself on RHOAI 3.5+ (incl. 3.6), right alongside configure_dsci_monitoring -- see
# setup-maas.sh's configure_maas_telemetry() (single source of truth per
# manifests-source-of-truth.mdc).
################################################################################

# configure_maas_rate_limiting() has been removed: Redis-for-Limitador setup
# (lib/functions/redis-limitador.sh) is now always requested via the
# `--enable-redis` flag on setup-maas.sh's post-RHOAI call in main() below,
# instead of a separate wrapper function.

install_tempo_operator() {
    print_step "Installing Tempo Operator (required for DSCI monitoring tracing)..."

    if oc get csv -n openshift-tempo-operator 2>/dev/null | grep -q "tempo-operator.*Succeeded"; then
        print_info "Tempo Operator already installed"
        return 0
    fi

    oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-tempo-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-tempo-operator
  namespace: openshift-tempo-operator
spec:
  upgradeStrategy: Default
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: tempo-product
  namespace: openshift-tempo-operator
spec:
  channel: stable
  installPlanApproval: Automatic
  name: tempo-product
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

    print_step "Waiting for Tempo Operator..."
    local elapsed=0
    while [ $elapsed -lt 180 ]; do
        if oc get csv -n openshift-tempo-operator 2>/dev/null | grep -q "tempo-operator.*Succeeded"; then
            print_success "Tempo Operator installed"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done

    print_warning "Tempo Operator not ready after 180s (may still be installing)"
}

install_opentelemetry_operator() {
    print_step "Installing OpenTelemetry Operator (required for DSCI monitoring)..."

    if oc get csv -n openshift-opentelemetry-operator 2>/dev/null | grep -q "opentelemetry-operator.*Succeeded"; then
        print_info "OpenTelemetry Operator already installed"
        return 0
    fi

    oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-opentelemetry-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-opentelemetry-operator
  namespace: openshift-opentelemetry-operator
spec:
  upgradeStrategy: Default
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: opentelemetry-product
  namespace: openshift-opentelemetry-operator
spec:
  channel: stable
  installPlanApproval: Automatic
  name: opentelemetry-product
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

    print_step "Waiting for OpenTelemetry Operator..."
    local elapsed=0
    while [ $elapsed -lt 180 ]; do
        if oc get csv -n openshift-opentelemetry-operator 2>/dev/null | grep -q "opentelemetry-operator.*Succeeded"; then
            print_success "OpenTelemetry Operator installed"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
    done

    print_warning "OpenTelemetry Operator not ready after 180s (may still be installing)"
}

setup_observability_perses() {
    local mon_ns="redhat-ods-monitoring"

    if ! oc get crd perses.perses.dev &>/dev/null 2>&1; then
        print_warning "Perses CRD not found — skipping Perses server setup"
        return 0
    fi

    if oc get pods -n "$mon_ns" -l app.kubernetes.io/managed-by=perses-operator --no-headers 2>/dev/null | grep -q Running; then
        print_info "Perses already running in $mon_ns [SKIP]"
    else
        print_step "Creating Perses server in $mon_ns..."

        oc create sa perses-sa -n "$mon_ns" 2>/dev/null || true
        oc create clusterrolebinding perses-sa-${mon_ns} \
            --clusterrole=system:openshift:scc:nonroot-v2 \
            --serviceaccount=${mon_ns}:perses-sa 2>/dev/null || true

        oc apply -f - <<EOF
apiVersion: perses.dev/v1alpha2
kind: Perses
metadata:
  name: data-science-perses
  namespace: ${mon_ns}
spec:
  serviceAccountName: perses-sa
  config:
    database:
      file:
        case_sensitive: false
        extension: yaml
        folder: /perses
    datasource:
      disable_local: false
      global:
        disable: false
      project:
        disable: false
    ephemeral_dashboard:
      enable: true
      cleanup_interval: 300s
  client:
    kubernetesAuth:
      enable: false
EOF

        print_step "Waiting for Perses pod..."
        local elapsed=0
        while [ $elapsed -lt 90 ]; do
            if oc get pods -n "$mon_ns" -l app.kubernetes.io/managed-by=perses-operator --no-headers 2>/dev/null | grep -q Running; then
                print_success "Perses server running in $mon_ns"
                break
            fi
            sleep 10
            elapsed=$((elapsed + 10))
        done
    fi

    # Bug fix: the Perses Operator creates the Service with a selector that
    # includes 'instance: data-science-perses' but the StatefulSet pod template
    # only has 'app.kubernetes.io/instance: data-science-perses' (with prefix).
    # This mismatch causes zero endpoints → ECONNREFUSED → the RHOAI
    # Observability Dashboard shows "Internal Server Error". Patch the
    # StatefulSet to include the missing label.
    if oc get statefulset data-science-perses -n "$mon_ns" &>/dev/null; then
        local _has_label
        _has_label=$(oc get statefulset data-science-perses -n "$mon_ns" \
            -o jsonpath='{.spec.template.metadata.labels.instance}' 2>/dev/null)
        if [ -z "$_has_label" ]; then
            oc patch statefulset data-science-perses -n "$mon_ns" --type=merge \
                -p '{"spec":{"template":{"metadata":{"labels":{"instance":"data-science-perses"}}}}}' 2>/dev/null && \
                print_success "Patched Perses StatefulSet with missing 'instance' label (Service selector fix)" || true
        fi
    fi

    # NetworkPolicy: allow perses-operator (in openshift-cluster-observability-operator)
    # to sync PersesDashboard and PersesDatasource CRs with the Perses server.
    # Also allow from openshift-operators (fallback) and redhat-ods-monitoring (self).
    # Without this, the operator gets "context deadline exceeded" and all dashboards
    # stay in PersesBackendError state — the RHOAI "Dashboard" menu item never appears.
    oc apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: perses-operator-access
  namespace: ${mon_ns}
  labels:
    app.kubernetes.io/managed-by: rhoai-toolkit
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/managed-by: perses-operator
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: openshift-cluster-observability-operator
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: openshift-operators
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ${mon_ns}
      ports:
        - port: 8080
          protocol: TCP
  policyTypes:
    - Ingress
EOF

    # Configure DSCI monitoring FIRST to trigger the operator's observability
    # cascade (MonitoringStack, ThanosQuerier, Perses datasources, tracing).
    # Without this, DSCI monitoring.metrics stays empty ({}) and the RHOAI
    # "Dashboard" menu item under "Observe & monitor" never appears. This must
    # run BEFORE the PersesDatasource fallback logic below, since RHOAI 3.5's
    # DSC-managed Monitoring component only auto-creates its own default
    # "cluster-prometheus-datasource" PersesDatasource once this is configured.
    # Reference: https://rh-aiservices-bu.github.io/rhoai-maas-guide/modules/main/07-observability.html
    local dsci_metrics
    dsci_metrics=$(oc get dsci default-dsci -o jsonpath='{.spec.monitoring.metrics.replicas}' 2>/dev/null)
    if [ -z "$dsci_metrics" ] || [ "$dsci_metrics" = "null" ]; then
        print_step "Configuring DSCI monitoring (metrics + tracing)..."
        oc patch dsci default-dsci --type=merge -p '{
            "spec": {
                "monitoring": {
                    "namespace": "redhat-ods-monitoring",
                    "metrics": {
                        "replicas": 1,
                        "storage": {
                            "size": "5Gi",
                            "retention": "90d"
                        }
                    },
                    "traces": {
                        "sampleRatio": "0.1",
                        "storage": {
                            "backend": "pv",
                            "retention": "2160h"
                        }
                    }
                }
            }
        }' 2>/dev/null && print_success "DSCI monitoring configured" || \
            print_warning "Could not configure DSCI monitoring"

        oc wait --for=jsonpath='{.status.phase}'=Ready dsci/default-dsci --timeout=120s 2>/dev/null || true
    else
        print_info "DSCI monitoring already configured (replicas=$dsci_metrics)"
    fi

    # RHOAI's Monitoring operator reconciles cluster-prometheus-datasource
    # asynchronously after DSCI is Ready — give it a short window to appear
    # before deciding whether the toolkit needs to create a fallback.
    print_step "Checking for RHOAI-native 'cluster-prometheus-datasource'..."
    local ds_elapsed=0
    while [ $ds_elapsed -lt 60 ]; do
        if oc get persesdatasource cluster-prometheus-datasource -n "$mon_ns" &>/dev/null; then
            break
        fi
        sleep 5
        ds_elapsed=$((ds_elapsed + 5))
    done

    # Perses only allows ONE default datasource per kind. If we also apply our
    # own default PersesDatasource ("monitoring-prometheus-datasource") when
    # RHOAI's native one already exists, whichever is created SECOND gets
    # rejected by the Perses API (400: "cannot be a default PrometheusDatasource
    # because there is already one defined") and stays permanently Degraded —
    # breaking the RHOAI dashboard's Observe & monitor page with
    # "No datasource found for kind 'PrometheusDatasource'".
    # Only fall back to creating our own if RHOAI's native one truly isn't
    # present (e.g. an older RHOAI 3.5.x build that doesn't auto-create it).
    if oc get persesdatasource cluster-prometheus-datasource -n "$mon_ns" &>/dev/null; then
        print_info "RHOAI-native 'cluster-prometheus-datasource' found — skipping toolkit's duplicate datasource to avoid a default-datasource conflict"
    else
        print_info "RHOAI-native datasource not found — falling back to toolkit-managed PersesDatasource"

        if ! oc get configmap prometheus-web-tls-ca -n "$mon_ns" &>/dev/null; then
            oc apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: prometheus-web-tls-ca
  namespace: ${mon_ns}
  annotations:
    service.beta.openshift.io/inject-cabundle: "true"
data: {}
EOF
            print_info "Created service-ca ConfigMap for PersesDatasource"
        fi

        # Create the monitoring-prometheus-datasource-secret that the PersesDatasource
        # references for authenticating to Thanos Querier. Without this secret the
        # datasource stays Degraded and all dashboards fail to sync.
        if ! oc get secret monitoring-prometheus-datasource-secret -n "$mon_ns" &>/dev/null; then
            print_step "Creating Prometheus datasource secret for Perses..."
            local thanos_host
            thanos_host=$(oc get route thanos-querier -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null)
            local ds_token
            ds_token=$(oc create token prometheus-k8s -n openshift-monitoring --duration=87600h 2>/dev/null)
            if [ -n "$ds_token" ] && [ -n "$thanos_host" ]; then
                oc create secret generic monitoring-prometheus-datasource-secret \
                    --from-literal="token=${ds_token}" \
                    --from-literal=host="$thanos_host" \
                    -n "$mon_ns" 2>/dev/null && \
                    print_success "Prometheus datasource secret created" || \
                    print_warning "Could not create Prometheus datasource secret"
            else
                print_warning "Could not create Prometheus datasource secret — token or host unavailable"
            fi
        fi

        oc apply -f "$ROOT_DIR/lib/manifests/monitoring/persesdatasource-monitoring.yaml"
    fi

    print_success "Observability Perses setup complete"
}

# Refuse to run over an existing RHOAI 3.5.x install unless --upgrade-ack is given.
# The OLM 3.5 -> 3.6 upgrade has known hazards (RHAI-12854: dashboard/feast/modelregistry
# states can be dropped to Removed), so the read-only upgrade preflight runs first.
guard_existing_rhoai_35() {
    local csv_ver
    csv_ver=$(oc get csv -n redhat-ods-operator \
        -o jsonpath='{.items[?(@.spec.displayName=="Red Hat OpenShift AI")].spec.version}' 2>/dev/null | head -1)
    case "$csv_ver" in
        3.5.*) ;;
        *) return 0 ;;
    esac

    print_warning "Existing RHOAI $csv_ver detected - running this installer would upgrade it to 3.6"
    if declare -F preflight_rhoai_36_upgrade >/dev/null; then
        preflight_rhoai_36_upgrade || print_warning "Upgrade preflight reported blockers (see above)"
    else
        print_info "Upgrade preflight helper not available (lib/functions/rhoai-upgrade-preflight.sh)"
    fi
    if [ "$UPGRADE_ACK" != true ]; then
        print_error "Refusing to continue over an existing RHOAI 3.5 install without --upgrade-ack"
        print_info "Review the preflight output, then re-run with --upgrade-ack to acknowledge the upgrade risks"
        exit 1
    fi
    print_info "--upgrade-ack given: continuing"
}

create_datasciencecluster() {
    print_step "Creating DataScienceCluster..."

    # Apply DSCInitialization first (controls monitoring, trustedCABundle, applications namespace)
    if ! oc get dscinitialization default-dsci &>/dev/null; then
        print_step "Applying DSCInitialization..."
        oc apply -f "$ROOT_DIR/lib/manifests/rhoai/dscinitialization.yaml"
        oc wait --for=jsonpath='{.status.phase}'=Ready dscinitialization/default-dsci --timeout=120s 2>/dev/null || true
    fi

    if oc get datasciencecluster default-dsc &>/dev/null; then
        print_info "DataScienceCluster already exists"
        return 0
    fi

    # RHOAI 3.6: the DSC CRD must serve v3 before a v3 DSC can be applied (CI race:
    # the CRD appears first, the v3 version is served a little later).
    print_step "Waiting for the DataScienceCluster CRD to serve v3..."
    local v3_elapsed=0
    local v3_served=""
    while [ $v3_elapsed -lt 300 ]; do
        v3_served=$(oc get crd datascienceclusters.datasciencecluster.opendatahub.io \
            -o jsonpath='{.spec.versions[?(@.name=="v3")].served}' 2>/dev/null)
        [ "$v3_served" = "true" ] && break
        sleep 5
        v3_elapsed=$((v3_elapsed + 5))
    done
    if [ "$v3_served" != "true" ]; then
        print_error "DataScienceCluster CRD does not serve v3 after 300s - is the installed operator RHOAI 3.6?"
        print_info "Check: oc get csv -n redhat-ods-operator; oc get subscription rhods-operator -n redhat-ods-operator -o jsonpath='{.spec.channel}'"
        return 1
    fi
    print_success "DataScienceCluster CRD serves v3"

    oc apply -f "$ROOT_DIR/lib/manifests/rhoai/datasciencecluster-v3-36.yaml"

    print_step "Waiting for DataScienceCluster core components..."
    local elapsed=0
    local timeout=300

    while [ $elapsed -lt $timeout ]; do
        local phase=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}' 2>/dev/null)
        if [ "$phase" = "Ready" ]; then
            print_success "DataScienceCluster is fully ready"
            break
        fi
        
        # Check if core components are ready (MaaS/Kueue may need later config steps)
        local dashboard_ready=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="DashboardReady")].status}' 2>/dev/null)
        local kserve_ready=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="KserveReady")].status}' 2>/dev/null)
        
        if [ "$dashboard_ready" = "True" ] && [ "$kserve_ready" = "True" ]; then
            echo ""
            print_success "Core components ready (Dashboard, KServe)"
            local not_ready=$(oc get datasciencecluster default-dsc -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null)
            if [ -n "$not_ready" ]; then
                print_info "Pending (will be configured in later steps): $not_ready"
            fi
            break
        fi
        
        sleep 10
        elapsed=$((elapsed + 10))
        echo -n "."
    done

    if [ $elapsed -ge $timeout ]; then
        echo ""
        print_warning "DataScienceCluster may not be fully ready yet (MaaS/Kueue configured in later steps)"
    fi

    # RHOAI 3.5+: Wait for AIGatewayReady — the ai-gateway-operator + maas-controller
    # must be running before MaaS subscriptions and API keys work.
    # ModelsAsAServiceReady will remain False until gateway+DB+TLS are configured (later steps).
    print_step "Waiting for AIGatewayReady (AI Gateway / MaaS controller)..."
    if oc wait --for=jsonpath='{.status.conditions[?(@.type=="AIGatewayReady")].status}'=True \
        datasciencecluster/default-dsc --timeout=300s 2>/dev/null; then
        print_success "AIGatewayReady is True"
    else
        print_warning "AIGatewayReady did not become True within 300s"
        print_info "This may resolve after MaaS prerequisites (gateway, DB, TLS) are configured"
    fi
}

enable_dashboard_features() {
    print_step "Enabling dashboard features..."

    # Wait for the OdhDashboardConfig to be created by the operator
    print_step "Waiting for OdhDashboardConfig to be available..."
    local elapsed=0
    while [ $elapsed -lt 180 ]; do
        if oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications &>/dev/null; then
            print_success "OdhDashboardConfig is available"
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
        [ $((elapsed % 15)) -eq 0 ] && echo "  Waiting for OdhDashboardConfig... (${elapsed}s elapsed)"
    done

    if ! oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications &>/dev/null; then
        print_warning "OdhDashboardConfig not found after 180s — dashboard flags will not be applied"
        print_info "Apply manually later: oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications ..."
        return 1
    fi

    # Dashboard flags are applied as ordered merge patches from lib/manifests/rhoai/
    # (--patch-file, no inline JSON). The patches STACK:
    #   1. odh-dashboard-config-36-base.yaml          always
    #   2. odh-dashboard-config-36-tp.yaml            with --enable-tp-features
    #   3. odh-dashboard-config-36-observability.yaml with --enable-observability
    #      (--enable-tp-features implies --enable-observability)
    # The external-models flag (frozen, RHAI-151180 rejects the whole patch) and the
    # connection-test flag (removed from the CRD) are never written on 3.6.
    local dash_dir="$ROOT_DIR/lib/manifests/rhoai"
    local patch_files=("$dash_dir/odh-dashboard-config-36-base.yaml")
    if [ "$ENABLE_TP_FEATURES" = true ]; then
        patch_files+=("$dash_dir/odh-dashboard-config-36-tp.yaml")
        print_info "Enabling ALL Technology Preview dashboard features"
    fi
    if [ "$ENABLE_OBSERVABILITY" = true ]; then
        patch_files+=("$dash_dir/odh-dashboard-config-36-observability.yaml")
        print_info "Enabling MaaS observability dashboard (Technology Preview)"
    fi

    local pf patch_ok=true
    for pf in "${patch_files[@]}"; do
        if oc patch odhdashboardconfig odh-dashboard-config \
            -n redhat-ods-applications \
            --type=merge \
            --patch-file "$pf" 2>/dev/null; then
            print_info "Applied $(basename "$pf")"
        else
            patch_ok=false
            print_warning "Could not apply $(basename "$pf")"
            print_info "Apply manually: oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type=merge --patch-file $pf"
        fi
    done

    if [ "$patch_ok" = true ]; then
        # Verify the patch took effect
        local maas_flag=$(oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications \
            -o jsonpath='{.spec.dashboardConfig.modelAsService}' 2>/dev/null)
        if [ "$maas_flag" = "true" ]; then
            print_success "Dashboard features enabled and verified"
        else
            print_warning "Dashboard patch applied but modelAsService not yet set — operator may reconcile"
        fi
    else
        print_warning "Dashboard config patch incomplete (see messages above)"
    fi
}

install_mcp_lifecycle_operator() {
    # In RHOAI 3.5+, the MCP Lifecycle Operator is a first-class DSC component
    # (spec.components.mcplifecycleoperator, same path in the v3 DSC) and is automatically deployed by the
    # RHOAI meta-operator as part of create_datasciencecluster() — unlike 3.4, where
    # it had to be installed manually from kubernetes-sigs as a Developer Preview.
    # This function now just verifies the DSC-managed rollout instead of installing it.
    print_step "Verifying MCP Lifecycle Operator (DSC-managed component, Technology Preview)..."

    local mcp_state ocp_minor
    mcp_state=$(oc get datasciencecluster default-dsc \
        -o jsonpath='{.spec.components.mcplifecycleoperator.managementState}' 2>/dev/null)
    ocp_minor=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null | cut -d. -f1-2)

    # Docs: the MCP Lifecycle Operator requires OpenShift 4.22 or later
    # (Working with the MCP catalog, section 2.3). Enable it only there.
    if [ -z "$ocp_minor" ] || [ "$(printf '%s\n%s\n' "4.22" "$ocp_minor" | sort -V | head -1)" != "4.22" ]; then
        if [ "$mcp_state" = "Managed" ]; then
            print_warning "mcplifecycleoperator is Managed on OpenShift ${ocp_minor:-unknown}; it requires 4.22+. Setting it to Removed."
            oc patch datasciencecluster default-dsc --type=merge \
                -p '{"spec":{"components":{"mcplifecycleoperator":{"managementState":"Removed"}}}}' >/dev/null
        else
            print_info "MCP Lifecycle Operator skipped: requires OpenShift 4.22+ (cluster is ${ocp_minor:-unknown})"
        fi
        return 0
    fi
    if [ "$mcp_state" != "Managed" ]; then
        print_step "Enabling MCP Lifecycle Operator (OpenShift $ocp_minor >= 4.22)..."
        oc patch datasciencecluster default-dsc --type=merge \
            -p '{"spec":{"components":{"mcplifecycleoperator":{"managementState":"Managed"}}}}' >/dev/null || {
            print_warning "Could not enable mcplifecycleoperator"; return 1; }
    fi

    local elapsed=0
    while [ $elapsed -lt 120 ]; do
        if oc get crd mcpservers.mcp.x-k8s.io &>/dev/null; then
            print_success "MCP Lifecycle Operator CRDs are present"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    print_warning "MCP Lifecycle Operator CRDs not detected yet — check: oc get datasciencecluster default-dsc -o yaml"
}

# MCP Catalog prerequisites — the catalog creates MCPServer CRs but does NOT
# auto-create the ServiceAccount, RBAC, or config ConfigMap the server pod needs.
# Call this before deploying from the catalog in any namespace.

# apply_gateway_resources_configmap() has been removed: it's a MaaS-gateway
# concern (the ConfigMap is referenced via maas-default-gateway's
# infrastructure.parametersRef), so it now lives solely in setup-maas.sh's
# phase2_gateway.

# Creates ONLY the non-MaaS "openshift-ai-inference" Gateway, for direct
# model access outside MaaS governance (no auth/rate-limiting). The MaaS
# gateway (maas-default-gateway) is created by setup-maas.sh's phase2_gateway,
# called from main() before this function runs -- see
# .cursor/rules/manifests-source-of-truth.mdc and the sub-plan this refactor
# implements ("openshift-ai-inference gateway creation is NOT a MaaS concern").

################################################################################
# Monitoring Dashboards
################################################################################

# verify_maas_deployment() has been removed: this is now setup-maas.sh's
# phase5_verify() (single source of truth, called via --called-from-installer
# --from-phase 3 in main() below).

################################################################################
# User Management
################################################################################

print_summary() {
    echo ""
    echo -e "${GREEN}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║          RHOAI 3.6 Installation Complete!                      ║${NC}"
    echo -e "${GREEN}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    # RHOAI dashboard URL is rh-ai (data-science-gateway auto-redirects) - unchanged from 3.4
    local dashboard_url=$(oc get route -n redhat-ods-applications -o jsonpath='{.items[?(@.metadata.name=="rh-ai")].spec.host}' 2>/dev/null)
    if [ -z "$dashboard_url" ]; then
        dashboard_url=$(oc get route -n redhat-ods-applications -o jsonpath='{.items[?(@.metadata.name=="data-science-gateway")].spec.host}' 2>/dev/null)
    fi
    if [ -z "$dashboard_url" ]; then
        dashboard_url="rh-ai.apps.${CLUSTER_DOMAIN}"
    fi

    echo -e "${CYAN}Dashboard URL:${NC} https://${dashboard_url}"
    echo -e "${CYAN}Current User:${NC} $(oc whoami 2>/dev/null)"

    local admin_in_htpasswd=false
    if oc get secret htpasswd-secret -n openshift-config &>/dev/null; then
        if oc get secret htpasswd-secret -n openshift-config \
            -o jsonpath='{.data.htpasswd}' 2>/dev/null | base64 -d 2>/dev/null | grep -q "^admin:"; then
            admin_in_htpasswd=true
        fi
    fi

    if [ "$admin_in_htpasswd" = true ]; then
        echo -e "${CYAN}Admin Login:${NC}  admin / R3dh4t1!"
        echo ""
        echo -e "${YELLOW}Post-install:${NC} Log in as 'admin' for MaaS API key generation:"
        echo "  oc login -u admin -p 'R3dh4t1!' $(oc whoami --show-server 2>/dev/null)"
        echo "  To remove kubeadmin, use the toolkit: ./rhoai-toolkit.sh → RHOAI Management → Day 2 Operations"
    else
        echo ""
        echo -e "${YELLOW}Post-install:${NC} No htpasswd admin user was created."
        echo "  To create one later: $0 (re-run and choose Y at the admin user prompt)"
        echo "  Or use: scripts/setup-users.sh to create demo users"
    fi

    if [ "$ENABLE_LLMD" = true ] && [ "$SKIP_RHCL" = false ]; then
        echo -e "${CYAN}MaaS Gateway:${NC} https://maas.apps.${CLUSTER_DOMAIN}"
        echo -e "${CYAN}Inference Gateway:${NC} https://inference-gateway.apps.${CLUSTER_DOMAIN}"
    fi

    echo ""
    echo -e "${GREEN}What's New in 3.6:${NC}"
    echo "  • DataScienceCluster API v3 (dashboard.standard, aiHub, data.featureStore, aigateway.modelsAsAService)"
    echo "  • Status conditions: AIHubReady, DataReady, MaaSPortalAvailable"
    echo "  • RHCL 1.5.1+ required (exactly one Kuadrant CR); watch for Kuadrant MissingDependency (fail-open)"
    echo "  • New TP dashboard flags: skillRegistry, dataRegistry, hardwareProfileDRA, ..."
    echo "  • Removed: FMS Guardrails Orchestrator (use NeMo Guardrails), Training Operator, Llama Stack operator"
    echo "  • Known: Bedrock/Vertex ExternalProvider auth (oauth2/sigv4) broken in 3.6.0 (RHAI-153741)"
    echo ""

    # Show PostgreSQL info
    if oc get secret maas-db-config -n "$MAAS_INFRA_NS" &>/dev/null; then
        if oc get deployment postgres -n "$MAAS_INFRA_NS" &>/dev/null; then
            echo -e "${YELLOW}PostgreSQL:${NC} POC instance in $MAAS_INFRA_NS (NOT for production)"
            echo "  For production: AWS RDS, Crunchy Operator, or Azure Database for PostgreSQL"
        else
            echo -e "${CYAN}PostgreSQL:${NC} External (maas-db-config secret exists)"
        fi
        echo ""
    fi

    echo -e "${YELLOW}MaaS Next Steps (subscription model):${NC}"
    echo "  1. Access dashboard > Settings > verify MaaS is active"
    echo "  2. Deploy a model and publish to MaaS (creates MaaSModelRef)"
    echo "  3. Create a MaaS Subscription (dashboard Settings > Subscriptions)"
    echo "  4. Create a MaaS Authorization Policy (dashboard Settings > Authorization Policies)"
    echo "  5. Generate API keys for users (dashboard or self-service)"
    echo "  6. Verify: oc get maastenantconfig default-tenant -n models-as-a-service"
    echo "  7. Verify: oc get maassubscriptions -n models-as-a-service"
    if [ "$ENABLE_VLLM_MAAS" = true ]; then
        echo "  • vLLM on MaaS is enabled (TP) - deploy models via MaaS with vLLM runtime"
    fi
    if [ "$ENABLE_TP_FEATURES" = true ]; then
        echo "  • ALL Technology Preview features enabled (AutoML, AutoRAG, Guardrails, Observability, etc.)"
    elif [ "$ENABLE_OBSERVABILITY" = true ]; then
        echo "  • MaaS observability dashboard is enabled (TP)"
    fi
    echo ""

    echo -e "${BLUE}Verification commands:${NC}"
    echo "  oc get datasciencecluster"
    echo "  oc get csv -n redhat-ods-operator"
    echo "  oc get hardwareprofiles -n redhat-ods-applications"
    echo "  oc get crd | grep maas.opendatahub.io"
    echo "  oc get maastenantconfig -n models-as-a-service"
    echo "  oc get gateway maas-default-gateway -n openshift-ingress"
    echo "  oc get authorino authorino -n kuadrant-system -o jsonpath='{.spec.listener.tls}'"
    echo ""
}

################################################################################
# Main
################################################################################

main() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --skip-prerequisites)
                SKIP_PREREQUISITES=true
                shift
                ;;
            --skip-rhcl)
                SKIP_RHCL=true
                shift
                ;;
            --skip-node-scaling)
                SKIP_NODE_SCALING=true
                shift
                ;;
            --skip-maas)
                SKIP_MAAS=true
                shift
                ;;
            --no-llmd)
                ENABLE_LLMD=false
                shift
                ;;
            --enable-vllm-maas)
                ENABLE_VLLM_MAAS=true
                shift
                ;;
            --enable-observability)
                ENABLE_OBSERVABILITY=true
                shift
                ;;
            --enable-tp-features)
                ENABLE_TP_FEATURES=true
                ENABLE_OBSERVABILITY=true
                shift
                ;;
            --deploy-grafana)
                DEPLOY_GRAFANA=true
                shift
                ;;
            --upgrade-ack)
                UPGRADE_ACK=true
                shift
                ;;
            --enable-usage-logging)
                ENABLE_USAGE_LOGGING=true
                shift
                ;;
            --postgres-connection)
                POSTGRES_CONNECTION="$2"
                shift 2
                ;;
            --skip-maas-db)
                SKIP_MAAS_DB=true
                shift
                ;;
            --skip-admin-user)
                SKIP_ADMIN_USER=true
                shift
                ;;
            --channel)
                RHOAI_CHANNEL="$2"
                shift 2
                ;;
            --domain)
                CLUSTER_DOMAIN="$2"
                shift 2
                ;;
            --timeout)
                WAIT_TIMEOUT="$2"
                shift 2
                ;;
            --setup-pipelines)
                SETUP_PIPELINES=true
                shift
                ;;
            --pipeline-namespace)
                SETUP_PIPELINES=true
                PIPELINE_NAMESPACE="$2"
                shift 2
                ;;
            --setup-users)
                SETUP_USERS=true
                shift
                ;;
            --num-users)
                SETUP_USERS=true
                NUM_USERS="$2"
                shift 2
                ;;
            --admin-group)
                ADMIN_GROUP="$2"
                shift 2
                ;;
            --user-group)
                USER_GROUP="$2"
                shift 2
                ;;
            --user-password)
                USER_PASSWORD="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                print_error "Unknown option: $1"
                usage
                exit 1
                ;;
        esac
    done

    print_banner
    check_prerequisites
    get_cluster_domain
    guard_existing_rhoai_35

    if [ "$SKIP_ADMIN_USER" = true ]; then
        print_info "Skipping admin user creation (--skip-admin-user)"
    elif [ "$CREATE_ADMIN_USER" = "yes" ]; then
        create_admin_user
    else
        echo ""
        echo -e "${CYAN}Would you like to create an htpasswd admin user?${NC}"
        echo -e "  This creates user ${YELLOW}'admin'${NC} with password ${YELLOW}'R3dh4t1!'${NC} and cluster-admin role."
        echo -e "  You can skip this if you already have an identity provider configured."
        echo ""
        read -p "Create admin user? (Y/n): " admin_choice
        admin_choice=${admin_choice:-Y}
        if [[ "$admin_choice" =~ ^[Yy]$ ]]; then
            create_admin_user
        else
            print_info "Skipping admin user creation"
        fi
    fi

    if [ "$SKIP_NODE_SCALING" = false ]; then
        scale_cluster_nodes
    else
        print_info "Skipping node scaling (--skip-node-scaling)"
    fi

    if [ "$SKIP_PREREQUISITES" = false ]; then
        install_nfd_operator
        install_gpu_operator
        install_kueue_operator
        install_certmanager_operator

        if [ "$ENABLE_LLMD" = true ]; then
            install_lws_operator
        fi
    fi

    if [ "$SKIP_RHCL" = false ] && [ "$SKIP_MAAS" = false ]; then
        # Ensure the shared gateway TLS secret exists before delegating gateway
        # creation to setup-maas.sh's phase2_gateway, which prefers it when present.
        create_gateway_tls_secret
        "$ROOT_DIR/scripts/setup-maas.sh" --called-from-installer --rhoai-version 3.6 --from-phase 1 --to-phase 2
        create_inference_gateway
    elif [ "$SKIP_RHCL" = false ]; then
        "$ROOT_DIR/scripts/setup-maas.sh" --called-from-installer --rhoai-version 3.6 --from-phase 1 --to-phase 1
    else
        print_info "Skipping RHCL/MaaS (--skip-rhcl or --skip-maas)"
    fi

    enable_user_workload_monitoring

    install_rhoai_operator
    create_datasciencecluster

    enable_dashboard_features
    install_mcp_lifecycle_operator
    create_hardware_profile
    create_mlflow_server

    # MaaS DB + DSC flags + verify - must run after RHCL and gateway are created.
    # DB secret must exist BEFORE modelsAsService becomes Managed (or restart maas-api after).
    # Delegates to setup-maas.sh (phases 3-5: PostgreSQL, DSC flags, verify) -- the
    # single source of truth for MaaS setup logic (manifests-source-of-truth.mdc).
    if [ "$SKIP_RHCL" = false ] && [ "$SKIP_MAAS" = false ]; then
        local maas_from_phase=3
        if [ "$SKIP_MAAS_DB" = true ]; then
            print_info "Skipping MaaS DB setup (--skip-maas-db)"
            maas_from_phase=4
        fi

        local maas_extra_flags=()
        [ "$ENABLE_OBSERVABILITY" = true ] && maas_extra_flags+=(--enable-observability)
        [ "$ENABLE_USAGE_LOGGING" = true ] && maas_extra_flags+=(--enable-usage-logging)
        [ -n "$POSTGRES_CONNECTION" ] && maas_extra_flags+=(--postgres-connection "$POSTGRES_CONNECTION")

        "$ROOT_DIR/scripts/setup-maas.sh" --called-from-installer --rhoai-version 3.6 \
            --from-phase "$maas_from_phase" --enable-redis "${maas_extra_flags[@]}"

        # RHCL 1.5 can fail OPEN (Kuadrant MissingDependency). setup-maas.sh already runs
        # ensure_kuadrant_not_fail_open after the gateway is Programmed; re-check here as a
        # safety net when the helper is available (it lives in lib/functions/rhcl-install.sh).
        if declare -F ensure_kuadrant_not_fail_open >/dev/null; then
            ensure_kuadrant_not_fail_open || print_warning "Kuadrant fail-open check reported a problem (see above)"
        fi

        if [ "$SKIP_MAAS_DB" = true ] && ! oc get secret maas-db-config -n "$MAAS_INFRA_NS" &>/dev/null; then
            print_warning "maas-db-config secret not found in $MAAS_INFRA_NS — MaaS Tenant will show Degraded"
            print_info "Create it with: oc create secret generic maas-db-config \\"
            print_info "  --from-literal=DB_CONNECTION_URL='postgresql://user:pass@host:5432/db?sslmode=require' \\"
            print_info "  -n $MAAS_INFRA_NS"
        fi

        # MaaS telemetry (if ENABLE_OBSERVABILITY) is now enabled by setup-maas.sh
        # itself above, via the --enable-observability flag in maas_extra_flags --
        # see setup-maas.sh's configure_maas_telemetry().
    fi

    # Observability stack — Tempo + OpenTelemetry + COO + UIPlugins + Perses
    # Tempo and OpenTelemetry are required by the DSCI Monitoring controller.
    # Without them, the DSCI cannot provision MonitoringStack/ThanosQuerier/tracing,
    # and the RHOAI "Dashboard" menu item never appears.
    install_tempo_operator
    install_opentelemetry_operator
    install_coo_operator
    setup_observability_uiplugins
    setup_observability_perses
    create_thanos_proxy_secret

    # Native Observe tab dashboards (zero-dependency, always deployed)
    deploy_observe_dashboards

    # Standalone Grafana instance (optional, controlled by --deploy-grafana)
    if [ "${DEPLOY_GRAFANA:-false}" = true ]; then
        deploy_grafana_monitoring
    fi

    # Gateway telemetry (MaaS usage metrics) is optional
    if [ "$ENABLE_OBSERVABILITY" = true ]; then
        configure_gateway_telemetry
    fi

    # Log-based MaaS usage dashboards (RHOAI 3.5+ only, optional -- Loki Operator
    # + MinIO/S3 + LokiStack). Provides per-request token consumption, user
    # attribution, and subscription tracking, distinct from the Prometheus-based
    # gateway telemetry above (which aggregates rather than tracking per-call).
    if [ "$ENABLE_USAGE_LOGGING" = true ]; then
        setup_maas_usage_logging
    fi

    if [ "$SETUP_PIPELINES" = true ]; then
        setup_pipeline_server "$PIPELINE_NAMESPACE"
    fi

    if [ "$SETUP_USERS" = true ]; then
        setup_demo_users "$NUM_USERS" "$ADMIN_GROUP" "$USER_GROUP" "$USER_PASSWORD"
    fi

    print_summary
}

# Only run main when executed directly, not when sourced
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
    exit 0
fi
