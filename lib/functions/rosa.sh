#!/bin/bash
################################################################################
# ROSA mutating helpers (machine pools, htpasswd identity provider)
################################################################################
# Sourced AFTER lib/utils/colors.sh. Wraps the few `rosa create/edit` calls the
# toolkit makes. Read-only helpers live in lib/utils/rosa-cli.sh.
#
# Rules every caller follows:
#   require_rosa_cli && rosa_resolve_cluster   # before any function here
#   passwords never reach argv, logs or code strings
#   htpasswd data goes in with --from-file (never --users)
#
# ROSA docs:
#   ROSA 4 - Cluster administration, Ch.5 "Managing compute nodes using machine pools"
#   ROSA 4 - Authentication and authorization, Ch.4 "Identity providers overview"
################################################################################

_ROSA_FN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! type require_rosa_cli >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    source "$_ROSA_FN_DIR/../utils/rosa-cli.sh"
fi

# rosa_confirm "<printable command>"
# Prints the exact command. ROSA_ASSUME_YES=true -> 0 (proceed); TTY -> prompt
# (0 yes, 1 no); no TTY -> 2 ("print only"). Never pass secrets in the argument.
rosa_confirm() {
    local desc="${1:-}"
    echo ""
    echo "  Command: $desc"
    echo ""
    if [ "${ROSA_ASSUME_YES:-}" = "true" ]; then
        return 0
    fi
    if [ -t 0 ]; then
        local ans=""
        read -r -p "Run this command? [y/N]: " ans || ans=""
        case "$ans" in
            y|Y|yes|YES) return 0 ;;
            *) return 1 ;;
        esac
    fi
    return 2
}

# Refuse unless an untainted pool with >= 2 replicas exists (Ch.5: a pool can be
# created or deleted only if such a pool exists).
rosa_preflight_new_tainted_pool() {
    if rosa_untainted_pool_with_min_replicas 2; then
        return 0
    fi
    print_error "Cannot add a machine pool: no untainted machine pool with at least 2 replicas was found on '${ROSA_CLUSTER_NAME:-?}'."
    print_info "ROSA docs (Cluster administration, Ch.5 Managing compute nodes using machine pools):"
    print_info "  a pool can be created or deleted only if an untainted pool with >= 2 replicas exists."
    print_info "  Check with: rosa list machinepools -c ${ROSA_CLUSTER_NAME:-<cluster>}"
    return 1
}

# rosa_create_gpu_machinepool <name> <instance-type> <replicas>
#     [autoscale yes|no] [min] [max] [taint yes|no] [labels k=v,k=v] [extra rosa args...]
# Use "" for any optional positional to take the default. Instance type is
# immutable, so an existing pool name is refused (never edited).
rosa_create_gpu_machinepool() {
    local name="${1:-}" itype="${2:-}" replicas="${3:-0}"
    local autoscale="${4:-no}" minr="${5:-}" maxr="${6:-}" taint="${7:-yes}" labels="${8:-}"
    [ "$#" -gt 8 ] && shift 8 || shift "$#"
    [ -z "$autoscale" ] && autoscale="no"
    [ -z "$taint" ] && taint="yes"

    if [ -z "$name" ] || [ -z "$itype" ]; then
        print_error "rosa_create_gpu_machinepool: pool name and instance type are required"
        return 1
    fi
    if ! echo "$name" | grep -Eq '^[a-z]([-a-z0-9]*[a-z0-9])?$'; then
        print_error "Invalid machine pool name '$name' (lowercase letters, digits and '-', starting with a letter, not ending with '-')"
        return 1
    fi
    if [ "${#name}" -gt 15 ]; then
        print_warning "Pool name '$name' is longer than 15 characters; the HCP name limit is unconfirmed, rosa may reject it."
    fi
    if [ -z "${ROSA_CLUSTER_NAME:-}" ]; then
        print_error "ROSA cluster not resolved (call rosa_resolve_cluster first)"
        return 1
    fi

    local json
    json=$(rosa_list_machinepools_json) || json=""
    if [ -z "$json" ]; then
        print_error "Could not list machine pools for '$ROSA_CLUSTER_NAME'"
        return 1
    fi
    if echo "$json" | jq -e --arg n "$name" '[.[] | select(.id == $n)] | length > 0' >/dev/null 2>&1; then
        print_error "Machine pool '$name' already exists. The instance type is fixed at creation and the toolkit never edits an existing pool."
        print_info "Pick another --name, or scale it: rosa edit machinepool -c $ROSA_CLUSTER_NAME $name --replicas N"
        return 1
    fi

    local -a args=(create machinepool -c "$ROSA_CLUSTER_NAME" --name "$name" --instance-type "$itype")
    if [ "$autoscale" = "yes" ]; then
        if [ -z "$minr" ] || [ -z "$maxr" ]; then
            print_error "Autoscaling needs both min and max replicas"
            return 1
        fi
        args+=(--enable-autoscaling --min-replicas "$minr" --max-replicas "$maxr")
    else
        args+=(--replicas "$replicas")
    fi
    if [ "$taint" = "yes" ]; then
        args+=(--taints "nvidia.com/gpu=:NoSchedule")
    fi
    local all_labels="rhoai-toolkit/machinepool=${name}"
    [ -n "$labels" ] && all_labels="${all_labels},${labels}"
    args+=(--labels "$all_labels")
    [ "$#" -gt 0 ] && args+=("$@")
    args+=(-y)

    local rc=0
    rosa_confirm "rosa ${args[*]}" || rc=$?
    if [ "$rc" -eq 2 ]; then
        print_info "Not running (no terminal and --apply not given). Re-run with --apply to execute."
        return 0
    elif [ "$rc" -ne 0 ]; then
        print_info "Cancelled."
        return 1
    fi

    if timeout_cmd "${ROSA_TIMEOUT_MUTATE:-300}" rosa "${args[@]}"; then
        print_success "Machine pool '$name' requested"
        return 0
    fi
    print_error "rosa create machinepool failed"
    return 1
}

# rosa_scale_machinepool <pool> <replicas>
rosa_scale_machinepool() {
    local pool="${1:-}" n="${2:-}"
    if [ -z "$pool" ] || ! echo "$n" | grep -Eq '^[0-9]+$'; then
        print_error "Usage: rosa_scale_machinepool <pool> <replicas>"
        return 1
    fi
    if [ -z "${ROSA_CLUSTER_NAME:-}" ]; then
        print_error "ROSA cluster not resolved (call rosa_resolve_cluster first)"
        return 1
    fi

    local json
    json=$(rosa_list_machinepools_json) || json=""
    if [ -z "$json" ]; then
        print_error "Could not list machine pools for '$ROSA_CLUSTER_NAME'"
        return 1
    fi
    if ! echo "$json" | jq -e --arg n "$pool" '[.[] | select(.id == $n)] | length > 0' >/dev/null 2>&1; then
        print_error "Machine pool '$pool' not found on '$ROSA_CLUSTER_NAME'"
        return 1
    fi
    if echo "$json" | jq -e --arg n "$pool" '[.[] | select(.id == $n) | select(.autoscaling != null)] | length > 0' >/dev/null 2>&1; then
        print_error "Machine pool '$pool' uses autoscaling; --replicas does not apply."
        print_info "Change the range instead: rosa edit machinepool -c $ROSA_CLUSTER_NAME $pool --min-replicas N --max-replicas M"
        return 1
    fi
    if [ "$n" -eq 0 ]; then
        local untainted keep
        untainted=$(echo "$json" | jq -r --arg n "$pool" '[.[] | select(.id == $n) | select(((.taints // []) | length) == 0)] | length')
        if [ "$untainted" -gt 0 ]; then
            keep=$(echo "$json" | jq -r --arg n "$pool" '[.[] | select(.id != $n)
                | select(((.taints // []) | length) == 0)
                | select(((.autoscaling.min_replicas // .autoscaling.min_replica // .replicas // 0)) >= 2)] | length')
            if [ "$keep" -eq 0 ]; then
                print_error "Refusing to scale untainted pool '$pool' to 0: no other untainted pool with >= 2 replicas would remain."
                print_info "ROSA docs (Cluster administration, Ch.5): keep an untainted pool with >= 2 replicas."
                return 1
            fi
        fi
    fi

    print_info "ROSA cluster: $ROSA_CLUSTER_NAME"
    print_info "ROSA docs (Ch.5): nodes may be replaced at any time; scaling is done through machine pool replicas."
    print_step "rosa edit machinepool -c $ROSA_CLUSTER_NAME $pool --replicas $n -y"
    if timeout_cmd "${ROSA_TIMEOUT_MUTATE:-300}" rosa edit machinepool -c "$ROSA_CLUSTER_NAME" "$pool" --replicas "$n" -y; then
        print_success "Machine pool '$pool' set to $n replicas"
        return 0
    fi
    print_error "rosa edit machinepool failed for '$pool'"
    return 1
}

# rosa_write_htpasswd_file <file> <user> <password>
# Appends "<user>:<bcrypt hash>" to <file> (created 0600). The password is read
# from stdin (htpasswd -i) or the environment (python), never from argv or code.
# No apr1 fallback: ROSA's acceptance of it is unverified, so error out instead.
rosa_write_htpasswd_file() {
    local file="${1:-}" user="${2:-}" pass="${3-}"
    if [ -z "$file" ] || [ -z "$user" ] || [ -z "$pass" ]; then
        print_error "Usage: rosa_write_htpasswd_file <file> <user> <password>"
        return 1
    fi
    if ! (umask 077; touch "$file") 2>/dev/null; then
        print_error "Cannot create htpasswd file"
        return 1
    fi
    chmod 600 "$file"

    if command -v htpasswd >/dev/null 2>&1; then
        if printf '%s\n' "$pass" | htpasswd -iB "$file" "$user" >/dev/null 2>&1; then
            chmod 600 "$file"
            return 0
        fi
    fi

    local hash=""
    hash=$(HTPW="$pass" python3 -c "import os, bcrypt; print(bcrypt.hashpw(os.environ['HTPW'].encode(), bcrypt.gensalt()).decode())" 2>/dev/null) || \
    hash=$(HTPW="$pass" python3 -c "import os, passlib.hash; print(passlib.hash.bcrypt.hash(os.environ['HTPW']))" 2>/dev/null) || hash=""
    if [ -z "$hash" ]; then
        print_error "No bcrypt method available: install htpasswd (httpd-tools / apache2-utils) or the python 'bcrypt' module."
        return 1
    fi
    (umask 077; echo "${user}:${hash}" >> "$file")
    chmod 600 "$file"
    return 0
}

# rosa_ensure_htpasswd_idp <idp-name> <htpasswd-file>
rosa_ensure_htpasswd_idp() {
    local idp="${1:-}" file="${2:-}"
    if [ -z "$idp" ] || [ ! -f "$file" ]; then
        print_error "Usage: rosa_ensure_htpasswd_idp <idp-name> <htpasswd-file>"
        return 1
    fi
    if [ -z "${ROSA_CLUSTER_NAME:-}" ]; then
        print_error "ROSA cluster not resolved (call rosa_resolve_cluster first)"
        return 1
    fi

    print_info "ROSA cluster: $ROSA_CLUSTER_NAME"
    print_info "ROSA docs (Authentication and authorization, Ch.4 Identity providers overview): htpasswd is meant for a single, static administration user."
    print_info "  Beyond demos use GitHub, GitLab, Google, LDAP or OpenID Connect (OIDC) instead."

    if rosa_idp_exists "$idp" "$ROSA_CLUSTER_NAME"; then
        print_warning "Identity provider '$idp' already exists on '$ROSA_CLUSTER_NAME'. rosa cannot add users to an existing htpasswd IdP; nothing was changed."
        print_info "Add users in the OCM console (Access control > Identity providers > '$idp' > Add user),"
        print_info "or re-run with a different IdP name."
        return 0
    fi

    print_step "rosa create idp -c $ROSA_CLUSTER_NAME --type htpasswd --name $idp --mapping-method claim --from-file <htpasswd file>"
    if timeout_cmd "${ROSA_TIMEOUT_MUTATE:-300}" rosa create idp -c "$ROSA_CLUSTER_NAME" --type htpasswd --name "$idp" --mapping-method claim --from-file "$file"; then
        print_success "Identity provider '$idp' created (it can take a minute or two to become active)"
        return 0
    fi
    print_error "rosa create idp failed"
    return 1
}
