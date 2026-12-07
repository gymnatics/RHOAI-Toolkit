#!/bin/bash
################################################################################
# Common utility functions
################################################################################

# Get the directory where the script is located
get_script_dir() {
    echo "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
}

# Apply a manifest file
apply_manifest() {
    local manifest_file="$1"
    local description="${2:-manifest}"
    
    if [ ! -f "$manifest_file" ]; then
        print_error "Manifest file not found: $manifest_file"
        return 1
    fi
    
    print_step "Applying $description..."
    if oc apply -f "$manifest_file"; then
        print_success "$description applied"
        return 0
    else
        print_error "Failed to apply $description"
        return 1
    fi
}

# Apply manifests via stdin or file, retrying on transient API errors.
# The OpenShift API server occasionally returns errors like "TLS handshake
# timeout" or a dropped connection during heavy install activity (many
# operators/CRDs installing at once). These are almost always transient and
# succeed on retry, so this wrapper mirrors `oc apply` but adds bounded
# exponential-backoff retries for known-transient failures only.
#
# Usage (drop-in replacement for `oc apply`):
#   oc_apply_retry -f file.yaml
#   envsubst < template.yaml | oc_apply_retry
oc_apply_retry() {
    local max_retries=3
    local delay=5
    local attempt=1
    local tmpfile=""
    local -a apply_args=()

    # stdin can only be consumed once, so buffer it to a temp file when
    # piped so the same content can be re-applied on retry. Only when no args
    # were given: with -f file, stdin may be /dev/null (CI, nohup, background).
    # An explicit "-f -" (e.g. `... | oc_apply_retry -n ns -f -`) is buffered the same way.
    if [ $# -eq 0 ] && [ ! -t 0 ]; then
        tmpfile=$(mktemp)
        cat > "$tmpfile"
        apply_args=(-f "$tmpfile")
    else
        local prev="" arg
        for arg in "$@"; do
            if [ "$arg" = "-" ] && { [ "$prev" = "-f" ] || [ "$prev" = "--filename" ]; }; then
                [ -z "$tmpfile" ] && { tmpfile=$(mktemp); cat > "$tmpfile"; }
                apply_args+=("$tmpfile")
            elif [ "$arg" = "--filename=-" ]; then
                [ -z "$tmpfile" ] && { tmpfile=$(mktemp); cat > "$tmpfile"; }
                apply_args+=("--filename=$tmpfile")
            else
                apply_args+=("$arg")
            fi
            prev="$arg"
        done
    fi

    local output=""
    local exit_code=0

    while [ $attempt -le $max_retries ]; do
        # '|| exit_code=$?' keeps set -e callers from exiting before retry/error handling
        exit_code=0
        output=$(oc apply "${apply_args[@]}" 2>&1) || exit_code=$?

        if [ $exit_code -eq 0 ]; then
            echo "$output"
            [ -n "$tmpfile" ] && rm -f "$tmpfile"
            return 0
        fi

        if echo "$output" | grep -qE "TLS handshake timeout|connection refused|unexpected EOF|broken pipe|i/o timeout|EOF$|connection reset by peer"; then
            if [ $attempt -lt $max_retries ]; then
                print_warning "Transient API error applying manifest (attempt $attempt/$max_retries) — retrying in ${delay}s..."
                sleep $delay
            fi
            attempt=$((attempt + 1))
            delay=$((delay * 2))
        else
            # Not a known-transient error (e.g. validation/RBAC failure) — fail fast
            echo "$output" >&2
            [ -n "$tmpfile" ] && rm -f "$tmpfile"
            return $exit_code
        fi
    done

    echo "$output" >&2
    print_error "oc apply failed after $max_retries attempts (transient API errors)"
    [ -n "$tmpfile" ] && rm -f "$tmpfile"
    return $exit_code
}

# Wait for a resource to exist
wait_for_resource() {
    local resource_type="$1"
    local resource_name="$2"
    local namespace="${3:-}"
    local timeout="${4:-300}"
    local description="${5:-$resource_type $resource_name}"
    
    local ns_flag=""
    if [ -n "$namespace" ]; then
        ns_flag="-n $namespace"
    fi
    
    print_step "Waiting for $description..."
    
    local elapsed=0
    until oc get $resource_type $resource_name $ns_flag &>/dev/null; do
        if [ $elapsed -ge $timeout ]; then
            print_error "Timeout waiting for $description"
            return 1
        fi
        echo "Waiting for $description... (${elapsed}s elapsed)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    print_success "$description is ready"
    return 0
}

# Check if operator is installed
check_operator_installed() {
    local operator_name="$1"
    local namespace="$2"
    
    if oc get subscription "$operator_name" -n "$namespace" &>/dev/null; then
        return 0
    else
        return 1
    fi
}

# Find an unapproved InstallPlan in <namespace> that would install <operator_name>, and either approve it
# (OLM_APPROVE_SHARED_INSTALLPLAN=true) or explain it. OLM shares InstallPlans per namespace: when ANY
# subscription there uses installPlanApproval: Manual (the toolkit pins servicemeshoperator3 in
# openshift-operators, TRK-026), a new Automatic subscription's plan also waits for approval, and it can
# bundle that Manual operator's pending upgrade. Returns 0 if nothing is pending or it was approved,
# 1 if a pending plan blocks the install.
check_pending_installplan() {
    local operator_name="$1" namespace="$2" plans plan csvs
    plans=$(oc get installplan -n "$namespace" -o json 2>/dev/null | jq -r --arg op "$operator_name" \
        '.items[] | select(.spec.approved == false) | select(any(.spec.clusterServiceVersionNames[]; test($op))) | .metadata.name' 2>/dev/null)
    [ -z "$plans" ] && return 0
    for plan in $plans; do
        csvs=$(oc get installplan "$plan" -n "$namespace" -o jsonpath='{.spec.clusterServiceVersionNames}' 2>/dev/null)
        if [ "${OLM_APPROVE_SHARED_INSTALLPLAN:-false}" = true ]; then
            print_warning "Approving InstallPlan $plan (bundles: $csvs)"
            oc patch installplan "$plan" -n "$namespace" --type merge -p '{"spec":{"approved":true}}' >/dev/null || return 1
        else
            print_error "InstallPlan $plan for $operator_name needs manual approval (a Manual subscription shares $namespace)."
            print_info "It also installs/upgrades: $csvs"
            print_info "Review that list (e.g. a Service Mesh upgrade under the MaaS gateway), then either:"
            print_info "  oc patch installplan $plan -n $namespace --type merge -p '{\"spec\":{\"approved\":true}}'"
            print_info "or re-run with OLM_APPROVE_SHARED_INSTALLPLAN=true."
            return 1
        fi
    done
    return 0
}

# Wait for operator to be ready
wait_for_operator_ready() {
    local operator_name="$1"
    local namespace="$2"
    local timeout="${3:-300}"

    print_step "Waiting for $operator_name operator to be ready..."

    local elapsed=0
    until oc get csv -n "$namespace" 2>/dev/null | grep "$operator_name" | grep -q "Succeeded"; do
        if [ $elapsed -ge $timeout ]; then
            print_warning "Timeout waiting for $operator_name operator"
            return 1
        fi
        # After the plan has had time to appear, stop early on a plan that only a human can approve.
        if [ $elapsed -ge 30 ] && [ $((elapsed % 30)) -eq 0 ]; then
            check_pending_installplan "$operator_name" "$namespace" || return 1
        fi
        echo "Waiting for $operator_name CSV... (${elapsed}s elapsed)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    print_success "$operator_name operator is ready"
    return 0
}

# Check if namespace exists, create if not
ensure_namespace() {
    local namespace="$1"
    
    if oc get namespace "$namespace" &>/dev/null; then
        print_success "Namespace $namespace already exists"
    else
        print_step "Creating namespace $namespace..."
        oc create namespace "$namespace"
        print_success "Namespace $namespace created"
    fi
}

# Get the latest/default channel for an operator from packagemanifest
# Usage: get_operator_channel <package-name> [preferred-channel-pattern]
# Example: get_operator_channel kueue-operator "stable-v1"
get_operator_channel() {
    local package_name="$1"
    local preferred_pattern="${2:-}"
    
    # Get all available channels
    local channels=$(oc get packagemanifest "$package_name" -n openshift-marketplace \
        -o jsonpath='{.status.channels[*].name}' 2>/dev/null)
    
    if [ -z "$channels" ]; then
        echo ""
        return 1
    fi
    
    # If a preferred pattern is specified, try to find a matching channel
    if [ -n "$preferred_pattern" ]; then
        for channel in $channels; do
            if [[ "$channel" == $preferred_pattern* ]]; then
                echo "$channel"
                return 0
            fi
        done
    fi
    
    # Otherwise return the default channel
    local default_channel=$(oc get packagemanifest "$package_name" -n openshift-marketplace \
        -o jsonpath='{.status.defaultChannel}' 2>/dev/null)
    
    if [ -n "$default_channel" ]; then
        echo "$default_channel"
        return 0
    fi
    
    # Fallback: return the last (usually latest) channel
    echo "$channels" | awk '{print $NF}'
}

# Approve any pending InstallPlans for a subscription
# Usage: approve_installplan <subscription-name> <namespace>
approve_installplan() {
    local subscription_name="$1"
    local namespace="$2"
    
    # Get the InstallPlan from the subscription
    local installplan=$(oc get subscription "$subscription_name" -n "$namespace" \
        -o jsonpath='{.status.installPlanRef.name}' 2>/dev/null)
    
    if [ -z "$installplan" ]; then
        return 0
    fi
    
    # Check if it needs approval
    local approved=$(oc get installplan "$installplan" -n "$namespace" \
        -o jsonpath='{.spec.approved}' 2>/dev/null)
    
    if [ "$approved" = "false" ]; then
        print_step "Approving InstallPlan $installplan..."
        oc patch installplan "$installplan" -n "$namespace" \
            --type merge -p '{"spec":{"approved":true}}'
        print_success "InstallPlan approved"
    fi
}

# Wait for operator with InstallPlan approval handling
# Usage: wait_for_operator_with_approval <operator-name> <namespace> [timeout]
wait_for_operator_with_approval() {
    local operator_name="$1"
    local namespace="$2"
    local timeout="${3:-300}"
    
    print_step "Waiting for $operator_name operator to be ready..."
    
    local elapsed=0
    local approval_checked=false
    
    while [ $elapsed -lt $timeout ]; do
        # Check if CSV is succeeded
        if oc get csv -n "$namespace" 2>/dev/null | grep "$operator_name" | grep -q "Succeeded"; then
            print_success "$operator_name operator is ready"
            return 0
        fi
        
        # Check for ResolutionFailed (wrong channel)
        local resolution_failed=$(oc get subscription -n "$namespace" -o json 2>/dev/null | \
            grep -o '"reason":"ConstraintsNotSatisfiable"' | head -1)
        if [ -n "$resolution_failed" ]; then
            print_error "$operator_name subscription failed - check channel configuration"
            return 1
        fi
        
        # Try to approve InstallPlan if not yet checked
        if [ "$approval_checked" = "false" ]; then
            # Find subscription for this operator
            local sub_name=$(oc get subscription -n "$namespace" \
                -o jsonpath='{.items[?(@.spec.name=="'"$operator_name"'")].metadata.name}' 2>/dev/null)
            if [ -n "$sub_name" ]; then
                approve_installplan "$sub_name" "$namespace"
                approval_checked=true
            fi
        fi
        
        echo "Waiting for $operator_name CSV... (${elapsed}s elapsed)"
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    print_warning "Timeout waiting for $operator_name operator"
    return 1
}

# Ensure a TLS certificate exists for a gateway via cert-manager.
# Creates a self-signed Issuer + Certificate if the secret doesn't already exist.
# Usage: ensure_gateway_tls_cert <secret-name> <namespace> <hostname>
ensure_gateway_tls_cert() {
    local secret_name="$1"
    local namespace="${2:-openshift-ingress}"
    local hostname="$3"
    
    if [ -z "$secret_name" ] || [ -z "$hostname" ]; then
        print_error "Usage: ensure_gateway_tls_cert <secret-name> <namespace> <hostname>"
        return 1
    fi
    
    if oc get secret "$secret_name" -n "$namespace" &>/dev/null; then
        return 0
    fi
    
    print_step "Creating TLS certificate '$secret_name' for $hostname..."
    
    local issuer_name="${secret_name}-issuer"
    
    cat <<CERTEOF | oc_apply_retry
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: ${issuer_name}
  namespace: ${namespace}
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${secret_name}
  namespace: ${namespace}
spec:
  secretName: ${secret_name}
  isCA: false
  duration: 8760h
  renewBefore: 720h
  issuerRef:
    name: ${issuer_name}
    kind: Issuer
  commonName: "${hostname}"
  dnsNames:
    - "${hostname}"
  usages:
    - server auth
CERTEOF
    
    local elapsed=0
    while [ $elapsed -lt 30 ]; do
        if oc get secret "$secret_name" -n "$namespace" &>/dev/null; then
            print_success "TLS certificate '$secret_name' created"
            return 0
        fi
        sleep 3
        elapsed=$((elapsed + 3))
    done
    
    print_warning "TLS certificate may not be ready yet (check cert-manager)"
    return 0
}

