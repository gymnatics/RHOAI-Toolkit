#!/bin/bash
################################################################################
# Operator installation functions
################################################################################

# Source required utilities
# Use a local variable to avoid overwriting caller's SCRIPT_DIR
_OPERATORS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$_OPERATORS_LIB_DIR/lib/utils/colors.sh"
source "$_OPERATORS_LIB_DIR/lib/utils/common.sh"
source "$_OPERATORS_LIB_DIR/lib/functions/dcgm-exporter.sh"

# Install NFD Operator
install_nfd_operator() {
    print_header "Installing Node Feature Discovery Operator"
    
    # Check if already installed
    if check_operator_installed "nfd" "openshift-nfd"; then
        print_success "NFD Operator already installed"
        return 0
    fi
    
    # Apply operator manifest
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/nfd-operator.yaml" "NFD Operator"
    
    # Wait for operator to be ready
    wait_for_operator_ready "nfd" "openshift-nfd"
    
    # Create NFD instance if not exists
    if ! oc get nodefeaturediscovery nfd-instance -n openshift-nfd &>/dev/null; then
        print_step "Creating NFD instance..."
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/nfd-instance.yaml" "NFD instance"
        print_success "NFD instance created"
    else
        print_success "NFD instance already exists"
    fi
    
    print_success "NFD operator installation complete"
}

# Install GPU Operator
install_gpu_operator() {
    print_header "Installing NVIDIA GPU Operator"
    
    # Check if already installed
    if check_operator_installed "gpu-operator-certified" "nvidia-gpu-operator"; then
        print_success "GPU Operator already installed"
    else
        # Apply operator manifest
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/gpu-operator.yaml" "GPU Operator"
        
        # Wait for operator to be ready
        print_step "Waiting for GPU operator to be ready..."
        sleep 10
        
        until oc get crd clusterpolicies.nvidia.com &>/dev/null; do
            echo "Waiting for GPU operator CRD to be available..."
            sleep 5
        done
    fi
    
    # Check if GPU nodes exist before creating ClusterPolicy
    local gpu_nodes=$(oc get nodes -l feature.node.kubernetes.io/pci-10de.present=true --no-headers 2>/dev/null | wc -l | tr -d ' ')
    
    if ! oc get clusterpolicy gpu-cluster-policy &>/dev/null; then
        if [ "$gpu_nodes" -gt 0 ]; then
            print_step "GPU nodes detected, creating GPU ClusterPolicy..."
            apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/gpu-clusterpolicy.yaml" "GPU ClusterPolicy"
            print_success "GPU ClusterPolicy created"
            ensure_dcgm_exporter_pin || true
        else
            print_warning "No GPU nodes detected yet"
            print_info "GPU ClusterPolicy will be created when GPU nodes are added"
            print_info "To create it manually later, run:"
            echo "  oc apply -f $_OPERATORS_LIB_DIR/lib/manifests/operators/gpu-clusterpolicy.yaml"
            echo ""
            print_info "Or the ClusterPolicy will be auto-created when you run:"
            echo "  ./scripts/create-gpu-machineset.sh"
        fi
    else
        print_success "GPU ClusterPolicy already exists"
        ensure_dcgm_exporter_pin || true
    fi
    
    print_success "GPU operator installation complete"
}

# Install RHCL Operator
install_rhcl_operator() {
    print_header "Installing RHCL (Red Hat Connectivity Link) Operator"
    
    # Ensure namespace exists
    ensure_namespace "kuadrant-system"
    
    # Check if already installed
    if check_operator_installed "rhcl-operator" "kuadrant-system"; then
        print_success "RHCL Operator already installed"
        
        # Check if Kuadrant instance exists
        if oc get kuadrant kuadrant -n kuadrant-system &>/dev/null; then
            print_success "Kuadrant instance already exists"
            
            # Still need to wait for Authorino service
            wait_for_authorino_service
            configure_authorino_tls
            return 0
        fi
    else
        # Apply operator manifest
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/rhcl/rhcl-operator.yaml" "RHCL Operator"
        
        # Wait for operator to be ready
        print_step "Waiting for RHCL operator to be ready (this may take 2-3 minutes)..."
        sleep 30
        
        local timeout=300
        local elapsed=0
        until oc get crd kuadrants.kuadrant.io &>/dev/null; do
            if [ $elapsed -ge $timeout ]; then
                print_warning "Timeout waiting for RHCL operator CRDs (continuing anyway)"
                break
            fi
            echo "Waiting for Kuadrant CRD... (${elapsed}s elapsed)"
            sleep 10
            elapsed=$((elapsed + 10))
        done
        
        print_success "RHCL Operator is ready"
    fi
    
    # Create Kuadrant instance if not exists
    if oc get kuadrant kuadrant -n kuadrant-system &>/dev/null; then
        print_success "Kuadrant instance already exists"
    else
        print_step "Creating Kuadrant instance..."
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/rhcl/kuadrant-instance.yaml" "Kuadrant instance"
        print_success "Kuadrant instance created"
    fi
    
    # Wait for Authorino service
    wait_for_authorino_service
    
    # Configure Authorino with TLS
    configure_authorino_tls
    
    print_success "RHCL operator installation complete (enables llm-d serving runtime)"
}

# Install Leader Worker Set (LWS) Operator
install_lws_operator() {
    print_header "Installing Leader Worker Set (LWS) Operator"
    
    # LWS requires its own namespace (doesn't support AllNamespaces mode)
    local lws_namespace="openshift-lws-operator"
    
    # Check if already installed
    if oc get csv -n "$lws_namespace" 2>/dev/null | grep -q leader-worker-set; then
        print_success "LWS Operator already installed"
        return 0
    fi
    
    print_step "Creating LWS namespace..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/lws-namespace.yaml" "LWS namespace"
    
    # Clean up any duplicate OperatorGroups (prevents "Multiple OperatorGroup" error)
    print_step "Ensuring clean OperatorGroup configuration..."
    local existing_ogs=$(oc get operatorgroup -n "$lws_namespace" -o name 2>/dev/null | wc -l)
    if [ "$existing_ogs" -gt 1 ]; then
        print_step "Removing duplicate OperatorGroups..."
        oc delete operatorgroup --all -n "$lws_namespace"
        sleep 2
    fi
    
    # Create OperatorGroup (name matches namespace to avoid conflicts)
    print_step "Creating OperatorGroup..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/lws-operatorgroup.yaml" "LWS OperatorGroup"
    
    print_step "Installing LWS Operator subscription..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/lws-subscription.yaml" "LWS Subscription"
    
    # Wait for operator to be ready
    print_step "Waiting for LWS operator to be ready..."
    local timeout=180
    local elapsed=0
    until oc get csv -n "$lws_namespace" 2>/dev/null | grep -q "leader-worker-set.*Succeeded"; do
        if [ $elapsed -ge $timeout ]; then
            print_warning "LWS operator not ready yet (continuing anyway)"
            return 1
        fi
        echo "Waiting for LWS operator... (${elapsed}s elapsed)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    print_success "LWS operator installation complete"
}

# Install cert-manager Operator (required by Kueue)
install_certmanager_operator() {
    print_header "Installing cert-manager Operator"
    
    local cm_namespace="cert-manager-operator"
    
    # Check if already installed
    if check_operator_installed "cert-manager-operator" "$cm_namespace"; then
        print_success "cert-manager Operator already installed"
        return 0
    fi
    
    print_step "Creating cert-manager-operator namespace..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/certmanager-namespace.yaml" "cert-manager namespace"
    
    # Check for existing OperatorGroup
    local existing_ogs=$(oc get operatorgroup -n "$cm_namespace" -o name 2>/dev/null | wc -l)
    if [ "$existing_ogs" -eq 0 ]; then
        print_step "Creating OperatorGroup..."
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/certmanager-operatorgroup.yaml" "cert-manager OperatorGroup"
    fi
    
    print_step "Installing cert-manager Operator subscription..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/certmanager-subscription.yaml" "cert-manager Subscription"
    
    # Wait for operator to be ready
    print_step "Waiting for cert-manager operator to be ready..."
    local timeout=180
    local elapsed=0
    until oc get csv -n "$cm_namespace" 2>/dev/null | grep -q "cert-manager-operator.*Succeeded"; do
        if [ $elapsed -ge $timeout ]; then
            print_warning "cert-manager operator not ready yet (continuing anyway)"
            return 1
        fi
        echo "Waiting for cert-manager operator... (${elapsed}s elapsed)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    print_success "cert-manager operator installation complete"
}

# Install Kueue Operator
install_kueue_operator() {
    print_header "Installing Kueue Operator"
    
    # Check if already installed
    if check_operator_installed "kueue-operator" "openshift-operators"; then
        print_success "Kueue Operator already installed"
        return 0
    fi
    
    # Ensure cert-manager is installed first (required dependency)
    print_step "Checking cert-manager dependency..."
    if ! check_operator_installed "cert-manager-operator" "cert-manager-operator"; then
        print_step "cert-manager not found, installing..."
        install_certmanager_operator
    else
        print_success "cert-manager already installed"
    fi
    
    # Clean up any duplicate Kueue subscriptions
    print_step "Checking for duplicate Kueue subscriptions..."
    if oc get subscription kueue-operator -n openshift-kueue-system &>/dev/null; then
        print_step "Removing duplicate Kueue subscription in openshift-kueue-system..."
        oc delete subscription kueue-operator -n openshift-kueue-system 2>/dev/null || true
        oc delete csv -n openshift-kueue-system -l operators.coreos.com/kueue-operator.openshift-kueue-system 2>/dev/null || true
    fi
    
    print_step "Installing Kueue Operator..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/kueue-subscription.yaml" "Kueue Subscription"
    
    # Wait for operator to be ready
    print_step "Waiting for Kueue operator to be ready..."
    local timeout=180
    local elapsed=0
    until oc get csv -n openshift-operators 2>/dev/null | grep -q "kueue-operator.*Succeeded"; do
        if [ $elapsed -ge $timeout ]; then
            print_warning "Kueue operator not ready yet (continuing anyway)"
            return 1
        fi
        echo "Waiting for Kueue operator... (${elapsed}s elapsed)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    print_success "Kueue operator installation complete"
}

# Wait for Authorino service to be created
wait_for_authorino_service() {
    print_step "Waiting for Kuadrant components to be ready..."
    
    local auth_timeout=120
    local auth_elapsed=0
    local restart_attempted=false
    
    until oc get svc/authorino-authorino-authorization -n kuadrant-system &>/dev/null; do
        if [ $auth_elapsed -ge $auth_timeout ]; then
            # On fresh clusters, CRD registration may not be complete
            # Restart Kuadrant operator to trigger reconciliation
            if [ "$restart_attempted" = false ]; then
                print_warning "Authorino service not ready yet"
                print_step "Applying fix for fresh cluster CRD registration issue..."
                print_step "Restarting Kuadrant operator to trigger reconciliation..."
                
                # Find and restart the kuadrant operator pod
                local operator_pod=$(oc get pods -n kuadrant-system -l control-plane=controller-manager -o name 2>/dev/null | grep kuadrant-operator | head -n 1)
                if [ -n "$operator_pod" ]; then
                    oc delete "$operator_pod" -n kuadrant-system &>/dev/null
                    print_step "Kuadrant operator restarted, waiting for reconciliation..."
                    sleep 30
                    restart_attempted=true
                    auth_timeout=180  # Extend timeout after restart
                    auth_elapsed=0     # Reset counter
                else
                    print_warning "Could not find Kuadrant operator pod (continuing anyway)"
                    return 1
                fi
            else
                print_warning "Authorino service still not ready after restart (continuing anyway)"
                return 1
            fi
        else
            echo "Waiting for Authorino service... (${auth_elapsed}s elapsed)"
            sleep 10
            auth_elapsed=$((auth_elapsed + 10))
        fi
    done
    
    print_success "Kuadrant is ready"
    return 0
}

# Configure Authorino with TLS
configure_authorino_tls() {
    print_step "Configuring Authorino with TLS..."
    
    # Create the TLS certificate BEFORE applying Authorino CR to avoid deadlock:
    # Authorino needs the cert to start, but the service annotation approach needs
    # Authorino's service to exist first (which requires Authorino to be running).
    if ! oc get secret authorino-server-cert -n kuadrant-system &>/dev/null; then
        print_step "Creating Authorino TLS certificate via cert-manager..."
        # Reuses the same manifest as setup-maas.sh's RHOAI 3.3 fallback path
        # (byte-identical content -- this is the same generic Kuadrant/Authorino
        # self-signed cert bootstrap, not actually 3.3-specific despite the name).
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/rhcl/authorino-server-cert-33.yaml" "Authorino TLS certificate"
        
        # Wait for cert-manager to issue the certificate
        local cert_wait=0
        while [ $cert_wait -lt 30 ]; do
            if oc get secret authorino-server-cert -n kuadrant-system &>/dev/null; then
                print_success "Authorino TLS certificate created"
                break
            fi
            sleep 3
            cert_wait=$((cert_wait + 3))
        done
    else
        print_info "Authorino TLS secret already exists"
    fi
    
    # Apply the Authorino CR with TLS enabled
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/rhcl/authorino-tls.yaml" "Authorino TLS configuration"
    
    # Annotate the service if it exists (for cert rotation via OpenShift serving-cert)
    if oc get svc/authorino-authorino-authorization -n kuadrant-system &>/dev/null; then
        oc annotate svc/authorino-authorino-authorization \
            service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert \
            -n kuadrant-system --overwrite 2>/dev/null || true
    fi
    
    print_success "Authorino configured with TLS"
}


################################################################################
# Red Hat OpenShift Dev Spaces (used by demo/devspaces-claude-demo)
################################################################################

# discover_devspaces: find an existing Dev Spaces install anywhere in the cluster.
# Sets: DEVSPACES_SUB_EXISTS (true|false), DEVSPACES_SUB_MANAGED (true|false: toolkit-created Subscription),
#       DEVSPACES_NS, DEVSPACES_CHECLUSTER (name), DEVSPACES_CHE_MANAGED (true|false),
#       DEVSPACES_VERSION (major.minor of the installed CSV, may be empty), DEVSPACES_HOST (https URL, may be empty),
#       DEVSPACES_USER_NS_TEMPLATE (spec.devEnvironments.defaultNamespace.template, default <username>-devspaces)
# Always discovers via `oc get checluster -A`: the CheCluster may live in a non-standard namespace.
discover_devspaces() {
    DEVSPACES_SUB_EXISTS=false; DEVSPACES_SUB_MANAGED=false
    DEVSPACES_NS=""; DEVSPACES_CHECLUSTER=""; DEVSPACES_CHE_MANAGED=false
    DEVSPACES_VERSION=""; DEVSPACES_HOST=""; DEVSPACES_USER_NS_TEMPLATE="<username>-devspaces"

    local sub che csv
    sub=$(oc get subscription.operators.coreos.com -A -o json 2>/dev/null \
        | jq -c '[.items[] | select(.spec.name == "devspaces")] | .[0] // empty' 2>/dev/null || true)
    if [ -n "$sub" ]; then
        DEVSPACES_SUB_EXISTS=true
        [ "$(echo "$sub" | jq -r '.metadata.labels["rhoai-toolkit.io/created-by"] // ""')" = "devspaces-claude-demo" ] \
            && DEVSPACES_SUB_MANAGED=true
    fi

    che=$(oc get checluster.org.eclipse.che -A -o json 2>/dev/null | jq -c '.items[0] // empty' 2>/dev/null || true)
    if [ -n "$che" ]; then
        DEVSPACES_NS=$(echo "$che" | jq -r '.metadata.namespace')
        DEVSPACES_CHECLUSTER=$(echo "$che" | jq -r '.metadata.name')
        [ "$(echo "$che" | jq -r '.metadata.labels["rhoai-toolkit.io/created-by"] // ""')" = "devspaces-claude-demo" ] \
            && DEVSPACES_CHE_MANAGED=true
        DEVSPACES_HOST=$(echo "$che" | jq -r '.status.cheURL // ""')
        DEVSPACES_USER_NS_TEMPLATE=$(echo "$che" | jq -r '.spec.devEnvironments.defaultNamespace.template // "<username>-devspaces"')
    fi

    csv=$(oc get csv -A -o json 2>/dev/null \
        | jq -r '[.items[] | select(.metadata.name | startswith("devspacesoperator."))][0].spec.version // empty' 2>/dev/null || true)
    [ -n "$csv" ] && DEVSPACES_VERSION=$(echo "$csv" | cut -d. -f1-2)
    return 0
}

# install_devspaces_operator: install Dev Spaces (Subscription + CheCluster) unless one already exists.
# Existing Subscription or CheCluster: reuse, patch nothing. Everything created carries
#   app.kubernetes.io/managed-by=rhoai-toolkit, rhoai-toolkit.io/created-by=devspaces-claude-demo
# Afterwards DEVSPACES_* are set (see discover_devspaces).
# Shared-InstallPlan approval (TRK-026) is detected by check_pending_installplan in lib/utils/common.sh,
# which wait_for_operator_ready calls. This waits for the Dev Spaces plan to appear so the problem is
# reported within seconds instead of after the first wait interval. DEVSPACES_APPROVE_INSTALLPLAN=true
# (or OLM_APPROVE_SHARED_INSTALLPLAN=true) approves it after the bundled CSVs are printed.
_devspaces_check_installplan_approval() {
    local waited=0
    local approve="${DEVSPACES_APPROVE_INSTALLPLAN:-${OLM_APPROVE_SHARED_INSTALLPLAN:-false}}"
    while [ $waited -lt 120 ]; do
        oc get csv -n openshift-operators 2>/dev/null | grep devspaces | grep -q Succeeded && return 0
        if [ -n "$(oc get subscription devspaces -n openshift-operators -o jsonpath='{.status.installPlanRef.name}' 2>/dev/null)" ]; then
            OLM_APPROVE_SHARED_INSTALLPLAN="$approve" check_pending_installplan devspaces openshift-operators
            return $?
        fi
        sleep 10; waited=$((waited + 10))
    done
    return 0
}

install_devspaces_operator() {
    print_header "Dev Spaces operator"
    discover_devspaces

    if [ "$DEVSPACES_SUB_EXISTS" = true ] || [ -n "$DEVSPACES_CHECLUSTER" ]; then
        print_success "Dev Spaces already present (Subscription: $DEVSPACES_SUB_EXISTS, CheCluster: ${DEVSPACES_NS:-none}/${DEVSPACES_CHECLUSTER:-none}); reusing, patching nothing"
    else
        local channel
        channel=$(get_operator_channel devspaces stable)
        if [ -z "$channel" ]; then
            print_error "Package manifest 'devspaces' not found in openshift-marketplace (is redhat-operators enabled?)"
            return 1
        fi
        print_step "Subscribing to Dev Spaces (channel: $channel)..."
        export DEVSPACES_CHANNEL="$channel"
        if ! envsubst '${DEVSPACES_CHANNEL}' < "$_OPERATORS_LIB_DIR/lib/manifests/operators/devspaces-subscription.yaml.tmpl" | oc apply -f -; then
            print_error "Failed to apply the Dev Spaces Subscription"
            return 1
        fi
        _devspaces_check_installplan_approval || return 1
        wait_for_operator_ready devspaces openshift-operators 600 || return 1
    fi

    if [ -z "$DEVSPACES_CHECLUSTER" ]; then
        # Wait for the CheCluster CRD (operator just installed) before applying the instance
        local elapsed=0
        until oc get crd checlusters.org.eclipse.che &>/dev/null; do
            if [ $elapsed -ge 300 ]; then
                print_error "CRD checlusters.org.eclipse.che not available"
                return 1
            fi
            sleep 10; elapsed=$((elapsed + 10))
        done
        print_step "Creating CheCluster devspaces in openshift-devspaces..."
        oc apply -k "$_OPERATORS_LIB_DIR/lib/manifests/devspaces" || return 1
    fi

    discover_devspaces
    local waited=0 phase=""
    while [ $waited -lt 900 ]; do
        phase=$(oc get checluster "$DEVSPACES_CHECLUSTER" -n "$DEVSPACES_NS" -o jsonpath='{.status.chePhase}' 2>/dev/null || true)
        [ "$phase" = "Active" ] && break
        echo "Waiting for CheCluster $DEVSPACES_NS/$DEVSPACES_CHECLUSTER (phase='${phase:-<none>}', ${waited}s elapsed)"
        sleep 10; waited=$((waited + 10))
    done
    if [ "$phase" != "Active" ]; then
        print_warning "CheCluster not Active after 900s: oc describe checluster -n $DEVSPACES_NS"
        return 1
    fi
    discover_devspaces
    print_success "Dev Spaces Active at ${DEVSPACES_HOST:-<url pending>} (version ${DEVSPACES_VERSION:-unknown})"
}

# install_lightspeed_operator: install the OpenShift Lightspeed operator (own namespace + OperatorGroup,
# Subscription on the redhat-operators catalog) unless its CSV already reports Succeeded.
# NOTE: this adds the Lightspeed console plugin to the web console for every user on the cluster.
# Manifests: lib/manifests/operators/lightspeed-{namespace,operatorgroup}.yaml, lightspeed-subscription.yaml.tmpl
install_lightspeed_operator() {
    print_header "OpenShift Lightspeed operator"
    local ns="openshift-lightspeed"

    if oc get csv -n "$ns" --no-headers 2>/dev/null | grep "lightspeed-operator" | grep -q "Succeeded"; then
        print_success "OpenShift Lightspeed operator already installed"
        return 0
    fi

    print_step "Creating $ns namespace..."
    apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/lightspeed-namespace.yaml" "Lightspeed namespace" || return 1

    local existing_ogs
    existing_ogs=$(oc get operatorgroup -n "$ns" -o name 2>/dev/null | wc -l | tr -d ' ')
    if [ "${existing_ogs:-0}" -eq 0 ]; then
        print_step "Creating OperatorGroup..."
        apply_manifest "$_OPERATORS_LIB_DIR/lib/manifests/operators/lightspeed-operatorgroup.yaml" "Lightspeed OperatorGroup" || return 1
    fi

    local channel
    channel=$(get_operator_channel lightspeed-operator stable)
    if [ -z "$channel" ]; then
        print_error "Package manifest 'lightspeed-operator' not found in openshift-marketplace (is redhat-operators enabled?)"
        return 1
    fi
    print_step "Subscribing to OpenShift Lightspeed (channel: $channel)..."
    export OLS_CHANNEL="$channel"
    if ! envsubst '${OLS_CHANNEL}' < "$_OPERATORS_LIB_DIR/lib/manifests/operators/lightspeed-subscription.yaml.tmpl" | oc apply -f -; then
        print_error "Failed to apply the Lightspeed Subscription"
        return 1
    fi

    wait_for_operator_ready lightspeed-operator "$ns" 600 || return 1

    local elapsed=0
    until oc get crd olsconfigs.ols.openshift.io &>/dev/null; do
        if [ $elapsed -ge 300 ]; then
            print_error "CRD olsconfigs.ols.openshift.io not available"
            return 1
        fi
        sleep 10; elapsed=$((elapsed + 10))
    done
    print_success "OpenShift Lightspeed operator installed"
}
