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
#   TRK-029  Model Registry endpoint/access resolution, pipeline-demo deploy
#       wiring, KFP pipeline YAML parity, Elyra register notebook, model
#       catalog registry call (Route + Bearer token + HTTP status)
#   TRK-036  dcgm-exporter 4.9 metric rename: dashboard dual-name/scaling guards,
#       fix-dcgm-exporter-metrics.sh apply/revert/status paths, opt-in installer hook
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
    "get modelregistries.modelregistry.opendatahub.io") cat "$S/mr-name" 2>/dev/null || exit 1; exit 0 ;;
    "get svc")
        case "$jp" in
            *spec.ports*) cat "$S/svc-ports" 2>/dev/null; exit 0 ;;
        esac
        [ -f "$S/svc" ] && exit 0; exit 1 ;;
    "get route") cat "$S/routes" 2>/dev/null; exit 0 ;;
    "get dspa") echo True; exit 0 ;;
    "get hardwareprofile")
        [ -f "$S/hwp" ] || exit 1
        case "$jp" in *resourceVersion*) cat "$S/hwp" ;; esac
        exit 0 ;;
    "get llminferenceservice") echo True; exit 0 ;;
    "get csv") cat "$S/csv" 2>/dev/null; exit 0 ;;
    "get ingresses.config.openshift.io") echo apps.test; exit 0 ;;
    "get role") cat "$S/roles" 2>/dev/null; exit 0 ;;
    "whoami -t") cat "$S/whoami-token" 2>/dev/null || exit 1; exit 0 ;;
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
    "patch datasciencecluster")
        pf=""; pp=""
        for a in "$@"; do [ "$pp" = "--patch-file" ] && pf="$a"; pp="$a"; done
        [ -n "$pf" ] && cat "$pf" > "$S/dsc-patch"
        exit 0 ;;
    "apply -f") if [ "$3" = "-" ]; then cat > "$S/applied"; else cp "$3" "$S/applied" 2>/dev/null; fi; grep -q 'kind: HardwareProfile' "$S/applied" 2>/dev/null && echo 888 > "$S/hwp"; exit "${OC_APPLY_RC:-0}" ;;
    "apply -n") cat > /dev/null; exit "${OC_APPLY_RC:-0}" ;;
    "exec "*|"exec"*)
        case "$*" in
            *"git clone"*|*"git fetch"*|*"fetch -q --depth"*) exit "${CLONE_RC:-0}" ;;
            *"rev-parse HEAD"*) echo "${HEAD_SHA:-}"; exit 0 ;;
            *) echo "${REPO_EXISTS:-no}"; exit 0 ;;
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

# 30c2. pinned ref clone
reset_state
set_pod_seq "Running,True,,u1"
run /bin/bash -c "$WB_SRC; clone_repo_in_workbench test-ns wb https://example.invalid/r.git rdir v0.1.0"
expect "clone_repo: ref -> fetch+detach, no git clone, rc 0" "$([ "$RC" -eq 0 ] && [ "$(log_count 'git clone')" -eq 0 ] && [ "$(log_count 'checkout -q --detach FETCH_HEAD')" -ge 1 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,,u1"
run /bin/bash -c "export CLONE_RC=1; $WB_SRC; clone_repo_in_workbench test-ns wb https://example.invalid/r.git rdir v0.1.0"
expect "clone_repo: ref fetch failure -> rc 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC"
reset_state
set_pod_seq "Running,True,,u1"
FAKE40=$(printf 'a%.0s' $(seq 1 40))
run /bin/bash -c "export REPO_EXISTS=yes HEAD_SHA=bbbb; $WB_SRC; clone_repo_in_workbench test-ns wb https://example.invalid/r.git rdir $FAKE40"
expect "clone_repo: existing repo, HEAD != pinned SHA -> warns, rc 0, no reset" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'expected pinned' && [ "$(log_count 'checkout')" -eq 0 ]; echo $?)" "rc=$RC $OUT"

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
echo "== TRK-029: Model Registry endpoint/access =="
################################################################################
MR_SRC="source '$ROOT_DIR/lib/utils/colors.sh'; source '$ROOT_DIR/lib/functions/model-registry.sh'"
mr_resolve() {   # prints "rc|URL|AUTH|CA|NAME"
    /bin/bash -c "$MR_SRC; resolve_model_registry_endpoint rhoai-model-registries </dev/null >/dev/null 2>&1; echo \"\$?|\$MODEL_REGISTRY_URL|\$MODEL_REGISTRY_AUTH|\$MODEL_REGISTRY_CA|\$MODEL_REGISTRY_NAME\"" 2>/dev/null
}
reset_state
echo model-registry > "$WORK/state/mr-name"
printf 'https-api=8443\n' > "$WORK/state/svc-ports"
printf 'https-api=model-registry-https.apps.test\nhttp-api=model-registry-http.apps.test\n' > "$WORK/state/routes"
GOT=$(mr_resolve)
expect "registry: https-api + Route -> Route URL, token, workbench CA" "$([ "$GOT" = "0|https://model-registry-https.apps.test|token|/etc/pki/tls/custom-certs/ca-bundle.crt|model-registry" ]; echo $?)" "got: $GOT"

reset_state
echo model-registry > "$WORK/state/mr-name"
printf 'https-api=8443\n' > "$WORK/state/svc-ports"
GOT=$(mr_resolve)
expect "registry: https-api, no Route -> .svc:8443 + service CA" "$([ "$GOT" = "0|https://model-registry.rhoai-model-registries.svc:8443|token|/var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt|model-registry" ]; echo $?)" "got: $GOT"

reset_state
echo model-registry > "$WORK/state/mr-name"
printf 'http-api=8080\n' > "$WORK/state/svc-ports"
GOT=$(mr_resolve)
expect "registry: http-api only -> http .svc:8080, AUTH=none" "$([ "$GOT" = "0|http://model-registry.rhoai-model-registries.svc:8080|none||model-registry" ]; echo $?)" "got: $GOT"

reset_state
GOT=$(mr_resolve)
expect "registry: no registry -> rc 1, vars empty" "$([ "$GOT" = "1||||" ]; echo $?)" "got: $GOT"

reset_state
echo "role.rbac.authorization.k8s.io/registry-user-model-registry" > "$WORK/state/roles"
run /bin/bash -c "$MR_SRC; grant_model_registry_access pipeline-demo model-registry rhoai-model-registries"
APPLIED=$(cat "$WORK/state/applied" 2>/dev/null)
expect "registry grant: RoleBinding rendered for the project group" "$([ "$RC" -eq 0 ] && printf '%s' "$APPLIED" | grep -q 'name: model-registry-pipeline-demo-sa-access' && printf '%s' "$APPLIED" | grep -q 'system:serviceaccounts:pipeline-demo' && printf '%s' "$APPLIED" | grep -q 'rhoai-toolkit/registry-access-for: pipeline-demo' && printf '%s' "$APPLIED" | grep -q 'name: registry-user-model-registry' && ! printf '%s' "$APPLIED" | grep -q '\${'; echo $?)" "rc=$RC $OUT $APPLIED"

reset_state
run /bin/bash -c "$MR_SRC; grant_model_registry_access pipeline-demo model-registry rhoai-model-registries"
expect "registry grant: no Role -> rc 1, 'Manage permissions' hint" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'Manage permissions' && [ ! -s "$WORK/state/applied" ]; echo $?)" "rc=$RC $OUT"

# --- pipeline-demo deploy.sh wiring ---------------------------------------------
reset_state
run /bin/bash "$ROOT_DIR/demo/pipeline-demo/deploy.sh" --delete -n trk-ns
expect "pipeline-demo --delete: removes registry RoleBinding by label" "$([ "$RC" -eq 0 ] && grep -qF 'delete rolebinding -n rhoai-model-registries -l rhoai-toolkit/registry-access-for=trk-ns' "$STUB_LOG"; echo $?)" "rc=$RC $OUT"
PD_DEPLOY="$ROOT_DIR/demo/pipeline-demo/deploy.sh"
expect "pipeline-demo deploy.sh: no hardcoded svc:8080 registry URL" "$(grep -q 'svc:8080' "$PD_DEPLOY"; [ $? -ne 0 ]; echo $?)"
expect "pipeline-demo deploy.sh: grants registry access" "$(grep -q 'grant_model_registry_access' "$PD_DEPLOY"; echo $?)"
expect "pipeline-demo deploy.sh: compiles KFP without a registry URL baked in" "$(grep -q 'env -u MODEL_REGISTRY_URL' "$PD_DEPLOY"; echo $?)"

# --- KFP pipeline YAML parity: compiled YAML must embed the current source -------
PD_YAML="$ROOT_DIR/demo/pipeline-demo/loan-pipeline.yaml"
PD_PY="$ROOT_DIR/demo/pipeline-demo/pipeline-kfp.py"
if [ -n "$REAL_YQ" ]; then
    "$REAL_YQ" -o json "$PD_YAML" > "$WORK/loan-pipeline.json" 2>/dev/null
    PARITY=$(python3 -I - "$PD_PY" "$WORK/loan-pipeline.json" <<'PYEOF' 2>&1
import ast, json, sys
src = open(sys.argv[1]).read()
doc = json.load(open(sys.argv[2]))
tree = ast.parse(src)
funcs = {n.name: n for n in tree.body if isinstance(n, ast.FunctionDef)}
lines = src.splitlines()
pre = "\nimport kfp\nfrom kfp import dsl\nfrom kfp.dsl import *\nfrom typing import *\n\n"
bad = []
execs = doc["deploymentSpec"]["executors"]
for ex, fn in (("exec-data-prep", "data_prep"), ("exec-train-model", "train_model"),
               ("exec-evaluate-model", "evaluate_model"), ("exec-register-model", "register_model")):
    node = funcs[fn]
    body = "\n".join(lines[node.lineno - 1:node.end_lineno])
    want = pre + body + "\n\n"  # KFP appends the source's own newline plus one more
    got = execs[ex]["container"]["command"][-1]  # embedded source: last command element (index 6)
    if got != want:
        bad.append(ex)
default = doc["root"]["inputDefinitions"]["parameters"]["registry_url"].get("defaultValue")
if default != "":
    bad.append("registry_url default=%r" % (default,))
print("MISMATCH " + ",".join(bad) if bad else "OK")
PYEOF
)
    expect "loan-pipeline.yaml embeds current pipeline-kfp.py components; registry_url default empty" "$([ "$PARITY" = "OK" ]; echo $?)" "$PARITY"
else
    skip "loan-pipeline.yaml parity (mikefarah yq v4 not installed)"
fi

# --- Elyra 04-register notebook --------------------------------------------------
NB04="$ROOT_DIR/demo/pipeline-demo/pipeline-elyra/04-register.ipynb"
NBCHK=$(python3 -I -c "
import json, ast, sys
nb = json.load(open(sys.argv[1]))
for c in nb['cells']:
    if c['cell_type'] == 'code':
        ast.parse(''.join(c['source']))
print('ok', nb['nbformat'], nb['nbformat_minor'])
" "$NB04" 2>&1)
expect "04-register.ipynb: valid JSON, code cells parse (nbformat 4.4)" "$([ "$NBCHK" = "ok 4 4" ]; echo $?)" "$NBCHK"
expect "04-register.ipynb: no hardcoded registry host/port" "$(grep -q ':8080\|team-models' "$NB04"; [ $? -ne 0 ]; echo $?)"
expect "04-register.ipynb: Bearer auth and raise_for_status" "$(grep -q 'raise_for_status' "$NB04" && grep -q 'Authorization' "$NB04"; echo $?)"

# --- model catalog: catalog_add_from_registry -------------------------------------
cat > "$WORK/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_STATE/curl.log"
cat "$STUB_STATE/curl-body" 2>/dev/null
printf '\n%s\n' "$(cat "$STUB_STATE/curl-code" 2>/dev/null || echo 200)"
EOF
chmod +x "$WORK/bin/curl"
catalog_registry_setup() {
    reset_state
    echo model-registry > "$WORK/state/mr-name"
    printf 'https-api=8443\n' > "$WORK/state/svc-ports"
    printf 'https-api=model-registry-https.apps.test\n' > "$WORK/state/routes"
    echo '{"items":[]}' > "$WORK/state/curl-body"
}
CAT_RUN="source '$ROOT_DIR/lib/functions/model-catalog.sh'; catalog_add_from_registry"
catalog_registry_setup
echo tok-abc > "$WORK/state/whoami-token"
run /bin/bash -c "$CAT_RUN"
expect "catalog registry: Route URL + Bearer token used, rc 0" "$([ "$RC" -eq 0 ] && grep -qF 'https://model-registry-https.apps.test/api/model_registry/v1alpha3/registered_models' "$WORK/state/curl.log" && grep -qF 'Authorization: Bearer tok-abc' "$WORK/state/curl.log"; echo $?)" "rc=$RC $OUT"

catalog_registry_setup
run /bin/bash -c "$CAT_RUN"
expect "catalog registry: empty token -> rc 1, no curl call" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'oc whoami -t' && [ ! -f "$WORK/state/curl.log" ]; echo $?)" "rc=$RC $OUT"

catalog_registry_setup
echo tok-abc > "$WORK/state/whoami-token"
echo 403 > "$WORK/state/curl-code"
run /bin/bash -c "$CAT_RUN"
expect "catalog registry: HTTP 403 -> rc 1, registry-user hint" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'registry-user'; echo $?)" "rc=$RC $OUT"

################################################################################
echo
echo "== pipeline-demo: DSPA upload + first run =="
################################################################################
mkdir -p "$WORK/bin-pipe"
cat > "$WORK/bin-pipe/curl" <<'EOF'
#!/bin/bash
# Stub curl for the DSPA REST API: canned JSON by URL, argv log in api.log
S="$STUB_STATE"
printf '%s\n' "$*" >> "$S/api.log"
method=GET; url=""; prev=""; has_o=0
for a in "$@"; do
    case "$prev" in
        -X) method="$a" ;;
        -d) printf '%s' "$a" > "$S/run-body.json" ;;
    esac
    [ "$a" = "-o" ] && has_o=1
    prev="$a"; url="$a"
done
if [ "$has_o" -eq 1 ]; then printf '200'; exit 0; fi
case "$method $url" in
    *healthz*) body='{}' ;;
    "POST "*/pipelines/upload*) body=$(cat "$S/upload.json") ;;
    "GET "*/versions*) body=$(cat "$S/versions.json") ;;
    "GET "*/pipelines\?*) body=$(cat "$S/pipelines.json") ;;
    "GET "*/runs*) body=$(cat "$S/runs.json") ;;
    "POST "*/runs) body=$(cat "$S/runcreate.json") ;;
    *) body='{}' ;;
esac
printf '%s\n%s\n' "$body" "200"
EOF
chmod +x "$WORK/bin-pipe/curl"

PD_FN="$WORK/pd-fn.sh"
sed -n '/^pipeline_demo_autostart()/,/^}/p' "$ROOT_DIR/demo/pipeline-demo/deploy.sh" > "$PD_FN"
expect "extracted pipeline_demo_autostart" "$([ -s "$PD_FN" ]; echo $?)"

# pd_setup <pipelines-json> <runs-json> [s3-access-key] [s3-secret]
pd_setup() {
    reset_state
    echo "dspa.apps.test" > "$WORK/state/routes"
    echo tok-abc > "$WORK/state/whoami-token"
    printf '%s' "$1" > "$WORK/state/pipelines.json"
    printf '%s' "$2" > "$WORK/state/runs.json"
    echo '{"pipeline_versions":[{"pipeline_version_id":"v-old","created_at":"2026-01-01T00:00:00Z"},{"pipeline_version_id":"v-new","created_at":"2026-02-01T00:00:00Z"}]}' > "$WORK/state/versions.json"
    echo '{"pipeline_id":"p-new"}' > "$WORK/state/upload.json"
    echo '{"run_id":"r-1","state":"PENDING"}' > "$WORK/state/runcreate.json"
    jq -n --arg a "$(printf '%s' "${3:-admin}" | base64 | tr -d '\n')" --arg s "$(printf '%s' "${4:-admin123}" | base64 | tr -d '\n')" \
        '{items:[{metadata:{name:"pipelines-s3-credentials"},data:{AWS_ACCESS_KEY_ID:$a,AWS_SECRET_ACCESS_KEY:$s}}]}' > "$WORK/state/secrets.json"
}
# pd_run [DO_RUN]
pd_run() {
    run /bin/bash -c "PATH='$WORK/bin-pipe':\$PATH; source '$ROOT_DIR/lib/utils/colors.sh'; source '$ROOT_DIR/lib/functions/pipeline-server.sh'; source '$PD_FN'; NAMESPACE=t-ns SCRIPT_DIR='$ROOT_DIR/demo/pipeline-demo' S3_EP=http://s3.test:8333 MODEL_REGISTRY_URL=https://reg.test:8443 DO_RUN=${1:-true}; PIPELINE_RESULT=''; pipeline_demo_autostart; rc=\$?; echo \"RESULT=\$PIPELINE_RESULT\"; exit \$rc"
}
PD_EXISTING='{"pipelines":[{"pipeline_id":"p-exist","name":"loan-approval-training","display_name":"loan-approval-training"}]}'
PD_NONE='{"pipelines":[]}'

pd_setup "$PD_EXISTING" '{"runs":[]}'
pd_run
expect "pipeline-demo: existing pipeline -> no upload POST" "$([ "$RC" -eq 0 ] && ! grep -q 'pipelines/upload' "$WORK/state/api.log"; echo $?)" "rc=$RC $OUT"

pd_setup "$PD_NONE" '{"runs":[]}'
pd_run
expect "pipeline-demo: missing pipeline -> POST upload with uploadfile and name" "$([ "$RC" -eq 0 ] && grep -q 'POST' "$WORK/state/api.log" && grep -q 'pipelines/upload?name=loan-approval-training' "$WORK/state/api.log" && grep -q 'uploadfile=@.*loan-pipeline.yaml' "$WORK/state/api.log"; echo $?)" "rc=$RC $OUT"
expect "pipeline-demo: run uses the pipeline just uploaded and its newest version" "$(jq -e '.pipeline_version_reference.pipeline_id=="p-new" and .pipeline_version_reference.pipeline_version_id=="v-new"' "$WORK/state/run-body.json" >/dev/null 2>&1; echo $?)" "$(cat "$WORK/state/run-body.json" 2>/dev/null)"

pd_setup "$PD_EXISTING" '{"runs":[{"run_id":"r-old","pipeline_version_reference":{"pipeline_id":"p-exist"}}]}'
pd_run
expect "pipeline-demo: existing run -> no POST /runs" "$([ "$RC" -eq 0 ] && [ ! -f "$WORK/state/run-body.json" ] && printf '%s' "$OUT" | grep -q 'already exists'; echo $?)" "rc=$RC $OUT"

pd_setup "$PD_EXISTING" '{"runs":[]}'
pd_run
expect "pipeline-demo: run body has version reference, registry_url and s3_endpoint" "$(jq -e '.pipeline_version_reference.pipeline_id=="p-exist" and .runtime_config.parameters.registry_url=="https://reg.test:8443" and .runtime_config.parameters.s3_endpoint=="http://s3.test:8333" and .runtime_config.parameters.model_name=="loan-approval-kfp" and .runtime_config.parameters.s3_bucket=="models"' "$WORK/state/run-body.json" >/dev/null 2>&1; echo $?)" "$(cat "$WORK/state/run-body.json" 2>/dev/null)"
expect "pipeline-demo: run never logs the bearer token" "$(printf '%s' "$OUT" | grep -q 'tok-abc'; [ $? -ne 0 ]; echo $?)"

pd_setup "$PD_EXISTING" '{"runs":[]}'
pd_run false
expect "pipeline-demo: DO_RUN=false -> no POST /runs" "$([ "$RC" -eq 0 ] && [ ! -f "$WORK/state/run-body.json" ] && printf '%s' "$OUT" | grep -q 'run not started'; echo $?)" "rc=$RC $OUT"
run /bin/bash "$ROOT_DIR/demo/pipeline-demo/deploy.sh" -h
expect "pipeline-demo deploy.sh: -h documents --no-run and --no-pipeline" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q -e '--no-run' && printf '%s' "$OUT" | grep -q -e '--no-pipeline'; echo $?)" "rc=$RC $OUT"

pd_setup "$PD_EXISTING" '{"runs":[]}'
rm -f "$WORK/state/whoami-token"
pd_run
expect "pipeline-demo: empty token -> warning, rc 0, no API call" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'oc whoami -t' && [ ! -f "$WORK/state/api.log" ]; echo $?)" "rc=$RC $OUT"

pd_setup "$PD_EXISTING" '{"runs":[]}' custom-user custom-pass
pd_run
expect "pipeline-demo: non-default S3 credentials -> run skipped, no secrets printed" "$([ "$RC" -eq 0 ] && [ ! -f "$WORK/state/run-body.json" ] && printf '%s' "$OUT" | grep -q 'not the demo defaults' && ! printf '%s' "$OUT" | grep -q 'custom-pass'; echo $?)" "rc=$RC $OUT"

################################################################################
echo
echo "== deploy-maas-model.sh: hardware profile ensure + annotate =="
################################################################################
# idx <pattern>: first line number in the stub log matching a fixed string
log_idx() { grep -nF -- "$1" "$STUB_LOG" | head -1 | cut -d: -f1; }
reset_state
run /bin/bash "$ROOT_DIR/scripts/deploy-maas-model.sh" --model simulator -n hwp-test
I_ENS=$(log_idx "hardware-profile-default.yaml")
I_APPLY=$(log_idx "apply -k")
I_ANN=$(log_idx "annotate llminferenceservice simulator -n hwp-test opendatahub.io/hardware-profile-resource-version=888")
expect "deploy-maas-model: missing default-profile is created before apply -k" "$([ "$RC" -eq 0 ] && [ -n "$I_ENS" ] && [ -n "$I_APPLY" ] && [ "$I_ENS" -lt "$I_APPLY" ] && grep -q 'name: default-profile' "$WORK/state/applied"; echo $?)" "rc=$RC ens=$I_ENS apply=$I_APPLY $(tail -5 <<<"$OUT")"
expect "deploy-maas-model: resource-version annotation set after apply -k" "$([ -n "$I_ANN" ] && [ -n "$I_APPLY" ] && [ "$I_ANN" -gt "$I_APPLY" ]; echo $?)" "ann=$I_ANN apply=$I_APPLY"

reset_state
echo 777 > "$WORK/state/hwp"
run /bin/bash "$ROOT_DIR/scripts/deploy-maas-model.sh" --model qwen3-8b -n hwp-test
expect "deploy-maas-model: existing gpu-profile is not re-applied; its RV is annotated" "$([ "$RC" -eq 0 ] && ! grep -q 'hardware-profile-gpu.yaml' "$STUB_LOG" && grep -qF 'annotate llminferenceservice qwen3-8b -n hwp-test opendatahub.io/hardware-profile-resource-version=777' "$STUB_LOG"; echo $?)" "rc=$RC $(tail -5 <<<"$OUT")"

################################################################################
echo
echo "== hardware profile guards =="
################################################################################
HWP_BAD=$(grep -rnE 'hardware-profile-name:[[:space:]]*"?nvidia-gpu"?[[:space:]]*$' "$ROOT_DIR/lib" "$ROOT_DIR/demo" "$ROOT_DIR/scripts" 2>/dev/null)
expect "no manifest references the nonexistent hardware profile nvidia-gpu" "$([ -z "$HWP_BAD" ]; echo $?)" "$HWP_BAD"

# Every InferenceService / LLMInferenceService manifest carries hardware-profile-name (or a HW_* placeholder)
HWP_MISSING=""
while IFS= read -r f; do
    case "$f" in
        */demo/dra-gpu-demo/*|*/demo/lemonade-trustyai-demo/*|*/demo/agentic-platform-demo/deploy/07-guardrails.yaml) continue ;;
    esac
    grep -qE 'hardware-profile-name|HW_ANNOTATIONS|HW_PROFILE_ANNOTATIONS' "$f" || HWP_MISSING="$HWP_MISSING ${f#$ROOT_DIR/}"
done < <(grep -rlE '^kind: (LLM)?InferenceService[[:space:]]*$' "$ROOT_DIR/lib/manifests" "$ROOT_DIR/demo" --include='*.yaml' --include='*.tmpl' --include='*.yml' 2>/dev/null)
expect "every ISVC/LLMISVC manifest sets hardware-profile-name (or a HW_* placeholder)" "$([ -z "$HWP_MISSING" ]; echo $?)" "missing:$HWP_MISSING"

# CPU models use default-profile, never a GPU profile
HWP_CPU_BAD=""
MAAS_MODELS=lib/manifests/maas/models
for f in demo/autorag-demo/manifests/bge-m3-embedding.yaml \
         demo/university-safeguard-demo/manifests/hap-detector-inferenceservice.yaml \
         demo/financial-loan-demo/manifests/predictive-inferenceservice.yaml.tmpl \
         lib/manifests/guardrails/internal-model-llmisvc.yaml \
         "$MAAS_MODELS"/simulator/llm/model.yaml \
         "$MAAS_MODELS"/simulator-disconnected/llm/model.yaml \
         "$MAAS_MODELS"/qwen3-06b/llm/model.yaml; do
    grep -q 'hardware-profile-name: default-profile' "$ROOT_DIR/$f" && ! grep -q 'gpu-profile' "$ROOT_DIR/$f" || HWP_CPU_BAD="$HWP_CPU_BAD $f"
done
expect "CPU model manifests use default-profile and never gpu-profile" "$([ -z "$HWP_CPU_BAD" ]; echo $?)" "bad:$HWP_CPU_BAD"

# GPU MaaS models use gpu-profile with the scheduling/resources the webhook would add
HWP_GPU_BAD=""
for m in qwen3-8b gemma gpt-oss-20b granite-tiny-gpu; do
    f="$ROOT_DIR/lib/manifests/maas/models/$m/llm/model.yaml"
    grep -q 'hardware-profile-name: gpu-profile' "$f" && grep -q 'nvidia.com/gpu.present: "true"' "$f" || HWP_GPU_BAD="$HWP_GPU_BAD $m"
done
expect "GPU MaaS models use gpu-profile with nodeSelector nvidia.com/gpu.present" "$([ -z "$HWP_GPU_BAD" ]; echo $?)" "bad:$HWP_GPU_BAD"

# Callers that render a ${HW_PROFILE_RV} manifest must list it in the explicit envsubst variable list
HWP_ENV_BAD=""
for f in demo/autorag-demo/deploy.sh lib/functions/university-safeguard.sh demo/financial-loan-demo/deploy.sh \
         lib/functions/rhoai.sh demo/setup-demo-model.sh scripts/deploy-qwen3-4b-with-tools.sh \
         demo/lib/coding-agents/coding-agents.sh; do
    grep -qE "'[^']*\\\$\{HW_PROFILE_RV\}[^']*'" "$ROOT_DIR/$f" || HWP_ENV_BAD="$HWP_ENV_BAD $f"
done
expect "envsubst variable lists of edited callers include \${HW_PROFILE_RV}" "$([ -z "$HWP_ENV_BAD" ]; echo $?)" "bad:$HWP_ENV_BAD"

# Rendered manifests keep no unsubstituted \${HW_PROFILE_RV}
HWP_RENDER_BAD=""
for f in demo/autorag-demo/manifests/bge-m3-embedding.yaml demo/university-safeguard-demo/manifests/hap-detector-inferenceservice.yaml \
         lib/manifests/guardrails/internal-model-llmisvc.yaml lib/manifests/model-deploy-tools/qwen3-4b-tools-llmisvc.yaml.tmpl; do
    out=$(NAMESPACE=t-ns HW_PROFILE_RV=42 VLLM_IMAGE=example.invalid/vllm-cpu:test envsubst '${NAMESPACE} ${HW_PROFILE_RV} ${VLLM_IMAGE}' < "$ROOT_DIR/$f")
    printf '%s' "$out" | grep -q 'hardware-profile-resource-version: "42"' && ! printf '%s' "$out" | grep -qF '${HW_PROFILE_RV}' && ! printf '%s' "$out" | grep -qF '${VLLM_IMAGE}' || HWP_RENDER_BAD="$HWP_RENDER_BAD $f"
done
expect "templated models render the resource-version annotation" "$([ -z "$HWP_RENDER_BAD" ]; echo $?)" "bad:$HWP_RENDER_BAD"

# ensure_hardware_profile: skips an existing profile, applies the matching manifest when missing, refuses unknown names
HWP_SRC="source '$ROOT_DIR/lib/utils/colors.sh'; source '$ROOT_DIR/lib/functions/hardware-profile.sh'"
reset_state; echo 5 > "$WORK/state/hwp"
run /bin/bash -c "$HWP_SRC; ensure_hardware_profile default-profile"
expect "ensure_hardware_profile: existing profile -> rc 0, nothing applied" "$([ "$RC" -eq 0 ] && ! grep -q 'apply' "$STUB_LOG"; echo $?)" "rc=$RC"
reset_state
run /bin/bash -c "$HWP_SRC; ensure_hardware_profile gpu-profile"
expect "ensure_hardware_profile: missing gpu-profile -> hardware-profile-gpu.yaml applied" "$([ "$RC" -eq 0 ] && grep -q 'hardware-profile-gpu.yaml' "$STUB_LOG"; echo $?)" "rc=$RC $OUT"
reset_state
run /bin/bash -c "$HWP_SRC; ensure_hardware_profile nvidia-gpu"
expect "ensure_hardware_profile: unknown profile -> rc 1" "$([ "$RC" -eq 1 ]; echo $?)" "rc=$RC $OUT"
reset_state; echo 5 > "$WORK/state/hwp"
run /bin/bash -c "$HWP_SRC; resolve_model_hardware_profile cpu t-ns; echo \"\$HW_PROFILE_NAME \$HW_PROFILE_NS \$HW_PROFILE_RV\""
expect "resolve_model_hardware_profile cpu -> default-profile coordinates exported" "$(printf '%s' "$OUT" | tail -1 | grep -qx 'default-profile redhat-ods-applications 5'; echo $?)" "rc=$RC $OUT"

echo "== TRK-036: dcgm-exporter 4.9 metric rename =="
MAN="$ROOT_DIR/lib/manifests"
DCGM_DASH="$MAN/dashboards/dcgm-exporter-dashboard.json $MAN/grafana/nvidia-dcgm-dashboard.json $MAN/grafana/nim-dashboard.json"
ALL_DASH=$(ls "$MAN"/dashboards/*.json "$MAN"/grafana/*.json)

# 1: every dashboard JSON (and the unpin patch) parses; the pin template renders valid JSON
JSON_BAD=""
for f in $ALL_DASH "$MAN/operators/dcgm-exporter-unpin-patch.json"; do jq empty "$f" >/dev/null 2>&1 || JSON_BAD="$JSON_BAD $f"; done
RENDERED=$(DCGM_EXPORTER_PIN_REPOSITORY=r DCGM_EXPORTER_PIN_IMAGE=i DCGM_EXPORTER_PIN_VERSION=v \
    envsubst '${DCGM_EXPORTER_PIN_REPOSITORY} ${DCGM_EXPORTER_PIN_IMAGE} ${DCGM_EXPORTER_PIN_VERSION}' < "$MAN/operators/dcgm-exporter-pin-patch.json.tmpl")
printf '%s' "$RENDERED" | jq -e '.spec.dcgmExporter | .repository and .image and .version' >/dev/null 2>&1 || JSON_BAD="$JSON_BAD pin-template"
expect "dashboard JSON and dcgm patch files are valid" "$([ -z "$JSON_BAD" ]; echo $?)" "bad:$JSON_BAD"

# Every expr/query/definition string in a dashboard
dash_strings() { jq -r '.. | objects | (.expr?, .query?, .definition?) | strings' "$@" 2>/dev/null; }

# 2: rename guard: any string with an old DCGM name also carries the mapped new name
DCGM_PAIRS="DEV_GPU_UTIL:DEV_GPU_UTIL_RATIO DEV_MEM_COPY_UTIL:DEV_MEMORY_UTIL_RATIO DEV_GPU_TEMP:DEV_GPU_TEMP_CELSIUS DEV_FB_USED:DEV_FB_USED_BYTES DEV_FB_FREE:DEV_FB_FREE_BYTES DEV_POWER_USAGE:DEV_BOARD_POWER_WATTS DEV_SM_CLOCK:DEV_SM_CLOCK_HERTZ DEV_MEM_CLOCK:DEV_MEMORY_CLOCK_HERTZ PROF_GR_ENGINE_ACTIVE:PROF_GR_ENGINE_UTIL_RATIO PROF_PIPE_TENSOR_ACTIVE:PROF_TENSOR_UTIL_RATIO PROF_DRAM_ACTIVE:PROF_DRAM_UTIL_RATIO DEV_TOTAL_ENERGY_CONSUMPTION:DEV_GPU_ENERGY_JOULES_TOTAL DEV_FB_TOTAL:DEV_FB_CAPACITY_BYTES"
RENAME_BAD=""
for f in $ALL_DASH; do
    dash_strings "$f" > "$WORK/dash-strings.txt"
    for pair in $DCGM_PAIRS; do
        old="DCGM_FI_${pair%%:*}"; new="DCGM_FI_${pair##*:}"
        while IFS= read -r str; do
            [ -z "$str" ] && continue
            if printf '%s' "$str" | grep -Eq "(^|[^A-Za-z0-9_])${old}(\$|[^A-Za-z0-9_])"; then
                printf '%s' "$str" | grep -Eq "(^|[^A-Za-z0-9_])${new}(\$|[^A-Za-z0-9_])" || RENAME_BAD="$RENAME_BAD $(basename "$f"):$old"
            fi
        done < "$WORK/dash-strings.txt"
    done
done
expect "dashboards: every old DCGM metric name has its renamed counterpart" "$([ -z "$RENAME_BAD" ]; echo $?)" "bad:$RENAME_BAD"

# 3: scaling guard (new names are ratios / bytes / hertz; panels keep their old units)
SCALE_BAD=""
for f in $DCGM_DASH; do
    dash_strings "$f" > "$WORK/dash-strings.txt"
    while IFS= read -r str; do
        case "$str" in label_values\(*) continue ;; esac  # template variables list label values, no scaling
        case "$str" in
            *DCGM_FI_DEV_GPU_UTIL_RATIO*|*DCGM_FI_DEV_MEMORY_UTIL_RATIO*) printf '%s' "$str" | grep -qF '* 100' || SCALE_BAD="$SCALE_BAD util:$(basename "$f")" ;;
        esac
        case "$str" in
            *DCGM_FI_DEV_SM_CLOCK\{*) printf '%s' "$str" | grep -qF '* 1000000' || SCALE_BAD="$SCALE_BAD smclock:$(basename "$f")" ;;
        esac
    done < "$WORK/dash-strings.txt"
done
for f in "$MAN/dashboards/dcgm-exporter-dashboard.json" "$MAN/grafana/nvidia-dcgm-dashboard.json"; do
    dash_strings "$f" | grep 'DCGM_FI_DEV_FB_USED_BYTES' | grep -qF '/ 1048576' || SCALE_BAD="$SCALE_BAD fb:$(basename "$f")"
done
expect "dashboards: ratio, hertz and bytes names are scaled to the panel unit" "$([ -z "$SCALE_BAD" ]; echo $?)" "bad:$SCALE_BAD"

# Stub oc for the dcgm library: ClusterPolicy / CSV state in $STUB_STATE
mkdir -p "$WORK/bin-dcgm"
cat > "$WORK/bin-dcgm/oc" <<'STUBEOF'
#!/bin/bash
S="$STUB_STATE"
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1 $2" in
    "whoami "*) echo admin; exit 0 ;;
    "get csv") cat "$S/gpu-csv.json" 2>/dev/null; exit 0 ;;
    "get clusterpolicies.nvidia.com")
        if [ "$3" = "-o" ]; then cat "$S/cp-names" 2>/dev/null; else cat "$S/cp-dcgm" 2>/dev/null; fi
        exit 0 ;;
    "get gpuclusters.nvidia.com") cat "$S/gc-names" 2>/dev/null; exit 0 ;;
    "patch clusterpolicies.nvidia.com")
        pf=""; prev=""
        for a in "$@"; do [ "$prev" = "--patch-file" ] && pf="$a"; prev="$a"; done
        cp "$pf" "$S/patch-body"
        jq -r '[.spec.dcgmExporter.repository, .spec.dcgmExporter.image, .spec.dcgmExporter.version] | map(. // "") | join("|")' "$pf" > "$S/cp-dcgm"
        echo "clusterpolicy.nvidia.com/$3 patched"; exit 0 ;;
esac
exit 0
STUBEOF
chmod +x "$WORK/bin-dcgm/oc"

DCGM_NEW_IMG="nvcr.io/nvidia/k8s/dcgm-exporter:4.7.0-4.9.0-distroless@sha256:abc"
DCGM_OLD_IMG="nvcr.io/nvidia/k8s/dcgm-exporter:4.6.1-4.8.4-distroless"
dcgm_state() {  # <csv dcgm image> <override repo|image|version> [cp name, empty = no ClusterPolicy]
    reset_state
    jq -n --arg img "$1" '{items:[{metadata:{name:"gpu-operator-certified.v26.7.3"},spec:{version:"26.7.3",relatedImages:[{name:"dcgm-exporter-image",image:$img}]}}]}' > "$WORK/state/gpu-csv.json"
    printf '%s' "$2" > "$WORK/state/cp-dcgm"
    if [ -n "${3:-}" ]; then printf '%s\n' "$3" > "$WORK/state/cp-names"; else : > "$WORK/state/cp-names"; fi
    : > "$WORK/state/gc-names"
}
dcgm_fix() { run env PATH="$WORK/bin-dcgm:$PATH" /bin/bash "$ROOT_DIR/scripts/fix-dcgm-exporter-metrics.sh" "$@"; }
dcgm_patches() { grep -c '^patch ' "$STUB_LOG" 2>/dev/null || true; }
DCGM_LIB="source '$ROOT_DIR/lib/utils/colors.sh'; source '$ROOT_DIR/lib/functions/dcgm-exporter.sh'"

# 4: exporter version parsing
run /bin/bash -c "$DCGM_LIB; dcgm_exporter_version_from_image '$DCGM_NEW_IMG'; dcgm_exporter_version_from_image '$DCGM_OLD_IMG'; dcgm_ver_ge 4.9.0 4.9.0 && echo ge-eq; dcgm_ver_ge 4.8.4 4.9.0 || echo lt"
expect "dcgm: exporter version parsed from digest and plain tags, ver_ge compares" "$([ "$OUT" = "$(printf '4.9.0\n4.8.4\nge-eq\nlt')" ]; echo $?)" "$OUT"

# 5: apply on a 4.9 operator default with no override -> exactly one patch with the three fields
dcgm_state "$DCGM_NEW_IMG" "||" gpu-cluster-policy
dcgm_fix
expect "dcgm fix: 4.9 default, no override -> one patch, 3 fields, 'Pinned', rc 0" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 1 ] && printf '%s' "$OUT" | grep -q 'Pinned' && jq -e '.spec.dcgmExporter | .repository and .image and .version' "$WORK/state/patch-body" >/dev/null; echo $?)" "rc=$RC $OUT"
# 6: second apply is a no-op
: > "$STUB_LOG"
dcgm_fix
expect "dcgm fix: second apply -> no patch, 'already pinned'" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s' "$OUT" | grep -q 'already pinned'; echo $?)" "rc=$RC $OUT"
# 7: revert nulls the fields, a second revert is a no-op
: > "$STUB_LOG"
dcgm_fix --revert
expect "dcgm fix --revert: patch nulls repository/image/version" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 1 ] && jq -e '.spec.dcgmExporter | .repository == null and .image == null and .version == null' "$WORK/state/patch-body" >/dev/null; echo $?)" "rc=$RC $OUT"
: > "$STUB_LOG"
dcgm_fix --revert
expect "dcgm fix --revert twice: second is 'not pinned', no patch" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s' "$OUT" | grep -q 'not pinned'; echo $?)" "rc=$RC $OUT"

# 8: no ClusterPolicy
dcgm_state "$DCGM_NEW_IMG" "||" ""
dcgm_fix
expect "dcgm fix: no ClusterPolicy -> rc 0, no patch, message" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s' "$OUT" | grep -q 'No ClusterPolicy found'; echo $?)" "rc=$RC $OUT"

# 9: operator default exporter below 4.9 -> not needed
dcgm_state "$DCGM_OLD_IMG" "||" gpu-cluster-policy
dcgm_fix
expect "dcgm fix: default 4.8.4 -> 'not needed', no patch" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s' "$OUT" | grep -q 'not needed'; echo $?)" "rc=$RC $OUT"

# 10: a custom override is kept unless --force
dcgm_state "$DCGM_NEW_IMG" "example.test/dcgm|dcgm-exporter|5.0.0" gpu-cluster-policy
dcgm_fix
expect "dcgm fix: custom override -> skipped without --force" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s' "$OUT" | grep -q 'custom'; echo $?)" "rc=$RC $OUT"
dcgm_fix --force
expect "dcgm fix --force: custom override replaced" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 1 ]; echo $?)" "rc=$RC $OUT"

# 11: installer hook is opt-in: warns only unless DCGM_EXPORTER_PIN=true
dcgm_state "$DCGM_NEW_IMG" "||" gpu-cluster-policy
run env -u DCGM_EXPORTER_PIN PATH="$WORK/bin-dcgm:$PATH" /bin/bash -c "$DCGM_LIB; ensure_dcgm_exporter_pin"
expect "ensure_dcgm_exporter_pin (unset): no patch, warns with the fix command" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s' "$OUT" | grep -q 'fix-dcgm-exporter-metrics.sh' && printf '%s' "$OUT" | grep -q 'renames DCGM metrics'; echo $?)" "rc=$RC $OUT"
run env DCGM_EXPORTER_PIN=false PATH="$WORK/bin-dcgm:$PATH" /bin/bash -c "$DCGM_LIB; ensure_dcgm_exporter_pin"
expect "ensure_dcgm_exporter_pin (false): no patch" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ]; echo $?)" "rc=$RC $OUT"
run env DCGM_EXPORTER_PIN=true PATH="$WORK/bin-dcgm:$PATH" /bin/bash -c "$DCGM_LIB; ensure_dcgm_exporter_pin"
expect "ensure_dcgm_exporter_pin (DCGM_EXPORTER_PIN=true): pin patch applied" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 1 ]; echo $?)" "rc=$RC $OUT"

# 12: --dry-run prints the rendered patch and does not patch
dcgm_state "$DCGM_NEW_IMG" "||" gpu-cluster-policy
dcgm_fix --dry-run
expect "dcgm fix --dry-run: prints the JSON patch, no oc patch" "$([ "$RC" -eq 0 ] && [ "$(dcgm_patches)" = 0 ] && printf '%s\n' "$OUT" | grep '^{' | jq -e '.spec.dcgmExporter.version' >/dev/null; echo $?)" "rc=$RC $OUT"

# 13: wiring guard: installers call the opt-in hook
WIRE_BAD=""
for f in lib/functions/install-common.sh lib/functions/operators.sh scripts/create-gpu-machineset.sh; do
    grep -q 'ensure_dcgm_exporter_pin' "$ROOT_DIR/$f" || WIRE_BAD="$WIRE_BAD $f"
done
expect "GPU operator installers reference ensure_dcgm_exporter_pin" "$([ -z "$WIRE_BAD" ]; echo $?)" "bad:$WIRE_BAD"

# 14: syntax and help
SYN_BAD=""
for f in lib/functions/dcgm-exporter.sh scripts/fix-dcgm-exporter-metrics.sh lib/functions/install-common.sh lib/functions/operators.sh scripts/create-gpu-machineset.sh; do
    /bin/bash -n "$ROOT_DIR/$f" 2>/dev/null || SYN_BAD="$SYN_BAD $f"
done
run /bin/bash "$ROOT_DIR/scripts/fix-dcgm-exporter-metrics.sh" -h
expect "dcgm scripts: bash -n clean, -h lists --revert --status --dry-run" "$([ -z "$SYN_BAD" ] && [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q -- '--revert' && printf '%s' "$OUT" | grep -q -- '--status' && printf '%s' "$OUT" | grep -q -- '--dry-run'; echo $?)" "bad:$SYN_BAD rc=$RC"

################################################################################
echo "== TRK-121: vLLM image resolver =="
mkdir -p "$WORK/bin-vllm"
cat > "$WORK/bin-vllm/oc" <<'STUBEOF'
#!/bin/bash
S="$STUB_STATE"
printf '%s\n' "$*" >> "$STUB_LOG"
[ -f "$S/oc-fail" ] && exit 1
case "$1 $2" in
    "get csv") cat "$S/vllm-csv.json" 2>/dev/null; exit 0 ;;
    "get template") f="$S/tpl-$3.json"; if [ -f "$f" ]; then cat "$f"; exit 0; fi; exit 1 ;;
esac
if [ "$1" = "apply" ]; then cat > "$S/applied.yaml"; fi
exit 0
STUBEOF
chmod +x "$WORK/bin-vllm/oc"

VLLM_LIB="source '$ROOT_DIR/lib/functions/vllm-image.sh'"
VLLM_DEFS="$ROOT_DIR/lib/manifests/defaults/vllm-images.conf"
vllm_default() { grep "^$1=" "$VLLM_DEFS" | head -n 1 | cut -d= -f2-; }
# csv_state <phase> <related images as 'name=image' lines...> -> one CSV
vllm_csv() {  # <csv name> <phase> <name=image>...
    local cname="$1" phase="$2"; shift 2
    printf '%s\n' "$@" | jq -R 'select(length>0) | split("=") | {name: .[0], image: (.[1:] | join("="))}' | \
        jq -s --arg n "$cname" --arg p "$phase" '{metadata:{name:$n},status:{phase:$p},spec:{relatedImages:.}}'
}
vllm_csv_file() { jq -s '{items: .}' > "$WORK/state/vllm-csv.json"; }
vllm_tpl() {  # <template name> <image> <tpl display> <rt display> <rt version>
    jq -n --arg i "$2" --arg td "$3" --arg rd "$4" --arg rv "$5" \
        '{metadata:{annotations:{"openshift.io/display-name":$td}},objects:[{metadata:{annotations:{"openshift.io/display-name":$rd,"opendatahub.io/runtime-version":$rv}},spec:{containers:[{image:$i}]}}]}' \
        > "$WORK/state/tpl-$1.json"
}
vllm_res() {  # <accel> [variant]; prints "<image>|<source>"
    env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA -u RHOAI_VLLM_IMAGE_CPU PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; resolve_rhoai_vllm_image $1 $2 >/dev/null 2>&1; echo \"\$RHOAI_VLLM_RESOLVED_IMAGE|\$RHOAI_VLLM_IMAGE_SOURCE\"" 2>/dev/null
}

# 1: rhaii_ key in the Succeeded CSV
reset_state
vllm_csv rhods-operator.3.6.0 Succeeded rhaii_vllm_cuda_image=example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa | vllm_csv_file
expect "vllm resolver: rhaii_vllm_cuda_image in CSV -> csv source" "$([ "$(vllm_res cuda)" = "example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa|csv" ]; echo $?)" "$(vllm_res cuda)"

# 2: RHOAI 3.5 key naming
reset_state
vllm_csv rhods-operator.3.5.0 Succeeded rhaiis_vllm_cuda_image=example.invalid/rhaiis/vllm-cuda-rhel9@sha256:bbb | vllm_csv_file
expect "vllm resolver: 3.5 key rhaiis_vllm_cuda_image -> csv source" "$([ "$(vllm_res cuda)" = "example.invalid/rhaiis/vllm-cuda-rhel9@sha256:bbb|csv" ]; echo $?)" "$(vllm_res cuda)"

# 3: unknown key name, image path match
reset_state
vllm_csv rhods-operator.3.6.0 Succeeded odd_cuda_key=example.invalid/x/vllm-cuda-rhel9@sha256:ccc | vllm_csv_file
expect "vllm resolver: unknown key, image path /vllm-cuda-rhel9@ matches" "$([ "$(vllm_res cuda)" = "example.invalid/x/vllm-cuda-rhel9@sha256:ccc|csv" ]; echo $?)" "$(vllm_res cuda)"

# 4: fast_1 variant key is not picked for the plain request
reset_state
vllm_csv rhods-operator.3.6.0 Succeeded rhaii_vllm_cuda_fast_1_image=example.invalid/fast/vllm-cuda-rhel9@sha256:f1 rhaii_vllm_cuda_image=example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa | vllm_csv_file
expect "vllm resolver: fast_1 key not picked for plain cuda" "$([ "$(vllm_res cuda)" = "example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa|csv" ]; echo $?)" "$(vllm_res cuda)"

# 5: two CSVs (Replacing + Succeeded) -> Succeeded wins
reset_state
{ vllm_csv rhods-operator.3.5.0 Replacing rhaii_vllm_cuda_image=example.invalid/old/vllm-cuda-rhel9@sha256:old
  vllm_csv rhods-operator.3.6.0 Succeeded rhaii_vllm_cuda_image=example.invalid/new/vllm-cuda-rhel9@sha256:new; } | vllm_csv_file
expect "vllm resolver: Replacing + Succeeded CSVs -> Succeeded image" "$([ "$(vllm_res cuda)" = "example.invalid/new/vllm-cuda-rhel9@sha256:new|csv" ]; echo $?)" "$(vllm_res cuda)"

# 6: no CSV, template present -> template image
reset_state
vllm_tpl vllm-cuda-runtime-template example.invalid/tpl/vllm-cuda-rhel9@sha256:ddd "T disp" "R disp" "9.9.9"
expect "vllm resolver: no CSV, Template -> template source" "$([ "$(vllm_res cuda)" = "example.invalid/tpl/vllm-cuda-rhel9@sha256:ddd|template" ]; echo $?)" "$(vllm_res cuda)"

# 7: neither -> defaults file
reset_state
expect "vllm resolver: no CSV, no Template -> env-file default" "$([ "$(vllm_res cuda)" = "$(vllm_default RHOAI_VLLM_DEFAULT_CUDA)|default" ] && [ "$(vllm_res cpu)" = "$(vllm_default RHOAI_VLLM_DEFAULT_CPU)|default" ]; echo $?)" "$(vllm_res cuda)"

# 8: env overrides
reset_state
vllm_csv rhods-operator.3.6.0 Succeeded rhaii_vllm_cuda_image=example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa | vllm_csv_file
run env -u RHOAI_VLLM_IMAGE_CUDA RHOAI_VLLM_IMAGE_CPU=example.invalid/cpu:1 RHOAI_VLLM_IMAGE=example.invalid/generic:1 PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; resolve_rhoai_vllm_image cpu 2>/dev/null; echo \"\$RHOAI_VLLM_RESOLVED_IMAGE|\$RHOAI_VLLM_IMAGE_SOURCE\"; resolve_rhoai_vllm_image cuda 2>/dev/null; echo \"\$RHOAI_VLLM_RESOLVED_IMAGE|\$RHOAI_VLLM_IMAGE_SOURCE\""
expect "vllm resolver: RHOAI_VLLM_IMAGE_CPU wins for cpu; RHOAI_VLLM_IMAGE used for cuda" "$([ "$OUT" = "$(printf 'example.invalid/cpu:1|env\nexample.invalid/generic:1|env')" ]; echo $?)" "$OUT"
run env -u RHOAI_VLLM_IMAGE_CUDA -u RHOAI_VLLM_IMAGE_CPU RHOAI_VLLM_IMAGE=example.invalid/generic:1 PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; resolve_rhoai_vllm_image cpu 2>/dev/null; echo \"\$RHOAI_VLLM_RESOLVED_IMAGE|\$RHOAI_VLLM_IMAGE_SOURCE\""
expect "vllm resolver: RHOAI_VLLM_IMAGE does not leak into cpu" "$([ "$OUT" = "$(vllm_default RHOAI_VLLM_DEFAULT_CPU)|default" ]; echo $?)" "$OUT"

# 9: get_rhoai_vllm_image prints exactly one line on stdout
OUT=$(env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; get_rhoai_vllm_image cuda" 2>/dev/null)
expect "get_rhoai_vllm_image: stdout is exactly one line" "$([ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] && [ -n "$OUT" ]; echo $?)" "$OUT"

# 10: rc 0 under set -e when oc fails
reset_state; : > "$WORK/state/oc-fail"
run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "set -e; $VLLM_LIB; get_rhoai_vllm_image cuda >/dev/null; resolve_rhoai_vllm_runtime_labels cuda; rhoai_vllm_prepare_render cuda; echo survived"
expect "vllm resolver: rc 0 and survives set -e when oc exits 1" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q survived; echo $?)" "rc=$RC $OUT"

# 11: labels from the template, and fallback
reset_state
vllm_tpl vllm-cuda-runtime-template example.invalid/tpl/vllm-cuda-rhel9@sha256:ddd "T disp" "R disp" "9.9.9"
run env PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; resolve_rhoai_vllm_runtime_labels cuda 2>/dev/null; echo \"\$VLLM_TEMPLATE_NAME|\$VLLM_TEMPLATE_DISPLAY_NAME|\$VLLM_RUNTIME_DISPLAY_NAME|\$VLLM_RUNTIME_VERSION\""
expect "vllm labels: taken from the Template annotations" "$([ "$OUT" = "vllm-cuda-runtime-template|T disp|R disp|9.9.9" ]; echo $?)" "$OUT"
reset_state
run env PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; resolve_rhoai_vllm_runtime_labels cuda 2>/dev/null; echo \"\$VLLM_TEMPLATE_NAME|\$VLLM_TEMPLATE_DISPLAY_NAME|\$VLLM_RUNTIME_DISPLAY_NAME|\$VLLM_RUNTIME_VERSION\""
expect "vllm labels: fallback when no Template" "$([ "$OUT" = "vllm-cuda-runtime-template|Red Hat vLLM (RHOAI-bundled)|Red Hat vLLM (RHOAI-bundled)|" ]; echo $?)" "$OUT"

# 12: community_or_bundled
reset_state
run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; RHOAI_VERSION=3.5.2; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=5; rhoai_vllm_community_or_bundled cuda RHOAI_VLLM_COMMUNITY_GEMMA4 2>/dev/null; echo \"\$VLLM_IMAGE|\$VLLM_RUNTIME_DISPLAY_NAME\""
expect "vllm community_or_bundled: 3.5 + default source -> community image" "$([ "$OUT" = "$(grep '^RHOAI_VLLM_COMMUNITY_GEMMA4=' "$VLLM_DEFS" | cut -d= -f2-)|vLLM Community Runtime" ]; echo $?)" "$OUT"
run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; RHOAI_VERSION=3.6.0; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=6; rhoai_vllm_community_or_bundled cuda RHOAI_VLLM_COMMUNITY_GEMMA4 2>/dev/null; echo \"\$VLLM_IMAGE\""
expect "vllm community_or_bundled: 3.6.0 -> bundled image" "$([ "$OUT" = "$(vllm_default RHOAI_VLLM_DEFAULT_CUDA)" ]; echo $?)" "$OUT"
# version mode (gemma4): RHOAI 3.5 CSV lists a cuda image, but gemma4 must stay on the community image
reset_state
vllm_csv rhods-operator.3.5.2 Succeeded rhaiis_vllm_cuda_image=example.invalid/rhaiis/vllm-cuda-rhel9@sha256:ccc | vllm_csv_file
run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; RHOAI_VERSION=3.5.2; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=5; rhoai_vllm_community_or_bundled cuda RHOAI_VLLM_COMMUNITY_GEMMA4 version 2>/dev/null; echo \"\$VLLM_IMAGE\""
expect "vllm community_or_bundled version mode: 3.5 + csv source -> community image" "$([ "$OUT" = "$(vllm_default RHOAI_VLLM_COMMUNITY_GEMMA4)" ]; echo $?)" "$OUT"
run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; RHOAI_VERSION=3.5.2; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=5; rhoai_vllm_community_or_bundled omni_cuda RHOAI_VLLM_COMMUNITY_OMNI 2>/dev/null; echo \"\$VLLM_IMAGE\""
expect "vllm community_or_bundled available mode: 3.5 without omni in CSV -> community omni" "$([ "$OUT" = "$(vllm_default RHOAI_VLLM_COMMUNITY_OMNI)" ]; echo $?)" "$OUT"
run env -u RHOAI_VLLM_IMAGE PATH="$WORK/bin-vllm:$PATH" RHOAI_VLLM_IMAGE_CUDA=example.invalid/pin:1 /bin/bash -c "$VLLM_LIB; RHOAI_VERSION=3.5.2; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=5; rhoai_vllm_community_or_bundled cuda RHOAI_VLLM_COMMUNITY_GEMMA4 version 2>/dev/null; echo \"\$VLLM_IMAGE\""
expect "vllm community_or_bundled version mode: env override wins on 3.5" "$([ "$OUT" = "example.invalid/pin:1" ]; echo $?)" "$OUT"

# 13: MaaS model manifests + image-override Component (step 4)
MAAS_M="$ROOT_DIR/lib/manifests/maas/models"
VLLM_BADIMG=""
for m in qwen3-8b gemma granite-tiny-gpu gpt-oss-20b; do
    grep -qE '^[[:space:]]+image:.*vllm' "$MAAS_M/$m/llm/model.yaml" && VLLM_BADIMG="$VLLM_BADIMG $m"
    grep -q 'rhoai-toolkit/vllm-accelerator: cuda' "$MAAS_M/$m/llm/model.yaml" || VLLM_BADIMG="$VLLM_BADIMG $m(annotation)"
done
expect "maas GPU models: no vllm image in model.yaml, accelerator annotation cuda" "$([ -z "$VLLM_BADIMG" ]; echo $?)" "bad:$VLLM_BADIMG"
expect "maas qwen3-06b: image is the env-file cpu default; simulators carry no accelerator annotation" "$(grep -qF "image: $(vllm_default RHOAI_VLLM_DEFAULT_CPU)" "$MAAS_M/qwen3-06b/llm/model.yaml" && ! grep -q 'vllm-accelerator' "$MAAS_M/simulator/llm/model.yaml" "$MAAS_M/simulator-disconnected/llm/model.yaml"; echo $?)"
vllm_comp() {  # <model> [env assignments...] -> runs apply_vllm_image_component on a copy, prints kustomization + patch
    local m="$1"; shift
    rm -rf "$WORK/vm-$m"; mkdir -p "$WORK/vm-$m"; cp -r "$MAAS_M/$m"/* "$WORK/vm-$m/"
    run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA -u RHOAI_VLLM_IMAGE_CPU "$@" PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; apply_vllm_image_component '$WORK/vm-$m' '$WORK/vm-$m/llm/model.yaml'"
}
reset_state
vllm_csv rhods-operator.3.6.0 Succeeded rhaii_vllm_cpu_image=example.invalid/rhaii/vllm-cpu-rhel9@sha256:cpu1 | vllm_csv_file
vllm_comp qwen3-06b
expect "maas component: qwen3-06b gets the CSV cpu image via components/vllm-image" "$(grep -q 'components/vllm-image' "$WORK/vm-qwen3-06b/kustomization.yaml" && grep -qF 'value: example.invalid/rhaii/vllm-cpu-rhel9@sha256:cpu1' "$WORK/vm-qwen3-06b/components/vllm-image/image-patch.yaml" && [ ! -f "$WORK/vm-qwen3-06b/components/vllm-image/image-patch.yaml.tmpl" ]; echo $?)" "rc=$RC $OUT"
vllm_comp qwen3-8b RHOAI_VLLM_IMAGE=example.invalid/pin:1
expect "maas component: qwen3-8b + RHOAI_VLLM_IMAGE -> override image patched" "$(grep -qF 'value: example.invalid/pin:1' "$WORK/vm-qwen3-8b/components/vllm-image/image-patch.yaml"; echo $?)" "rc=$RC $OUT"
vllm_comp qwen3-8b
expect "maas component: qwen3-8b without override -> untouched (image from LLMInferenceServiceConfig)" "$([ ! -d "$WORK/vm-qwen3-8b/components" ] && ! grep -q components "$WORK/vm-qwen3-8b/kustomization.yaml"; echo $?)" "rc=$RC $OUT"
vllm_comp simulator RHOAI_VLLM_IMAGE=example.invalid/pin:1
expect "maas component: simulator never receives the component" "$([ ! -d "$WORK/vm-simulator/components" ] && ! grep -q components "$WORK/vm-simulator/kustomization.yaml"; echo $?)" "rc=$RC $OUT"
KSTZ="$(command -v kustomize 2>/dev/null || true)"
if [ -n "$KSTZ" ]; then
    vllm_comp qwen3-8b RHOAI_VLLM_IMAGE=example.invalid/pin:1
    REND="$(KUBECONFIG=/dev/null "$KSTZ" build "$WORK/vm-qwen3-8b" 2>&1; true)"
    expect "maas component: kustomize build injects the image into the LLMInferenceService" "$(printf '%s' "$REND" | grep -qE 'image: example.invalid/pin:1$'; echo $?)" "$REND"
else
    skip "maas component: kustomize build (kustomize not installed)"
fi

# 14: lmeval runtime refresh (step 5)
reset_state
vllm_csv rhods-operator.3.6.0 Succeeded rhaii_vllm_cuda_image=example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa | vllm_csv_file
run env -u RHOAI_VLLM_IMAGE -u RHOAI_VLLM_IMAGE_CUDA PATH="$WORK/bin-vllm:$PATH" /bin/bash -c "$VLLM_LIB; apply_rhoai_vllm_runtime vllm-rhaiis llm cuda"
expect "lmeval runtime: applied into llm with the CSV image, no delete" "$(grep -q '^apply -n llm -f -' "$STUB_LOG" && grep -qF "image: 'example.invalid/rhaii/vllm-cuda-rhel9@sha256:aaa'" "$WORK/state/applied.yaml" && grep -q 'name: vllm-rhaiis' "$WORK/state/applied.yaml" && ! grep -q 'delete' "$STUB_LOG" && ! grep -q '\${' "$WORK/state/applied.yaml"; echo $?)" "rc=$RC $OUT"
expect "lmeval deploy.sh: no add-serving-runtime.sh --preset vllm-redhat; uses apply_rhoai_vllm_runtime" "$(! grep -q 'add-serving-runtime.sh --preset vllm-redhat' "$ROOT_DIR/demo/lmeval-demo/deploy.sh" && grep -q 'apply_rhoai_vllm_runtime vllm-rhaiis llm cuda' "$ROOT_DIR/demo/lmeval-demo/deploy.sh"; echo $?)"
expect "lmeval eval InferenceService: maxSurge 0 rollout strategy" "$(grep -q 'maxSurge: 0' "$ROOT_DIR/demo/lmeval-demo/manifests/eval-inferenceservice.yaml"; echo $?)"

# 15: drift guard (step 7)
echo "== TRK-121: vLLM image drift guard =="
# (a) no hardcoded rhaiis/ registry path or vllm-<x>-rhel9:<digit> tag pin outside excluded dirs
vllm_drift_a() {  # <paths...> -> offending lines
    grep -rEn --exclude='*.md' --exclude-dir=rhoai-2x --exclude-dir=legacy --exclude=vllm-images.conf \
        -e 'registry\.redhat\.io/rhaiis/' -e 'vllm-[a-z_-]+-rhel9:[0-9]' "$@" 2>/dev/null | grep -v 'example\.invalid'
}
DRIFT_A="$(vllm_drift_a "$ROOT_DIR/lib" "$ROOT_DIR/scripts" "$ROOT_DIR/demo" "$ROOT_DIR/.claude/skills")"
expect "drift guard (a): no hardcoded rhaiis/ path or vllm-<x>-rhel9:<tag> pin" "$([ -z "$DRIFT_A" ]; echo $?)" "$(printf '%s' "$DRIFT_A" | head -5)"
# (b) every rhaii/vllm-*-rhel9@sha256 digest outside the env file equals an env-file value
DRIFT_B=""
while IFS= read -r hit; do
    [ -z "$hit" ] && continue
    img="$(printf '%s' "$hit" | grep -oE 'registry\.redhat\.io/rhaii/vllm-[a-z_-]+-rhel9@sha256:[0-9a-f]+' | head -n 1)"
    [ -z "$img" ] && continue
    grep -qxF "$(printf '%s' "$img")" <(cut -d= -f2- "$VLLM_DEFS") || DRIFT_B="$DRIFT_B $hit"
done <<EOF2
$(grep -rEn --exclude='*.md' --exclude-dir=rhoai-2x --exclude-dir=legacy --exclude=vllm-images.conf 'rhaii/vllm-[a-z_-]+-rhel9@sha256:[0-9a-f]+' "$ROOT_DIR/lib" "$ROOT_DIR/scripts" "$ROOT_DIR/demo" "$ROOT_DIR/.claude/skills" 2>/dev/null | grep -v 'example\.invalid')
EOF2
expect "drift guard (b): every rhaii vLLM digest outside the env file equals an env-file value" "$([ -z "$DRIFT_B" ]; echo $?)" "$DRIFT_B"
# (c)+(d) every template with an image: '${VLLM_IMAGE}' line: callers list it in a quoted envsubst list; renders to the image
VLLM_TPLS="$(grep -rlE "image:.*\\\$\{VLLM_IMAGE\}" "$ROOT_DIR/lib" "$ROOT_DIR/demo" 2>/dev/null)"
DRIFT_C=""; DRIFT_D=""
for t in $VLLM_TPLS; do
    b="$(basename "$t")"
    for sh in $(grep -rl --include='*.sh' -F "$b" "$ROOT_DIR/lib" "$ROOT_DIR/scripts" "$ROOT_DIR/demo" 2>/dev/null); do
        grep -qE "envsubst '[^']*\\\$\{VLLM_IMAGE\}" "$sh" || DRIFT_C="$DRIFT_C $(basename "$sh"):$b"
    done
    rendered="$(VLLM_IMAGE=example.invalid/drift:x VLLM_TEMPLATE_NAME=n VLLM_TEMPLATE_DISPLAY_NAME=td VLLM_RUNTIME_DISPLAY_NAME=rd VLLM_RUNTIME_VERSION=v envsubst < "$t" 2>/dev/null)"
    printf '%s' "$rendered" | grep -qE "image: '?example\.invalid/drift:x'?\$" || DRIFT_D="$DRIFT_D $b(image)"
    printf '%s' "$rendered" | grep -q '\${VLLM' && DRIFT_D="$DRIFT_D $b(literal)"
done
expect "drift guard: at least one VLLM_IMAGE template found" "$([ -n "$VLLM_TPLS" ]; echo $?)"
expect "drift guard (c): every .sh rendering a \${VLLM_IMAGE} template lists it in a quoted envsubst list" "$([ -z "$DRIFT_C" ]; echo $?)" "bad:$DRIFT_C"
expect "drift guard (d): templates render image: <VLLM_IMAGE> with no literal \${VLLM" "$([ -z "$DRIFT_D" ]; echo $?)" "bad:$DRIFT_D"
# (e) negative self-test: a hardcoded rhaiis tag pin is caught by guard (a)
mkdir -p "$WORK/drift-neg"
printf 'image: registry.redhat.io/rhaiis/vllm-cuda-rhel9:3.3\n' > "$WORK/drift-neg/bad.yaml"
expect "drift guard (e): negative self-test, hardcoded rhaiis/vllm-cuda-rhel9:3.3 is flagged" "$([ -n "$(vllm_drift_a "$WORK/drift-neg")" ]; echo $?)"

################################################################################
echo "== RHOAI 3.6 plumbing =="
V36_LIB="source '$ROOT_DIR/lib/utils/rhoai-version.sh'"
# ver_check <RHOAI_VERSION> <MAJOR> <MINOR> <X.Y> -> prints yes/no
ver_check() {
    /bin/bash -c "$V36_LIB; RHOAI_VERSION='$1'; RHOAI_MAJOR_VERSION='$2'; RHOAI_MINOR_VERSION='$3'; if rhoai_version_ge $4; then echo yes; else echo no; fi" 2>/dev/null
}
expect "rhoai_version_ge: 3.4.x vs 3.5 -> no" "$([ "$(ver_check 3.4.2 3 4 3.5)" = no ]; echo $?)"
expect "rhoai_version_ge: 3.5.2 vs 3.5 -> yes" "$([ "$(ver_check 3.5.2 3 5 3.5)" = yes ]; echo $?)"
expect "rhoai_version_ge: 3.5.2 vs 3.6 -> no" "$([ "$(ver_check 3.5.2 3 5 3.6)" = no ]; echo $?)"
expect "rhoai_version_ge: 3.6.0 vs 3.6 -> yes" "$([ "$(ver_check 3.6.0 3 6 3.6)" = yes ]; echo $?)"
expect "rhoai_version_ge: 3.6.x (fallback) vs 3.6 -> yes" "$([ "$(ver_check 3.6.x 3 6 3.6)" = yes ]; echo $?)"
expect "rhoai_version_ge: 4.0.0 vs 3.6 -> yes" "$([ "$(ver_check 4.0.0 4 0 3.6)" = yes ]; echo $?)"
expect "rhoai_version_ge: 3.x (undetermined) vs 3.5 -> no" "$([ "$(ver_check 3.x 3 0 3.5)" = no ]; echo $?)"
expect "rhoai_version_ge: 3.x (undetermined) vs 3.6 -> no" "$([ "$(ver_check 3.x 3 0 3.6)" = no ]; echo $?)"
expect "rhoai_version_ge: unknown vs 3.5 -> no" "$([ "$(ver_check unknown 0 0 3.5)" = no ]; echo $?)"

# dsc_component_path
dpath() { /bin/bash -c "$V36_LIB; RHOAI_VERSION='$1'; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION='$2'; dsc_component_path $3; echo rc=\$?" 2>/dev/null | tr '\n' ' '; }
expect "dsc_component_path 3.5: dashboard/modelregistry/feast/maas" "$([ "$(dpath 3.5.2 5 dashboard)" = '["dashboard"] rc=0 ' ] && [ "$(dpath 3.5.2 5 modelregistry)" = '["modelregistry"] rc=0 ' ] && [ "$(dpath 3.5.2 5 feast)" = '["feastoperator"] rc=0 ' ] && [ "$(dpath 3.5.2 5 maas)" = '["aigateway","modelsAsAService"] rc=0 ' ]; echo $?)" "$(dpath 3.5.2 5 maas)"
expect "dsc_component_path 3.4: maas -> kserve.modelsAsService" "$([ "$(dpath 3.4.1 4 maas)" = '["kserve","modelsAsService"] rc=0 ' ]; echo $?)"
expect "dsc_component_path 3.6: dashboard/modelregistry/feast/maas" "$([ "$(dpath 3.6.0 6 dashboard)" = '["dashboard","standard"] rc=0 ' ] && [ "$(dpath 3.6.0 6 modelregistry)" = '["aiHub"] rc=0 ' ] && [ "$(dpath 3.6.0 6 feast)" = '["data","featureStore"] rc=0 ' ] && [ "$(dpath 3.6.0 6 maas)" = '["aigateway","modelsAsAService"] rc=0 ' ]; echo $?)" "$(dpath 3.6.0 6 feast)"
expect "dsc_component_path 3.6: llamastack/trainingoperator -> rc=2" "$([ "$(dpath 3.6.0 6 llamastack)" = 'rc=2 ' ] && [ "$(dpath 3.6.0 6 trainingoperator)" = 'rc=2 ' ]; echo $?)" "$(dpath 3.6.0 6 llamastack)"

# dsc_set_component_state on 3.6 patches aiHub (not modelregistry)
reset_state
run /bin/bash -c "$V36_LIB; RHOAI_VERSION=3.6.0; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=6; dsc_set_component_state modelregistry Managed"
expect "dsc_set_component_state modelregistry Managed (3.6): patch has aiHub, no modelregistry" "$([ "$RC" -eq 0 ] && [ "$(jq -r '.spec.components.aiHub.managementState' "$WORK/state/dsc-patch" 2>/dev/null)" = Managed ] && ! grep -q modelregistry "$WORK/state/dsc-patch"; echo $?)" "rc=$RC $OUT $(cat "$WORK/state/dsc-patch" 2>/dev/null)"
reset_state
run /bin/bash -c "$V36_LIB; RHOAI_VERSION=3.5.2; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=5; dsc_set_component_state modelregistry Managed"
expect "dsc_set_component_state modelregistry Managed (3.5): patch has modelregistry" "$([ "$RC" -eq 0 ] && [ "$(jq -r '.spec.components.modelregistry.managementState' "$WORK/state/dsc-patch" 2>/dev/null)" = Managed ]; echo $?)" "rc=$RC $OUT"
expect "dsc_component_path trustyai: 3.5 and 3.6 -> [\"trustyai\"]" "$([ "$(dpath 3.5.2 5 trustyai)" = '["trustyai"] rc=0 ' ] && [ "$(dpath 3.6.0 6 trustyai)" = '["trustyai"] rc=0 ' ]; echo $?)" "$(dpath 3.6.0 6 trustyai)"
reset_state
run /bin/bash -c "$V36_LIB; RHOAI_VERSION=3.6.0; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=6; dsc_set_lmeval_policy allow deny"
expect "dsc_set_lmeval_policy allow deny: patch has permitOnline=allow, no managementState" "$([ "$RC" -eq 0 ] && [ "$(jq -r '.spec.components.trustyai.eval.lmeval.permitOnline' "$WORK/state/dsc-patch" 2>/dev/null)" = allow ] && [ "$(jq -r '.spec.components.trustyai.eval.lmeval.permitCodeExecution' "$WORK/state/dsc-patch" 2>/dev/null)" = deny ] && ! grep -q managementState "$WORK/state/dsc-patch"; echo $?)" "rc=$RC $OUT $(cat "$WORK/state/dsc-patch" 2>/dev/null)"
reset_state
run /bin/bash -c "$V36_LIB; RHOAI_VERSION=3.6.0; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=6; dsc_set_lmeval_policy maybe"
expect "dsc_set_lmeval_policy invalid enum -> rc!=0, no patch" "$([ "$RC" -ne 0 ] && [ ! -s "$WORK/state/dsc-patch" ]; echo $?)" "rc=$RC $OUT"
expect "dsc_condition_name: 3.6 AIHubReady/DataReady, 3.5 ModelRegistryReady" "$([ "$(/bin/bash -c "$V36_LIB; RHOAI_VERSION=3.6.0; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=6; dsc_condition_name modelregistry; dsc_condition_name feast" | tr '\n' ' ')" = 'AIHubReady DataReady ' ] && [ "$(/bin/bash -c "$V36_LIB; RHOAI_VERSION=3.5.2; RHOAI_MAJOR_VERSION=3; RHOAI_MINOR_VERSION=5; dsc_condition_name modelregistry")" = ModelRegistryReady ]; echo $?)"

# install_lightspeed_operator: CSV already Succeeded -> no apply, rc 0
reset_state
echo "lightspeed-operator.v1.0.11   OpenShift Lightspeed Operator   1.0.11   Succeeded" > "$WORK/state/csv"
run /bin/bash -c "source '$ROOT_DIR/lib/utils/colors.sh'; source '$ROOT_DIR/lib/utils/common.sh'; source '$ROOT_DIR/lib/functions/operators.sh'; install_lightspeed_operator"
expect "install_lightspeed_operator: CSV Succeeded -> rc 0, no apply" "$([ "$RC" -eq 0 ] && [ "$(log_count '^apply')" = 0 ] && [ ! -f "$WORK/state/applied" ]; echo $?)" "rc=$RC $OUT"
rm -f "$WORK/state/csv"

################################################################################
echo "== RHOAI 3.6 manifests =="
M36="$ROOT_DIR/lib/manifests"
if [ -z "$REAL_YQ" ]; then
    skip "3.6 manifest assertions (mikefarah yq v4 not installed)"
else
    DSC36="$M36/rhoai/datasciencecluster-v3-36.yaml"
    expect "DSC 3.6: apiVersion is datasciencecluster.opendatahub.io/v3" "$([ "$("$REAL_YQ" '.apiVersion' "$DSC36")" = "datasciencecluster.opendatahub.io/v3" ]; echo $?)"
    expect "DSC 3.6: removed v2 components absent (modelregistry, feastoperator, trainingoperator, llamastackoperator)" "$("$REAL_YQ" -e '(.spec.components | has("modelregistry") or has("feastoperator") or has("trainingoperator") or has("llamastackoperator")) == false' "$DSC36" >/dev/null 2>&1; echo $?)"
    expect "DSC 3.6: kserve has no wva, modelsAsService, defaultDeploymentMode" "$("$REAL_YQ" -e '(.spec.components.kserve | has("wva") or has("modelsAsService") or has("defaultDeploymentMode")) == false' "$DSC36" >/dev/null 2>&1; echo $?)"
    expect "DSC 3.6: dashboard uses standard.managementState, no flat managementState" "$([ "$("$REAL_YQ" '.spec.components.dashboard.standard.managementState' "$DSC36")" = Managed ] && "$REAL_YQ" -e '(.spec.components.dashboard | has("managementState")) == false' "$DSC36" >/dev/null 2>&1; echo $?)"
    expect "DSC 3.6: dashboard.standard precedes maasPortal (toolkit-ops parser order)" "$([ "$("$REAL_YQ" '.spec.components.dashboard | keys | .[0]' "$DSC36")" = standard ]; echo $?)"
    expect "DSC 3.6: aiHub Managed with instancesNamespace; data.featureStore Managed" "$([ "$("$REAL_YQ" '.spec.components.aiHub.instancesNamespace' "$DSC36")" = rhoai-model-registries ] && [ "$("$REAL_YQ" '.spec.components.data.featureStore.managementState' "$DSC36")" = Managed ] && [ "$("$REAL_YQ" '.spec.components.aigateway.modelsAsAService.managementState' "$DSC36")" = Managed ]; echo $?)"
    expect "DSC 3.6: data has no managementState of its own" "$("$REAL_YQ" -e '(.spec.components.data | has("managementState")) == false' "$DSC36" >/dev/null 2>&1; echo $?)"
    DASH_BAD=""
    for f in base tp observability; do
        "$REAL_YQ" -o=json '.' "$M36/rhoai/odh-dashboard-config-36-$f.yaml" 2>/dev/null | jq -e . >/dev/null 2>&1 || DASH_BAD="$DASH_BAD parse:$f"
        grep -qE 'externalModels|connectionTest|maasAuthPolicies' "$M36/rhoai/odh-dashboard-config-36-$f.yaml" && DASH_BAD="$DASH_BAD deny:$f"
    done
    expect "dashboard 3.6 patches parse and never contain externalModels, connectionTest, maasAuthPolicies" "$([ -z "$DASH_BAD" ]; echo $?)" "$DASH_BAD"
    # Developer Preview flags (UI "Dev Preview" label in odh-dashboard rhoai-3.6) must not be in the TP set
    expect "dashboard 3.6 TP patch sets no Developer Preview flags (dataConnectHub, externalVectorStores, workbenchesV2)" "$("$REAL_YQ" -e '.spec.dashboardConfig | (has("dataConnectHub") or has("externalVectorStores") or has("workbenchesV2")) == false' "$M36/rhoai/odh-dashboard-config-36-tp.yaml" >/dev/null 2>&1; echo $?)"
    # RHOAI 3.6 OGX CEL: externalAccess.enabled requires hostname + tls. Every toolkit OGXServer must either
    # not enable externalAccess or set both.
    OGX_BAD=""
    for f in $(grep -rl 'kind: OGXServer' "$M36" "$M36/../../demo" 2>/dev/null); do
        "$REAL_YQ" -e 'select(.kind=="OGXServer") | (.spec.network.externalAccess // {}) | ((.enabled != true) or (has("hostname") and has("tls")))' "$f" 2>/dev/null | grep -q false && OGX_BAD="$OGX_BAD $f"
    done
    expect "OGXServer manifests satisfy the 3.6 externalAccess CEL (enabled => hostname + tls)" "$([ -z "$OGX_BAD" ]; echo $?)" "$OGX_BAD"
    expect "dashboard 3.6 base sets GA flags (genAiStudio, automl, autorag, promptManagement, nimWizard)" "$("$REAL_YQ" -e '[.spec.dashboardConfig.genAiStudio, .spec.dashboardConfig.automl, .spec.dashboardConfig.autorag, .spec.dashboardConfig.promptManagement, .spec.dashboardConfig.nimWizard] | all' "$M36/rhoai/odh-dashboard-config-36-base.yaml" >/dev/null 2>&1; echo $?)"
    expect "RHCL 3.6 subscription: stable-1.5/Automatic, memory limit 2Gi, request 512Mi" "$([ "$("$REAL_YQ" '.spec.channel' "$M36/rhcl/rhcl-operator-36.yaml")" = stable-1.5 ] && [ "$("$REAL_YQ" '.spec.installPlanApproval' "$M36/rhcl/rhcl-operator-36.yaml")" = Automatic ] && [ "$("$REAL_YQ" '.spec.config.resources.limits.memory' "$M36/rhcl/rhcl-operator-36.yaml")" = 2Gi ] && [ "$("$REAL_YQ" '.spec.config.resources.requests.memory' "$M36/rhcl/rhcl-operator-36.yaml")" = 512Mi ]; echo $?)"
fi
# MaaS subscription windows: the "d" unit is not accepted on 3.6 (use 24h)
WIN_HITS=$(grep -rnE 'window: *"?[0-9]+d' "$ROOT_DIR/lib" "$ROOT_DIR/demo" "$ROOT_DIR/scripts" --include='*.yaml' --include='*.sh' --include='*.tmpl' 2>/dev/null)
expect "no MaaS subscription window uses the 'd' unit" "$([ -z "$WIN_HITS" ]; echo $?)" "$WIN_HITS"

################################################################################
echo "== Kuadrant fail-open guard (ensure_kuadrant_not_fail_open) =="
mkdir -p "$WORK/bin-kuad"
cat > "$WORK/bin-kuad/oc" <<'STUBEOF'
#!/bin/bash
S="$STUB_STATE"
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1 $2" in
    "get subscription") echo '{"items":[{"spec":{"name":"rhcl-operator"},"metadata":{"namespace":"openshift-operators"}}]}'; exit 0 ;;
    "get kuadrant")
        case "$*" in
            *jsonpath*) cat "$S/kuadrant-reason" 2>/dev/null; exit 0 ;;
            *) cat "$S/kuadrant-list" 2>/dev/null; exit 0 ;;
        esac ;;
    "get gateway") printf 'True'; exit 0 ;;
    "delete pod") echo ok > "$S/kuadrant-reason"; exit 0 ;;
esac
exit 0
STUBEOF
chmod +x "$WORK/bin-kuad/oc"
KUAD_LIB="export PATH='$WORK/bin-kuad':\$PATH; ROOT_DIR='$ROOT_DIR'; print_step(){ :; }; print_info(){ :; }; print_success(){ :; }; print_warning(){ echo WARN: \$*; }; source '$ROOT_DIR/lib/functions/rhcl-install.sh'"
reset_state; echo MissingDependency > "$WORK/state/kuadrant-reason"; echo "kuadrant-system   kuadrant   5m" > "$WORK/state/kuadrant-list"
run /bin/bash -c "$KUAD_LIB; ensure_kuadrant_not_fail_open"
expect "fail-open guard: MissingDependency -> exactly one delete pod with app=kuadrant selector in RHCL ns" "$([ "$RC" -eq 0 ] && [ "$(log_count 'delete pod')" = 1 ] && grep -q 'delete pod -n openshift-operators -l app=kuadrant,control-plane=controller-manager' "$STUB_LOG"; echo $?)" "rc=$RC $OUT $(cat "$STUB_LOG")"
reset_state; echo "True" > "$WORK/state/kuadrant-reason"; echo "kuadrant-system   kuadrant   5m" > "$WORK/state/kuadrant-list"
run /bin/bash -c "$KUAD_LIB; ensure_kuadrant_not_fail_open"
expect "fail-open guard: healthy Kuadrant -> no pod deleted (idempotent)" "$([ "$RC" -eq 0 ] && [ "$(log_count 'delete pod')" = 0 ]; echo $?)" "rc=$RC $OUT"
reset_state; echo "True" > "$WORK/state/kuadrant-reason"; printf 'kuadrant-system   kuadrant   5m\nother   kuadrant2   1m\n' > "$WORK/state/kuadrant-list"
run /bin/bash -c "$KUAD_LIB; ensure_kuadrant_not_fail_open"
expect "fail-open guard: >1 Kuadrant CR -> warns, never deletes" "$(printf '%s' "$OUT" | grep -q 'WARN: Found 2 Kuadrant' && [ "$(log_count 'delete')" = 0 ]; echo $?)" "rc=$RC $OUT"

################################################################################
echo "== RHOAI 3.6 upgrade preflight (read-only) =="
mkdir -p "$WORK/bin-pf"
cat > "$WORK/bin-pf/oc" <<'STUBEOF'
#!/bin/bash
S="$STUB_STATE"
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1 $2" in
    "get csv") cat "$S/pf-csv" 2>/dev/null; exit 0 ;;
    "get datasciencecluster") cat "$S/pf-dsc.json" 2>/dev/null; exit 0 ;;
    "get crd") cat "$S/pf-stored" 2>/dev/null; exit 0 ;;
esac
exit 0
STUBEOF
chmod +x "$WORK/bin-pf/oc"
PF_RUN="export PATH='$WORK/bin-pf':\$PATH; ROOT_DIR='$ROOT_DIR'; source '$ROOT_DIR/lib/functions/rhoai-upgrade-preflight.sh'; preflight_rhoai_36_upgrade"
pf_state() { # csv trainingoperator-state stored-versions
    reset_state
    printf '%s' "$1" > "$WORK/state/pf-csv"
    printf '{"spec":{"components":{"dashboard":{"managementState":"Managed"},"trainingoperator":{"managementState":"%s"},"kserve":{"wva":{"managementState":"Removed"}},"feastoperator":{"managementState":"Managed"},"modelregistry":{"managementState":"Managed"}}}}' "$2" > "$WORK/state/pf-dsc.json"
    printf '%s' "$3" > "$WORK/state/pf-stored"
}
pf_state 3.5.2 Removed '["v2"]'
run /bin/bash -c "$PF_RUN"
expect "preflight: 3.5.2 (< 3.5.3) -> exit 1" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'older than 3.5.3'; echo $?)" "rc=$RC $OUT"
pf_state 3.5.6 Removed '["v2"]'
run /bin/bash -c "$PF_RUN"
expect "preflight: clean 3.5.6 -> exit 0, records dashboard/feast/modelregistry states" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'dashboard=Managed feastoperator=Managed modelregistry=Managed' && printf '%s' "$OUT" | grep -q 'RHAI-12854'; echo $?)" "rc=$RC $OUT"
pf_state 3.5.6 Managed '["v2"]'
run /bin/bash -c "$PF_RUN"
expect "preflight: trainingoperator Managed -> exit 1" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'trainingoperator is Managed'; echo $?)" "rc=$RC"
pf_state 3.5.6 Removed '["v1","v2"]'
run /bin/bash -c "$PF_RUN"
expect "preflight: v1 in storedVersions -> exit 1 with rhai-cli migrate command" "$([ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'rhai-cli migrate run --migration dsc.storage-version.migrate'; echo $?)" "rc=$RC"
run /bin/bash -c "$PF_RUN --json"
expect "preflight --json: valid JSON with blockers=1" "$(printf '%s' "$OUT" | jq -e '.blockers == 1' >/dev/null 2>&1; echo $?)" "$OUT"
expect "preflight: only oc get verbs used" "$(grep -E '^(scale|patch|apply|delete|create|annotate|label|set|approve)' "$STUB_LOG" >/dev/null; [ $? -ne 0 ]; echo $?)" "$(cat "$STUB_LOG")"
expect "preflight lib has no mutating oc verbs" "$(grep -qE 'oc +(scale|patch|apply|delete|create|annotate|label)' "$ROOT_DIR/lib/functions/rhoai-upgrade-preflight.sh"; [ $? -ne 0 ]; echo $?)"

################################################################################
# MCPServer templates: v1beta1 storage schema on 3.6, unchanged v1alpha1 on 3.5
################################################################################
if [ -n "$REAL_YQ" ]; then
    MCPD="$ROOT_DIR/lib/manifests/mcp"
    mcp_render() { NAMESPACE=ns MCP_IMAGE=img MCP_NAME=nm MCP_PORT=8080 envsubst '${MCP_NAME} ${NAMESPACE} ${MCP_IMAGE} ${MCP_PORT}' < "$1"; }
    for k in openshift custom; do
        R36="$(mcp_render "$MCPD/mcpserver-$k-36.yaml.tmpl")"
        expect "mcp $k-36: apiVersion v1beta1" "$([ "$(printf '%s' "$R36" | "$REAL_YQ" e '.apiVersion' -)" = "mcp.x-k8s.io/v1beta1" ]; echo $?)"
        R35="$(mcp_render "$MCPD/mcpserver-$k-35.yaml.tmpl")"
        expect "mcp $k-35: apiVersion v1alpha1" "$([ "$(printf '%s' "$R35" | "$REAL_YQ" e '.apiVersion' -)" = "mcp.x-k8s.io/v1alpha1" ]; echo $?)"
    done
    R36="$(mcp_render "$MCPD/mcpserver-openshift-36.yaml.tmpl")"
    expect "mcp openshift-36: storage[0].path set" "$([ "$(printf '%s' "$R36" | "$REAL_YQ" e '.spec.config.storage[0].path' -)" = "/etc/mcp-config" ]; echo $?)"
    expect "mcp openshift-36: storage[0].source.type == ConfigMap" "$([ "$(printf '%s' "$R36" | "$REAL_YQ" e '.spec.config.storage[0].source.type' -)" = "ConfigMap" ]; echo $?)"
    expect "mcp openshift-36: no volumeSource/mountPath" "$(printf '%s' "$R36" | grep -qE 'volumeSource|mountPath'; [ $? -ne 0 ]; echo $?)"
    R35="$(mcp_render "$MCPD/mcpserver-openshift-35.yaml.tmpl")"
    expect "mcp openshift-35: volumeSource present (unchanged 3.5 shape)" "$([ "$(printf '%s' "$R35" | "$REAL_YQ" e '.spec.config.storage[0].volumeSource.configMap.name' -)" = "openshift-mcp-server-config" ]; echo $?)"
    C36="$(mcp_render "$MCPD/mcpserver-custom-36.yaml.tmpl")"
    expect "mcp custom-36: no volumeSource/mountPath" "$(printf '%s' "$C36" | grep -qE 'volumeSource|mountPath'; [ $? -ne 0 ]; echo $?)"
else
    skip "MCPServer template checks (need mikefarah yq)"
fi
expect "setup-mcp-servers.sh has no inline MCPServer heredocs" "$(grep -q 'kind: MCPServer' "$ROOT_DIR/scripts/setup-mcp-servers.sh"; [ $? -ne 0 ]; echo $?)"

# vLLM >= 0.31 CPU backend treats --gpu-memory-utilization as the fraction of the memory limit to
# reserve (default 0.92 fails startup); every CPU vLLM manifest must set it explicitly.
CPU_VLLM_MISSING=""
for f in "$ROOT_DIR/lib/manifests/maas/models/qwen3-06b/llm/model.yaml" "$ROOT_DIR/demo/autorag-demo/manifests/bge-m3-embedding.yaml"; do
    grep -q -- '--gpu-memory-utilization=' "$f" || CPU_VLLM_MISSING="$CPU_VLLM_MISSING $f"
done
expect "CPU vLLM manifests set --gpu-memory-utilization (vLLM 0.31 CPU memory preflight)" "$([ -z "$CPU_VLLM_MISSING" ]; echo $?)" "$CPU_VLLM_MISSING"

################################################################################
echo
echo "$((TOTAL - FAILED))/$TOTAL passed${SKIPPED:+, $SKIPPED skipped}"
[ "$FAILED" -eq 0 ]
