#!/bin/bash
################################################################################
# Offline regression tests for toolkit-ops defects 27-30. No cluster needed:
# a stub `oc` (state driven, argv logged) and a no-op `sleep` are put first on
# PATH. Fixtures live in tests/fixtures/ (plaintext, short placeholders); Secret
# data and JWTs are built at runtime in $WORK.
#
#   27  YAML tooling: find_python_yaml / require_yaml_tool, AutoRAG OGX patch,
#       model catalog remove (PyYAML and yq v4 paths)
#   28  `$?` read after `unset` (always 0): failed `oc apply` must be reported
#   29  get_storage_credentials: SeaweedFS / AWS / MinIO secret lookup
#   30  workbench restart wait, clone_if_missing / clone_repo_in_workbench
#       with terminating or Pending pods, EvalHub token reuse
#
# Usage: /bin/bash tests/test-lib-regressions.sh   (works on macOS bash 3.2)
# Needs: jq, envsubst, base64
################################################################################

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$ROOT_DIR/tests/fixtures"

for t in jq envsubst base64; do
    command -v "$t" >/dev/null 2>&1 || { echo "ERROR: $t is required"; exit 2; }
done

# Real yq v4 (mikefarah), resolved before PATH is changed
REAL_YQ=""
if command -v yq >/dev/null 2>&1 && yq --version 2>/dev/null | grep -q mikefarah; then
    REAL_YQ="$(command -v yq)"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/state" "$WORK/yqstub"
export STUB_STATE="$WORK/state" STUB_LOG="$WORK/oc.log"

TOTAL=0; FAILED=0; SKIPPED=0
pass() { TOTAL=$((TOTAL + 1)); echo "  ok   $1"; }
fail() { TOTAL=$((TOTAL + 1)); FAILED=$((FAILED + 1)); echo "  FAIL $1"; [ -n "$2" ] && echo "       $2"; }
skip() { SKIPPED=$((SKIPPED + 1)); echo "  skip $1"; }
# expect <name> <condition-result: 0=true> [detail]
expect() { if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1" "$3"; fi; }

# --- stubs --------------------------------------------------------------------
cat > "$WORK/bin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$WORK/bin/oc" <<'EOF'
#!/bin/bash
# Stub oc: state in $STUB_STATE, argv log in $STUB_LOG
S="$STUB_STATE"
printf '%s\n' "$*" >> "$STUB_LOG"
jp=""; prev=""; pval=""
for a in "$@"; do
    case "$prev" in
        -o) case "$a" in jsonpath=*) jp="${a#jsonpath=}" ;; json) jp="__json__" ;; esac ;;
        -p) pval="$a" ;;
    esac
    prev="$a"
done
case "$1 $2" in
    "get pod")
        [ -z "$jp" ] && exit 0
        n=$(cat "$S/pod-n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$S/pod-n"
        total=$(wc -l < "$S/pod-seq" | tr -d ' ')
        [ "$n" -gt "$total" ] && n="$total"
        line=$(sed -n "${n}p" "$S/pod-seq")
        [ "$line" = "-" ] && exit 1
        IFS=, read -r phase ready ts uid <<< "$line"
        case "$jp" in
            *metadata.uid*) printf '%s/%s/%s' "$uid" "$ts" "$ready" ;;
            *status.phase*conditions*) printf '%s/%s/%s' "$phase" "$ready" "$ts" ;;
            *status.phase*deletionTimestamp*) printf '%s/%s' "$phase" "$ts" ;;
            *) printf '%s' "$phase" ;;
        esac
        exit 0 ;;
    "get notebooks.kubeflow.org") [ -f "$S/nbs" ] && cat "$S/nbs"; exit 0 ;;
    "get notebook")
        case "$jp" in
            *notebook-env-hash*) cat "$S/hash" 2>/dev/null; exit 0 ;;
            *) exit 0 ;;
        esac ;;
    "annotate notebook")
        for a in "$@"; do case "$a" in toolkit.rhoai/notebook-env-hash=*) printf '%s' "${a#*=}" > "$S/hash" ;; esac; done
        exit 0 ;;
    "delete pod") exit 0 ;;
    "get configmap")
        case "$jp" in
            '{.data}') cat "$S/cm-data" 2>/dev/null; exit 0 ;;
            *EVALHUB_AUTH_TOKEN*) cat "$S/old-token" 2>/dev/null; exit 0 ;;
            *config*yaml*) cat "$S/ogx-config.yaml"; exit 0 ;;
            *sample-catalog*) cat "$S/catalog.yaml"; exit 0 ;;
            *) exit 1 ;;
        esac ;;
    "get secret")
        [ "$jp" = "__json__" ] && { cat "$S/secrets.json" 2>/dev/null || echo '{"items":[]}'; exit 0; }
        exit 0 ;;
    "get svc") [ -f "$S/svc" ] && exit 0; exit 1 ;;
    "get sa")
        case "$jp" in
            *uid*) cat "$S/sa-uid" 2>/dev/null; exit 0 ;;
            *) exit 0 ;;
        esac ;;
    "create token") echo "minted-value"; exit 0 ;;
    "create configmap")
        : > "$S/cm-args"
        for a in "$@"; do
            printf '%s\n' "$a" >> "$S/cm-args"
            case "$a" in --from-literal=config.yaml=*) printf '%s' "${a#--from-literal=config.yaml=}" > "$S/created-config" ;; esac
        done
        echo "kind: ConfigMap"; exit 0 ;;
    "patch configmap") printf '%s' "$pval" > "$S/patch-body"; exit 0 ;;
    "apply -f") cat > /dev/null; exit "${OC_APPLY_RC:-0}" ;;
    "apply -n") cat > /dev/null; exit "${OC_APPLY_RC:-0}" ;;
    "exec "*|"exec"*)
        case "$*" in
            *"git clone"*) exit "${CLONE_RC:-0}" ;;
            *) echo no; exit 0 ;;
        esac ;;
esac
[ "$1" = "get" ] && exit 1
exit 0
EOF
chmod +x "$WORK/bin/sleep" "$WORK/bin/oc"
# yq stub that is NOT mikefarah yq
cat > "$WORK/yqstub/yq" <<'EOF'
#!/bin/sh
echo "yq 0.0.0"
EOF
chmod +x "$WORK/yqstub/yq"

export PATH="$WORK/bin:$PATH"
export NOTEBOOK_ENV_RESTART_POLL=1 CLONE_WAIT_TIMEOUT=30

reset_state() {
    rm -f "$WORK"/state/* "$STUB_LOG"
    : > "$STUB_LOG"
    unset OC_APPLY_RC CLONE_RC
}
# set_pod_seq "phase,ready,ts,uid" ...  ("-" = pod not found); last line repeats
set_pod_seq() { : > "$WORK/state/pod-seq"; for l in "$@"; do echo "$l" >> "$WORK/state/pod-seq"; done; echo 0 > "$WORK/state/pod-n"; }
log_count() { grep -c "$1" "$STUB_LOG" 2>/dev/null || true; }
# run <cmd...>: OUT (stdout+stderr) and RC
run() { OUT=$("$@" 2>&1 </dev/null); RC=$?; }

PY=$(/bin/bash -c "source '$ROOT_DIR/lib/utils/os-compat.sh'; find_python_yaml" 2>/dev/null || true)

################################################################################
echo "== 27: YAML tooling =="
################################################################################
run /bin/bash -c "TOOLKIT_PYTHON_CANDIDATES=/nonexistent PATH='$WORK/yqstub':\$PATH; source '$ROOT_DIR/lib/utils/os-compat.sh'; require_yaml_tool 'Test purpose'"
expect "require_yaml_tool fails with no PyYAML and non-mikefarah yq" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"
expect "message names purpose and remedies" "$(printf '%s' "$OUT" | grep -q 'Test purpose needs PyYAML or yq v4' && printf '%s' "$OUT" | grep -q 'pip install --user pyyaml' && printf '%s' "$OUT" | grep -q 'TOOLKIT_PYTHON' && printf '%s' "$OUT" | grep -q 'brew install yq'; echo $?)" "$OUT"
run /bin/bash -c "TOOLKIT_PYTHON=/nonexistent TOOLKIT_PYTHON_CANDIDATES=/nonexistent2; source '$ROOT_DIR/lib/utils/os-compat.sh'; find_python_yaml"
expect "find_python_yaml rc 1 when nothing imports yaml" "$([ "$RC" -eq 1 ] && [ -z "$OUT" ]; echo $?)" "rc=$RC out=$OUT"
if [ -n "$PY" ]; then
    run /bin/bash -c "TOOLKIT_PYTHON=/nonexistent; source '$ROOT_DIR/lib/utils/os-compat.sh'; find_python_yaml"
    expect "find_python_yaml skips a bad TOOLKIT_PYTHON and finds a candidate" "$([ "$RC" -eq 0 ] && [ -n "$OUT" ]; echo $?)" "rc=$RC out=$OUT"
fi
if [ -n "$REAL_YQ" ]; then
    run /bin/bash -c "TOOLKIT_PYTHON_CANDIDATES=/nonexistent; source '$ROOT_DIR/lib/utils/os-compat.sh'; require_yaml_tool x"
    expect "require_yaml_tool accepts mikefarah yq when PyYAML missing" "$([ "$RC" -eq 0 ]; echo $?)" "rc=$RC"
fi

# --- AutoRAG OGX config patch (function extracted from the deploy script) -------
AUTORAG_FN="$WORK/autorag-fn.sh"
sed -n '/^_patch_ogx_config_remove_offline_models()/,/^}/p' "$ROOT_DIR/demo/autorag-demo/deploy.sh" > "$AUTORAG_FN"
expect "extracted _patch_ogx_config_remove_offline_models" "$([ -s "$AUTORAG_FN" ]; echo $?)"

# patch_ogx <fixture> <candidates>  -> OUT/RC; created config in state/created-config
patch_ogx() {
    reset_state
    cp "$FIX/$1" "$WORK/state/ogx-config.yaml"
    run /bin/bash -c "source '$ROOT_DIR/lib/utils/colors.sh'; source '$ROOT_DIR/lib/utils/os-compat.sh'; source '$AUTORAG_FN'; TOOLKIT_PYTHON_CANDIDATES='$2'; _patch_ogx_config_remove_offline_models test-ns"
}
if [ -n "$PY" ]; then
    patch_ogx ogx-config-with-nomic.yaml "python3 /usr/bin/python3"
    CFG="$WORK/state/created-config"
    expect "autorag/python: nomic model removed" "$(grep -q 'nomic-ai' "$CFG" 2>/dev/null; [ $? -ne 0 ]; echo $?)" "$OUT"
    expect "autorag/python: other models kept (incl. one without provider_model_id)" "$(grep -q 'granite-embedding-125m' "$CFG" && grep -q 'chat-model' "$CFG"; echo $?)"
    patch_ogx ogx-config-no-models.yaml "python3 /usr/bin/python3"
    expect "autorag/python: no registered models -> content unchanged" "$(grep -q 'nomic-ai/nomic-embed-text' "$WORK/state/created-config" 2>/dev/null; echo $?)" "$OUT"
else
    skip "autorag/python cases (no python3 with PyYAML on this host)"
fi
if [ -n "$REAL_YQ" ]; then
    patch_ogx ogx-config-with-nomic.yaml "/nonexistent"
    CFG="$WORK/state/created-config"
    expect "autorag/yq: nomic model removed" "$(grep -q 'nomic-ai' "$CFG" 2>/dev/null; [ $? -ne 0 ]; echo $?)" "$OUT"
    expect "autorag/yq: other models kept" "$(grep -q 'granite-embedding-125m' "$CFG" && grep -q 'chat-model' "$CFG"; echo $?)"
    patch_ogx ogx-config-no-models.yaml "/nonexistent"
    expect "autorag/yq: no registered models -> content unchanged" "$(grep -q 'nomic-ai/nomic-embed-text' "$WORK/state/created-config" 2>/dev/null; echo $?)" "$OUT"
else
    skip "autorag/yq cases (mikefarah yq v4 not installed)"
fi
patch_ogx ogx-config-with-nomic.yaml "/nonexistent"
if [ -z "$REAL_YQ" ]; then
    expect "autorag: no tool -> warning, no ConfigMap written" "$([ ! -f "$WORK/state/created-config" ] && printf '%s' "$OUT" | grep -q 'YAML filter failed'; echo $?)" "$OUT"
fi

# --- model catalog remove -------------------------------------------------------
catalog_remove() {   # $1=candidates $2=model name
    reset_state
    cp "$FIX/model-catalog-sources.yaml" "$WORK/state/catalog.yaml"
    run /bin/bash -c "source '$ROOT_DIR/lib/functions/model-catalog.sh'; TOOLKIT_PYTHON_CANDIDATES='$1'; catalog_remove \"\$1\"" _ "$2"
    BODY_YAML=$(jq -r '.data["sample-catalog.yaml"] // empty' "$WORK/state/patch-body" 2>/dev/null)
}
if [ -n "$PY" ]; then
    catalog_remove "python3 /usr/bin/python3" "evil'name"
    expect "catalog/python: name with a quote removed" "$([ "$RC" -eq 0 ] && ! printf '%s' "$BODY_YAML" | grep -q 'evil' ; echo $?)" "rc=$RC $OUT"
    expect "catalog/python: other entries kept; patch body is valid JSON" "$(printf '%s' "$BODY_YAML" | grep -q 'model-a' && printf '%s' "$BODY_YAML" | grep -q 'model-b'; echo $?)"
else
    skip "catalog/python cases (no python3 with PyYAML on this host)"
fi
if [ -n "$REAL_YQ" ]; then
    catalog_remove "/nonexistent" "evil'name"
    expect "catalog/yq: name with a quote removed" "$([ "$RC" -eq 0 ] && ! printf '%s' "$BODY_YAML" | grep -q 'evil' ; echo $?)" "rc=$RC $OUT"
    expect "catalog/yq: other entries kept" "$(printf '%s' "$BODY_YAML" | grep -q 'model-a' && printf '%s' "$BODY_YAML" | grep -q 'model-b'; echo $?)"
fi
reset_state; cp "$FIX/model-catalog-sources.yaml" "$WORK/state/catalog.yaml"
run /bin/bash -c "PATH='$WORK/yqstub':\$PATH; source '$ROOT_DIR/lib/functions/model-catalog.sh'; TOOLKIT_PYTHON_CANDIDATES=/nonexistent; catalog_remove model-a"
expect "catalog: no tool -> rc 1, install hint, nothing patched" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'needs PyYAML or yq v4' && [ ! -f "$WORK/state/patch-body" ]; echo $?)" "rc=$RC $OUT"

################################################################################
echo "== 28: failed oc apply is reported (\$? after unset) =="
################################################################################
reset_state
run /bin/bash -c "export OC_APPLY_RC=1; source '$ROOT_DIR/lib/functions/feast.sh'; check_feast_operator() { return 0; }; printf '\n\n\n\n' | deploy_banking_demo test-ns"
expect "deploy_banking_demo: failed apply -> error, rc 1" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'Failed to create FeatureStore'; echo $?)" "rc=$RC"
expect "deploy_banking_demo: no 'CR created' success message" "$(printf '%s' "$OUT" | grep -q 'FeatureStore CR created'; [ $? -ne 0 ]; echo $?)"

reset_state
run /bin/bash -c "export OC_APPLY_RC=1; source '$ROOT_DIR/lib/functions/feast.sh'; check_feast_operator() { return 0; }; printf '\n\n\n\n\n\n\n\n' | setup_feature_store test-ns"
expect "setup_feature_store: failed apply -> error, rc 1" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'Failed to create FeatureStore'; echo $?)" "rc=$RC"
expect "setup_feature_store: no 'CR created' success message" "$(printf '%s' "$OUT" | grep -q 'FeatureStore CR created'; [ $? -ne 0 ]; echo $?)"

reset_state
run /bin/bash -c "export OC_APPLY_RC=1; source '$ROOT_DIR/lib/functions/rhoai.sh'; printf '\n\n\n\n\n\n' | configure_dsci_observability"
expect "configure_dsci_observability: failed apply -> error" "$(printf '%s' "$OUT" | grep -q 'Failed to update DSCInitialization' && ! printf '%s' "$OUT" | grep -q 'DSCInitialization updated'; echo $?)" "$OUT"
reset_state
run /bin/bash -c "export OC_APPLY_RC=0; source '$ROOT_DIR/lib/functions/rhoai.sh'; printf '\n\n\n\n\n\n' | configure_dsci_observability"
expect "configure_dsci_observability: successful apply -> success" "$(printf '%s' "$OUT" | grep -q 'DSCInitialization updated'; echo $?)" "$OUT"

reset_state
run /bin/bash -c "export OC_APPLY_RC=1; source '$ROOT_DIR/lib/functions/rhoai.sh'; printf '\n\n\n\n\n\n' | deploy_llminferenceservice test-ns test-model hf://example/model"
expect "deploy_llminferenceservice: failed apply -> error" "$(printf '%s' "$OUT" | grep -q 'Failed to create LLMInferenceService' && ! printf '%s' "$OUT" | grep -q 'LLMInferenceService created'; echo $?)" "$OUT"
reset_state
run /bin/bash -c "export OC_APPLY_RC=0; source '$ROOT_DIR/lib/functions/rhoai.sh'; printf '\n\n\n\n\n\n' | deploy_llminferenceservice test-ns test-model hf://example/model"
expect "deploy_llminferenceservice: successful apply -> success" "$(printf '%s' "$OUT" | grep -q 'LLMInferenceService created'; echo $?)" "$OUT"

################################################################################
echo "== 29: get_storage_credentials =="
################################################################################
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
SW_B64=$(base64 < "$FIX/storage/s3.json" | tr -d '\n')

creds() {   # prints "rc source ak sk" after reading $WORK/state/secrets.json
    /bin/bash -c "source '$ROOT_DIR/lib/functions/storage-backend.sh'; get_storage_credentials test-ns; echo \"\$? \$STORAGE_CREDENTIALS_SOURCE \$S3_ACCESS_KEY \$S3_SECRET_KEY\"" 2>/dev/null
}

reset_state
jq -n --arg sw "$SW_B64" --arg a "$(b64 ak-aws)" --arg s "$(b64 sk-aws)" \
    '{items:[{metadata:{name:"aws-connection-x"},data:{AWS_ACCESS_KEY_ID:$a,AWS_SECRET_ACCESS_KEY:$s}},
             {metadata:{name:"seaweedfs-s3-config"},data:{"s3.json":$sw}}]}' > "$WORK/state/secrets.json"
expect "seaweedfs-s3-config wins; Admin identity picked" "$([ "$(creds)" = "0 seaweedfs-s3-config ak-sea sk-sea" ]; echo $?)" "got: $(creds)"

reset_state
jq -n --arg a "$(b64 ak-minio)" --arg s "$(b64 sk-minio)" \
    '{items:[{metadata:{name:"minio"},data:{MINIO_ROOT_USER:$a,MINIO_ROOT_PASSWORD:$s}}]}' > "$WORK/state/secrets.json"
expect "MinIO uppercase MINIO_ROOT_USER/PASSWORD" "$([ "$(creds)" = "0 minio ak-minio sk-minio" ]; echo $?)" "got: $(creds)"

reset_state
jq -n --arg a "$(b64 ak-low)" --arg s "$(b64 sk-low)" \
    '{items:[{metadata:{name:"minio-legacy"},data:{minio_root_user:$a,minio_root_password:$s}}]}' > "$WORK/state/secrets.json"
expect "MinIO lowercase minio_root_*" "$([ "$(creds)" = "0 minio-legacy ak-low sk-low" ]; echo $?)" "got: $(creds)"

reset_state
jq -n --arg a "$(b64 ak-conn)" --arg s "$(b64 sk-conn)" --arg a2 "$(b64 ak-pipe)" --arg s2 "$(b64 sk-pipe)" \
    '{items:[{metadata:{name:"aws-connection-x"},data:{AWS_ACCESS_KEY_ID:$a,AWS_SECRET_ACCESS_KEY:$s}},
             {metadata:{name:"pipelines-s3-credentials"},data:{AWS_ACCESS_KEY_ID:$a2,AWS_SECRET_ACCESS_KEY:$s2}}]}' > "$WORK/state/secrets.json"
expect "AWS_* secret: pipelines-s3-credentials preferred over aws-connection-*" "$([ "$(creds)" = "0 pipelines-s3-credentials ak-pipe sk-pipe" ]; echo $?)" "got: $(creds)"

reset_state
jq -n --arg a "$(b64 ak-plain)" --arg s "$(b64 sk-plain)" \
    '{items:[{metadata:{name:"some-conn"},data:{accesskey:$a,secretkey:$s}}]}' > "$WORK/state/secrets.json"
expect "accesskey/secretkey fallback" "$([ "$(creds)" = "0 some-conn ak-plain sk-plain" ]; echo $?)" "got: $(creds)"

reset_state
jq -n --arg d "$(b64 whatever)" '{items:[{metadata:{name:"unrelated"},data:{foo:$d}}]}' > "$WORK/state/secrets.json"
GOT=$(creds)
expect "no credentials -> rc 1, nothing exported" "$([ "$GOT" = "1   " ]; echo $?)" "got: $GOT"

################################################################################
echo "== 30: workbench restart / clone / token reuse =="
################################################################################
# 30a. env change deletes the pod and WAITS for the replacement to be Ready
reset_state
echo nb1 > "$WORK/state/nbs"; echo '{"A":"1"}' > "$WORK/state/cm-data"
set_pod_seq "Running,True,,uid1" "Running,True,ts,uid1" "-" "Running,False,,uid2" "Running,True,,uid2"
run /bin/bash -c "source '$ROOT_DIR/lib/functions/notebook-env.sh'; _restart_notebooks_on_env_change test-ns"
expect "restart: rc 0 and replacement pod reported Ready" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'restarted and Ready'; echo $?)" "rc=$RC $OUT"
expect "restart: waited through terminating/missing/NotReady pod states" "$([ "$(cat "$WORK/state/pod-n")" -ge 5 ]; echo $?)" "polls=$(cat "$WORK/state/pod-n")"
expect "restart: exactly one pod delete" "$([ "$(log_count '^delete pod')" -eq 1 ]; echo $?)"
# second call, same data: no restart
run /bin/bash -c "source '$ROOT_DIR/lib/functions/notebook-env.sh'; _restart_notebooks_on_env_change test-ns"
expect "restart: unchanged env -> no second delete" "$([ "$RC" -eq 0 ] && [ "$(log_count '^delete pod')" -eq 1 ]; echo $?)" "rc=$RC deletes=$(log_count '^delete pod')"

# 30a'. timeout: warns, still rc 0
reset_state
echo nb1 > "$WORK/state/nbs"; echo '{"A":"1"}' > "$WORK/state/cm-data"
set_pod_seq "Running,True,,uid1" "Running,True,ts,uid1"
run /bin/bash -c "export NOTEBOOK_ENV_RESTART_TIMEOUT=3; source '$ROOT_DIR/lib/functions/notebook-env.sh'; _restart_notebooks_on_env_change test-ns"
expect "restart: timeout -> warning, rc 0" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'Timed out'; echo $?)" "rc=$RC $OUT"

# 30a''. Pending (not Ready) workbench is deleted but not waited on
reset_state
echo nb1 > "$WORK/state/nbs"; echo '{"A":"1"}' > "$WORK/state/cm-data"
set_pod_seq "Pending,False,,uid1"
run /bin/bash -c "source '$ROOT_DIR/lib/functions/notebook-env.sh'; _restart_notebooks_on_env_change test-ns"
expect "restart: Pending pod not waited on" "$([ "$RC" -eq 0 ] && [ "$(cat "$WORK/state/pod-n")" -le 2 ]; echo $?)" "rc=$RC polls=$(cat "$WORK/state/pod-n")"

# 30b. clone_if_missing
WB_SRC="source '$ROOT_DIR/lib/functions/workbench.sh'"
reset_state
set_pod_seq "Pending,False,,u1"
run /bin/bash -c "$WB_SRC; clone_if_missing test-ns wb"
expect "clone_if_missing: Pending pod -> rc 0, no exec" "$([ "$RC" -eq 0 ] && [ "$(log_count '^exec')" -eq 0 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,2026-01-01T00:00:00Z,u1"
run /bin/bash -c "$WB_SRC; clone_if_missing test-ns wb"
expect "clone_if_missing: terminating pod -> rc 0, no exec" "$([ "$RC" -eq 0 ] && [ "$(log_count '^exec')" -eq 0 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,,u1"
run /bin/bash -c "$WB_SRC; clone_if_missing test-ns wb"
expect "clone_if_missing: Running pod -> clones, rc 0" "$([ "$RC" -eq 0 ] && [ "$(log_count 'git clone')" -ge 1 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,,u1"
run /bin/bash -c "export CLONE_RC=1; $WB_SRC; clone_if_missing test-ns wb"
expect "clone_if_missing: clone failure -> rc 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"

# 30c. clone_repo_in_workbench waits out a terminating pod
reset_state
set_pod_seq "Running,True,2026-01-01T00:00:00Z,u1" "Running,True,2026-01-01T00:00:00Z,u1" "Running,True,,u2"
run /bin/bash -c "$WB_SRC; clone_repo_in_workbench test-ns wb"
expect "clone_repo: terminating pod -> waits, then clones, rc 0" "$([ "$RC" -eq 0 ] && [ "$(log_count 'git clone')" -ge 1 ] && [ "$(cat "$WORK/state/pod-n")" -ge 3 ]; echo $?)" "rc=$RC polls=$(cat "$WORK/state/pod-n")"
reset_state
set_pod_seq "Running,True,2026-01-01T00:00:00Z,u1"
run /bin/bash -c "export CLONE_WAIT_TIMEOUT=20; $WB_SRC; clone_repo_in_workbench test-ns wb"
expect "clone_repo: never-ready pod -> rc 1, no clone" "$([ "$RC" -eq 1 ] && [ "$(log_count 'git clone')" -eq 0 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,,u1"
run /bin/bash -c "$WB_SRC; wait_for_workbench test-ns wb 20"
expect "wait_for_workbench: Running/True/ -> rc 0" "$([ "$RC" -eq 0 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,2026-01-01T00:00:00Z,u1"
run /bin/bash -c "$WB_SRC; wait_for_workbench test-ns wb 20"
expect "wait_for_workbench: terminating pod is not 'ready'" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"

# 30d. EvalHub token reuse (JWT assembled at runtime)
b64url() { base64 | tr -d '\n=' | tr '+/' '-_'; }
mk_jwt() {   # <sa-name> <sa-uid> <exp-epoch>
    local h p
    h=$(printf '{"alg":"none"}' | b64url)
    p=$(printf '{"exp":%s,"kubernetes.io":{"serviceaccount":{"name":"%s","uid":"%s"}}}' "$3" "$1" "$2" | b64url)
    printf '%s.%s.sig' "$h" "$p"
}
NOW=$(date +%s)
inject() {   # $1=jwt $2=current SA uid [env assignments...]
    reset_state
    touch "$WORK/state/svc"
    printf '%s' "$1" > "$WORK/state/old-token"
    printf '%s' "$2" > "$WORK/state/sa-uid"
    local jwt="$1"; shift 2
    run /bin/bash -c "$* source '$ROOT_DIR/lib/functions/notebook-env.sh'; inject_notebook_env test-ns"
    ARGS_FILE="$WORK/state/cm-args"
    JWT_USED="$jwt"
}
J=$(mk_jwt lmeval-sa sa-uid-1 $((NOW + 2592000)))
inject "$J" sa-uid-1 ""
expect "evalhub: matching JWT is reused (no 'create token')" "$([ "$(log_count '^create token')" -eq 0 ] && printf '%s' "$OUT" | grep -q 'Reusing existing EvalHub token'; echo $?)" "$OUT"
expect "evalhub: reused value is what lands in notebook-env" "$(grep -qxF -e "--from-literal=EVALHUB_AUTH_TOKEN=$J" "$ARGS_FILE"; echo $?)"
expect "evalhub: token value never printed" "$(printf '%s' "$OUT" | grep -qF "$J"; [ $? -ne 0 ]; echo $?)"
inject "$J" other-uid ""
expect "evalhub: SA uid mismatch -> mint" "$([ "$(log_count '^create token lmeval-sa')" -eq 1 ]; echo $?)"
J2=$(mk_jwt lmeval-sa sa-uid-1 $((NOW + 1000)))
inject "$J2" sa-uid-1 ""
expect "evalhub: near expiry -> mint" "$([ "$(log_count '^create token lmeval-sa')" -eq 1 ]; echo $?)"
J3=$(mk_jwt evalhub-service sa-uid-1 $((NOW + 2592000)))
inject "$J3" sa-uid-1 ""
expect "evalhub: JWT for a different SA name -> mint" "$([ "$(log_count '^create token lmeval-sa')" -eq 1 ]; echo $?)"
inject "$J" sa-uid-1 "export EVALHUB_TOKEN_ROTATE=1;"
expect "evalhub: EVALHUB_TOKEN_ROTATE=1 forces mint" "$([ "$(log_count '^create token lmeval-sa')" -eq 1 ]; echo $?)"
inject "not-a-jwt" sa-uid-1 ""
expect "evalhub: garbage token -> mint, no crash" "$([ "$RC" -eq 0 ] && [ "$(log_count '^create token lmeval-sa')" -eq 1 ]; echo $?)" "rc=$RC"

################################################################################
echo
echo "$((TOTAL - FAILED))/$TOTAL passed${SKIPPED:+, $SKIPPED skipped}"
[ "$FAILED" -eq 0 ]
