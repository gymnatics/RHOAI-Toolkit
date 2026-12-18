#!/bin/bash
################################################################################
# Offline tests for scripts/deploy-external-model.sh and
# lib/functions/external-model.sh. No cluster needed: renders with --dry-run,
# uses a stub `oc` on PATH for the apply/delete paths, and checks that the
# static manifests (openai/gemini/bedrock) stay in parity with preset renders.
#
# Usage: bash tests/test-external-model-render.sh
# Needs: yq (v4), ruby
################################################################################

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT_DIR/scripts/deploy-external-model.sh"
STATIC="$ROOT_DIR/lib/manifests/maas/external-models"

for t in yq ruby envsubst; do
    command -v "$t" >/dev/null 2>&1 || { echo "ERROR: $t is required"; exit 2; }
done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

TOTAL=0; FAILED=0
pass() { TOTAL=$((TOTAL + 1)); echo "  ok   $1"; }
fail() { TOTAL=$((TOTAL + 1)); FAILED=$((FAILED + 1)); echo "  FAIL $1"; [ -n "$2" ] && echo "       $2"; }
# expect <name> <condition-result: 0=true>
expect() { if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1" "$3"; fi; }

# run <args...>: captures OUT, ERR, RC (stdin from /dev/null => non-TTY)
run() {
    OUT=$("$@" 2>"$WORK/err" </dev/null); RC=$?
    ERR=$(cat "$WORK/err")
}

BASE35=(--dry-run --rhoai-version 3.5 --yes --name deepseek-v4-flash --provider-type openai --endpoint https://openrouter.ai --path /api/v1/chat/completions --target-model deepseek/deepseek-v4.1-flash)

echo "== renders =="
run "$S" "${BASE35[@]}" --token-limit 100000/1h --token-limit 1000000/24h
KINDS=$(printf '%s\n' "$OUT" | yq ea -N '.kind' | tr '\n' ' ')
expect "3.5 kinds" "$([ "$KINDS" = "ExternalProvider ExternalModel MaaSModelRef MaaSSubscription MaaSAuthPolicy " ]; echo $?)" "got: $KINDS"
expect "no unrendered \${" "$(printf '%s\n' "$OUT" | grep -c '\${' | grep -qx 0; echo $?)"
expect "no Secret rendered" "$(printf '%s\n' "$OUT" | grep -q '^kind: Secret'; [ $? -ne 0 ]; echo $?)"
N=$(printf '%s\n' "$OUT" | ruby -ryaml -e 'd=YAML.load_stream(STDIN.read).compact; s=d.find{|x|x["kind"]=="MaaSSubscription"}; puts s["spec"]["modelRefs"][0]["tokenRateLimits"].size; p s["spec"]["owner"]["users"]' | tr '\n' ' ')
expect "2 token limits, empty users []" "$([ "$N" = "2 [] " ]; echo $?)" "got: $N"
WEIGHT=$(printf '%s\n' "$OUT" | yq ea -N 'select(.kind=="ExternalModel") | .spec.externalProviderRefs[0].weight')
expect "weight rendered as integer 100" "$([ "$WEIGHT" = "100" ]; echo $?)"
LBL=$(printf '%s\n' "$OUT" | yq ea -N 'select(.kind=="ExternalProvider") | .metadata.labels["rhoai-toolkit.io/external-provider"]')
expect "toolkit label on ExternalProvider" "$([ "$LBL" = "openrouter-ai" ]; echo $?)" "got: $LBL"

run "$S" "${BASE35[@]}" --user alice --user bob
U=$(printf '%s\n' "$OUT" | yq ea -N 'select(.kind=="MaaSAuthPolicy") | .spec.subjects.users[]' | tr '\n' ' ')
expect "auth users are plain strings" "$([ "$U" = "alice bob " ]; echo $?)" "got: $U"
T=$(printf '%s\n' "$OUT" | yq ea -N 'select(.kind=="MaaSAuthPolicy") | .spec.subjects.users[0] | type')
expect "auth user type is !!str" "$([ "$T" = "!!str" ]; echo $?)" "got: $T"

run "$S" --rhoai-version 3.4 --provider openai --dry-run --yes
V=$(printf '%s\n' "$OUT" | yq ea -N 'select(.kind=="ExternalModel") | .apiVersion')
expect "3.4 renders maas.opendatahub.io ExternalModel" "$([ "$V" = "maas.opendatahub.io/v1alpha1" ]; echo $?)"
expect "3.4 renders no ExternalProvider" "$(printf '%s\n' "$OUT" | grep -q 'kind: ExternalProvider'; [ $? -ne 0 ]; echo $?)"

run "$S" --rhoai-version 3.4 --provider gemini --dry-run --yes
expect "3.4 gemini refused (RHOAIENG-68592)" "$([ $RC -ne 0 ] && printf '%s' "$ERR" | grep -q RHOAIENG-68592; echo $?)"

run "$S" --provider openai --dry-run --rhoai-version 3.5 --yes --skip-governance
K=$(printf '%s\n' "$OUT" | yq ea -N '.kind' | tr '\n' ' ')
expect "--skip-governance drops subscription/auth policy" "$([ "$K" = "ExternalProvider ExternalModel MaaSModelRef " ]; echo $?)" "got: $K"

run "$S" --provider openai --dry-run --rhoai-version 3.5 --yes -n my-ns --output-dir "$WORK/outdir"
expect "--output-dir writes kustomization + namespace" "$([ -f "$WORK/outdir/kustomization.yaml" ] && [ -f "$WORK/outdir/namespace.yaml" ] && [ -f "$WORK/outdir/external-model.yaml" ]; echo $?)"
expect "output-dir kustomization lists files" "$(yq -N '.resources | length' "$WORK/outdir/kustomization.yaml" | grep -qx 6; echo $?)"

echo "== negatives =="
neg() { # name pattern args...
    local name="$1" pat="$2"; shift 2
    run "$S" "$@"
    expect "$name" "$([ $RC -ne 0 ] && printf '%s' "$ERR" | grep -qi -- "$pat"; echo $?)" "rc=$RC err=$ERR"
}
neg "Bad_Name rejected" "DNS-1123" --provider openai --dry-run --rhoai-version 3.5 --yes --name Bad_Name
neg "endpoint :8443 rejected" "port" --provider openai --dry-run --rhoai-version 3.5 --yes --endpoint https://x.example.com:8443
neg "--port 8000 rejected" "port" --provider openai --dry-run --rhoai-version 3.5 --yes --port 8000
neg "--tls false rejected" "plaintext" --provider openai --dry-run --rhoai-version 3.5 --yes --tls false
neg "limit 10k/1h rejected" "token limit" --provider openai --dry-run --rhoai-version 3.5 --yes --token-limit 10k/1h
neg "limit 100/1d rejected" "window" --provider openai --dry-run --rhoai-version 3.5 --yes --token-limit 100/1d
neg "limit 0/1h rejected" "token limit" --provider openai --dry-run --rhoai-version 3.5 --yes --token-limit 0/1h
neg "weight 101 rejected" "weight" --provider openai --dry-run --rhoai-version 3.5 --yes --weight 101
neg "quote in target model rejected" "double quotes" --provider openai --dry-run --rhoai-version 3.5 --yes --target-model 'a"b'
neg "non-apikey auth needs --secret-name" "bring-your-own-secret" --provider openai --dry-run --rhoai-version 3.5 --yes --auth-type sigv4
neg "unknown preset rejected" "Unknown preset" --provider nope --dry-run --rhoai-version 3.5 --yes
neg "--output-dir needs --dry-run" "dry-run" --provider openai --output-dir "$WORK/x" --rhoai-version 3.5 --yes

run "$S" --dry-run --rhoai-version 3.5 --name x
M=$([ $RC -ne 0 ] && printf '%s' "$ERR" | grep -q -- '--endpoint' && printf '%s' "$ERR" | grep -q -- '--provider-type' && printf '%s' "$ERR" | grep -q -- '--target-model'; echo $?)
expect "non-TTY missing inputs listed" "$M" "$ERR"

run "$S" --provider openai --dry-run --rhoai-version 3.5 --yes --api-format openai-responses
expect "apiFormat openai-responses warns 'not listed'" "$(printf '%s' "$ERR" | grep -q 'not listed'; echo $?)"
P=$(printf '%s\n' "$OUT" | yq ea -N 'select(.kind=="ExternalModel") | .spec.externalProviderRefs[0].path')
expect "openai-responses default path" "$([ "$P" = "/v1/responses" ]; echo $?)" "got: $P"

run "$S" --list-providers
expect "--list-providers lists 5 presets" "$([ "$(printf '%s\n' "$OUT" | grep -cE '^  (openai|gemini|bedrock|anthropic|openrouter) ')" = 5 ]; echo $?)"
expect "--list-providers offline note" "$(printf '%s' "$OUT" | grep -q 'live enum unavailable'; echo $?)"
expect "openrouter preset has verified path note" "$(printf '%s' "$OUT" | grep -q 'verified'; echo $?)"

echo "== stub oc: apply / delete paths =="
cat > "$WORK/bin/oc" <<'STUB'
#!/bin/bash
echo "$*" >> "$STUB_LOG"
case "$*" in
    whoami*) exit 0 ;;
    "create secret"*) echo "apiVersion: v1"; echo "kind: Secret"; exit 0 ;;
    "apply"*) cat > /dev/null; exit 0 ;;
    "get secret"*|"get namespace"*|"get crd"*) exit 1 ;;
    *"externalmodels.inference.opendatahub.io -n"*"range .items"*)
        [ -n "$STUB_OTHERS" ] && echo "other-model openrouter-ai"; exit 0 ;;
    *"externalmodels.inference.opendatahub.io deepseek-v4-flash"*externalProviderRefs*) printf 'openrouter-ai'; exit 0 ;;
    *"externalproviders.inference.opendatahub.io openrouter-ai"*secretRef*) printf 'openrouter-ai-api-key'; exit 0 ;;
    "get csv -n redhat-ods-operator"*) printf '%s' "$STUB_CSV"; exit 0 ;;
    *maasmodelref*jsonpath*) printf 'Ready'; exit 0 ;;
    *ingresses.config*) printf 'apps.test.example.com'; exit 0 ;;
    *) exit 0 ;;
esac
STUB
chmod +x "$WORK/bin/oc"
export STUB_LOG="$WORK/oc.log"
KEYFILE="$WORK/key.txt"
printf 'SENTINEL-KEY-123\n' > "$KEYFILE"

: > "$STUB_LOG"
OUT=$(PATH="$WORK/bin:$PATH" "$S" --provider openai --rhoai-version 3.5 --yes --api-key-file "$KEYFILE" --timeout 1 2>&1 </dev/null); RC=$?
expect "apply run succeeds" "$RC" "rc=$RC out=$OUT"
expect "sentinel not in oc argv" "$(grep -q SENTINEL-KEY-123 "$STUB_LOG"; [ $? -ne 0 ]; echo $?)"
expect "sentinel not in script output" "$(printf '%s' "$OUT" | grep -q SENTINEL-KEY-123; [ $? -ne 0 ]; echo $?)"
expect "secret created from file" "$(grep -q 'create secret generic openai-api-key --from-file=api-key=' "$STUB_LOG"; echo $?)"
expect "secret labelled ipp-managed (3.5)" "$(grep -q 'label secret openai-api-key .*inference.llm-d.ai/ipp-managed=true' "$STUB_LOG"; echo $?)"
expect "temp key file removed" "$(! ls "${TMPDIR:-/tmp}"/tmp.* 2>/dev/null | xargs grep -l SENTINEL-KEY-123 >/dev/null 2>&1; echo $?)"

: > "$STUB_LOG"
OUT=$(EXTERNAL_MODEL_API_KEY=SENTINEL-KEY-123 PATH="$WORK/bin:$PATH" "$S" --provider openai --rhoai-version 3.5 --yes --timeout 1 2>&1 </dev/null); RC=$?
expect "env-var key: run succeeds" "$RC" "rc=$RC out=$OUT"
expect "env-var key: sentinel not in argv" "$(grep -q SENTINEL-KEY-123 "$STUB_LOG"; [ $? -ne 0 ]; echo $?)"
expect "env-var key: sentinel not in output" "$(printf '%s' "$OUT" | grep -q SENTINEL-KEY-123; [ $? -ne 0 ]; echo $?)"

: > "$STUB_LOG"
OUT=$(PATH="$WORK/bin:$PATH" "$S" --provider openai --rhoai-version 3.4 --yes --api-key-file "$KEYFILE" --timeout 1 2>&1 </dev/null); RC=$?
expect "3.4 apply uses bbr-managed label" "$(grep -q 'inference.networking.k8s.io/bbr-managed=true' "$STUB_LOG"; echo $?)" "$OUT"

: > "$STUB_LOG"
OUT=$(PATH="$WORK/bin:$PATH" "$S" --provider openai --rhoai-version 3.5 --yes --timeout 1 2>&1 </dev/null); RC=$?
expect "no key and no secret -> error" "$([ $RC -ne 0 ]; echo $?)" "$OUT"

OUT=$(PATH="$WORK/bin:$PATH" "$S" --delete --name deepseek-v4-flash --dry-run --rhoai-version 3.5 2>&1 </dev/null); RC=$?
expect "delete dry-run rc 0" "$RC" "$OUT"
for pat in "delete maassubscription" "delete maasauthpolicy" "delete maasmodelref deepseek-v4-flash" "delete externalmodels.inference.opendatahub.io deepseek-v4-flash" "delete externalproviders.inference.opendatahub.io openrouter-ai" "delete secret openrouter-ai-api-key"; do
    expect "delete plan: $pat" "$(printf '%s' "$OUT" | grep -q "oc $pat"; echo $?)"
done
expect "delete dry-run executes nothing" "$(grep -q '^delete' "$STUB_LOG"; [ $? -ne 0 ]; echo $?)"

OUT=$(STUB_OTHERS=1 PATH="$WORK/bin:$PATH" "$S" --delete --name deepseek-v4-flash --dry-run --rhoai-version 3.5 2>&1 </dev/null); RC=$?
expect "delete keeps shared provider/secret" "$(printf '%s' "$OUT" | grep -q 'oc delete externalproviders'; [ $? -ne 0 ]; echo $?)" "$OUT"
expect "delete still removes model" "$(printf '%s' "$OUT" | grep -q 'oc delete maasmodelref deepseek-v4-flash'; echo $?)"

echo "== static/preset parity =="
canon() { # canon <files...> -> canonical JSON, sorted by kind, labels/weight/empty-users stripped
    ruby -ryaml -rjson -e '
        docs = ARGV.flat_map { |f| YAML.load_stream(File.read(f)).compact }
        docs.each do |d|
            (d["metadata"] || {}).delete("labels")
            (d.dig("spec", "externalProviderRefs") || []).each { |r| r.delete("weight") }
            %w[owner subjects].each do |k|
                s = d.dig("spec", k)
                s.delete("users") if s && s["users"] == []
            end
        end
        sorter = lambda { |o| o.is_a?(Hash) ? o.keys.sort.each_with_object({}) { |k, h| h[k] = sorter.call(o[k]) } : (o.is_a?(Array) ? o.map { |e| sorter.call(e) } : o) }
        puts JSON.pretty_generate(docs.sort_by { |d| d["kind"] }.map { |d| sorter.call(d) })
    ' "$@"
}
for p in openai gemini bedrock; do
    for ver in 3.5 3.4; do
        extra=""
        [ "$p" = gemini ] && [ "$ver" = 3.4 ] && extra="--force"
        "$S" --provider "$p" --dry-run --rhoai-version "$ver" --yes $extra > "$WORK/r.yaml" 2>/dev/null </dev/null
        if [ "$ver" = 3.5 ]; then
            files=("$STATIC/$p/model/external-provider.yaml" "$STATIC/$p/model/external-model.yaml")
        else
            files=("$STATIC/$p/model/external-model-34.yaml")
        fi
        files+=("$STATIC/$p/maas/maas-model.yaml" "$STATIC/$p/maas/maas-subscription.yaml" "$STATIC/$p/maas/maas-auth-policy.yaml")
        canon "$WORK/r.yaml" > "$WORK/a.json"
        canon "${files[@]}" > "$WORK/b.json"
        if diff -u "$WORK/b.json" "$WORK/a.json" > "$WORK/diff.txt"; then
            pass "parity $p on $ver"
        else
            fail "parity $p on $ver" "(static vs rendered diff follows)"; cat "$WORK/diff.txt"
        fi
    done
done

echo "== RHOAI 3.6 gates =="
OUT=$("$S" --dry-run --rhoai-version 3.6 --yes --name gpt-x --provider-type openai --endpoint https://api.openai.com --path /v1/chat/completions --target-model gpt-x 2>/dev/null </dev/null); RC=$?
KINDS=$(printf '%s\n' "$OUT" | yq ea -N '.kind' 2>/dev/null | tr '\n' ' ')
expect "3.6 openai dry-run renders ExternalProvider..MaaSAuthPolicy" "$([ "$RC" -eq 0 ] && [ "$KINDS" = "ExternalProvider ExternalModel MaaSModelRef MaaSSubscription MaaSAuthPolicy " ]; echo $?)" "rc=$RC kinds=$KINDS"
OUT=$("$S" --dry-run --rhoai-version 3.6 --yes --name b1 --provider-type bedrock --endpoint bedrock-runtime.us-east-1.amazonaws.com --path /model/x/invoke --target-model x --auth-type sigv4 --secret-name my-aws 2>&1 </dev/null); RC=$?
expect "3.6 (patch level unknown) sigv4: warns, not blocked" "$([ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'RHAI-153741'; echo $?)" "rc=$RC $OUT"
for v in 3.6.0 3.6.1; do
    OUT=$(STUB_CSV=$v PATH="$WORK/bin:$PATH" "$S" --dry-run --yes --name b1 --provider-type bedrock --endpoint bedrock-runtime.us-east-1.amazonaws.com --path /model/x/invoke --target-model x --auth-type oauth2 --secret-name my-aws 2>&1 </dev/null); RC=$?
    if [ "$v" = 3.6.0 ]; then
        expect "3.6.0 detected: oauth2 blocked without --force (RHAI-153741)" "$([ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'RHAI-153741'; echo $?)" "rc=$RC $OUT"
        OUT=$(STUB_CSV=$v PATH="$WORK/bin:$PATH" "$S" --dry-run --force --yes --name b1 --provider-type bedrock --endpoint bedrock-runtime.us-east-1.amazonaws.com --path /model/x/invoke --target-model x --auth-type oauth2 --secret-name my-aws 2>&1 </dev/null); RC=$?
        expect "3.6.0 detected: oauth2 allowed with --force" "$RC" "rc=$RC $OUT"
    else
        expect "3.6.1 detected: oauth2 not blocked" "$RC" "rc=$RC $OUT"
    fi
done

echo ""
if [ "$FAILED" -eq 0 ]; then
    echo "ALL PASS ($TOTAL/$TOTAL)"
    exit 0
fi
echo "FAILED ($FAILED of $TOTAL)"
exit 1
