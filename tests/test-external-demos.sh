#!/bin/bash
################################################################################
# Offline tests for scripts/deploy-external-demo.sh and
# lib/functions/external-demos.sh. No cluster, no network: a stub `oc` (state
# driven, argv logged) is put first on PATH and demo repos are local bare git
# repositories reached over file://. Commit SHAs are built at runtime.
#
# Usage: KUBECONFIG=/dev/null /bin/bash tests/test-external-demos.sh
# Needs: git, yq v4 (mikefarah), jq, envsubst. Works on macOS bash 3.2.
################################################################################

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNNER="$ROOT_DIR/scripts/deploy-external-demo.sh"

for t in git jq envsubst yq; do
    command -v "$t" >/dev/null 2>&1 || { echo "ERROR: $t is required"; exit 2; }
done
yq --version 2>/dev/null | grep -q mikefarah || { echo "ERROR: yq v4 (mikefarah) is required"; exit 2; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/state" "$WORK/tmp" "$WORK/src" "$WORK/remote"
export STUB_STATE="$WORK/state" STUB_LOG="$WORK/oc.log"

# Git isolation: no user config, no prompts, fixed identity
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.invalid
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.invalid
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"

TOTAL=0; FAILED=0
pass() { TOTAL=$((TOTAL + 1)); echo "  ok   $1"; }
fail() { TOTAL=$((TOTAL + 1)); FAILED=$((FAILED + 1)); echo "  FAIL $1"; [ -n "$2" ] && echo "       $2"; }
expect() { if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1" "$3"; fi; }
has() { printf '%s' "$OUT" | grep -qF -- "$1"; }
marker_has() { [ -f "$WORK/marker" ] && grep -qxF -- "$1" "$WORK/marker"; }
tmp_clean() { [ -z "$(ls -A "$WORK/tmp" 2>/dev/null)" ]; }
oclog_has() { grep -qF -- "$1" "$STUB_LOG" 2>/dev/null; }
oclog_empty() { [ ! -s "$STUB_LOG" ]; }

# --- stub oc -------------------------------------------------------------------
cat > "$WORK/bin/oc" <<'EOF'
#!/bin/bash
S="$STUB_STATE"
printf '%s\n' "$*" >> "$STUB_LOG"
case "$*" in
    whoami*) echo admin ;;
    "get datasciencecluster default-dsc -o json") [ -f "$S/dsc.json" ] && cat "$S/dsc.json" || exit 1 ;;
    "get csv -A -o json") [ -f "$S/csv.json" ] && cat "$S/csv.json" || exit 1 ;;
    "get nodes -o json") if [ -f "$S/nodes.json" ]; then cat "$S/nodes.json"; else echo '{"items":[]}'; fi ;;
    "get secret "*) n="$3"; [ -f "$S/secret-$n" ] || exit 1 ;;
    "get configmap external-demo-"*) n="$3"; n="${n#external-demo-}"; [ -f "$S/cm-$n.json" ] && cat "$S/cm-$n.json" || exit 1 ;;
    "apply -f -") cat >> "$S/applied.yaml" ;;
    delete*) : ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/oc"

reset_state() {
    rm -rf "$WORK/state"; mkdir -p "$WORK/state"; : > "$STUB_LOG"; rm -f "$WORK/marker"
    printf '%s' '{"spec":{"components":{"dashboard":{"managementState":"Managed","standard":{"managementState":"Managed"}}}}}' > "$WORK/state/dsc.json"
}

# --- fixture demo repos -----------------------------------------------------------
gen_demo_yaml() {
    local name="$1" variant="$2" yname="$1"
    local rhoai='rhoai: {min: "3.5", max_tested: "3.6", tested: ["3.5", "3.6"]}'
    local deploy='deploy: [deploy.sh, deploy]'
    local secrets='secrets_required: []'
    case "$variant" in
        namemis) yname="other-name" ;;
        floatmin) rhoai='rhoai: {min: 3.10}' ;;
        min36) rhoai='rhoai: {min: "3.6", max_tested: "3.6", tested: ["3.6"]}' ;;
        noentry) deploy='deploy: [missing.sh, deploy]' ;;
        noargs) deploy='deploy: [deploy.sh]' ;;
        trav1) deploy='deploy: [../x.sh, deploy]' ;;
        trav2) deploy='deploy: [/bin/sh, -c, "true"]' ;;
        secret) secrets='secrets_required: [{name: demo-token, env: DEMO_TEST_TOKEN}]' ;;
    esac
    if [ "$variant" = badsyntax ]; then
        printf 'schemaVersion: 1\nname: [unclosed\n'
        return
    fi
    cat <<EOF
schemaVersion: 1
name: $yname
version: 0.1.0
description: fixture demo
$rhoai
features: [{name: fixture, tier: GA}]
prereqs:
  dsc_components: [dashboard]
  operators: []
gpu: {count: 0}
namespaces: [$name-ns]
$secrets
entrypoints:
  $deploy
  verify: [deploy.sh, verify]
  cleanup: [deploy.sh, cleanup]
EOF
}

# make_demo_repo <name> <variant>: sets SHA1 (annotated v0.1.0) and SHA2 (lightweight v0.2.0 = main)
make_demo_repo() {
    local name="$1" variant="$2" d="$WORK/src/$1"
    mkdir -p "$d/toolkit-ops"
    git init -q "$d" >/dev/null 2>&1
    git -C "$d" symbolic-ref HEAD refs/heads/main
    gen_demo_yaml "$name" "$variant" > "$d/demo.yaml"
    printf 'demo|%s|fixture check|PASS\n' "$name" > "$d/toolkit-ops/demo-specs.conf"
    cat > "$d/deploy.sh" <<'EOF'
#!/bin/bash
{
    echo "cwd=$(pwd)"
    echo "args=$*"
    echo "argc=$#"
    echo "DEMO_NAMESPACE=$DEMO_NAMESPACE"
    echo "DEMO_REF=$DEMO_REF"
    echo "DEMO_SHA=$DEMO_SHA"
    echo "RHOAI_VERSION=$RHOAI_VERSION"
    echo "DEMO_DRY_RUN=$DEMO_DRY_RUN"
} > "$EXT_TEST_MARKER"
exit "${FIXTURE_RC:-0}"
EOF
    git -C "$d" add -A
    git -C "$d" commit -q -m "first"
    git -C "$d" tag -a v0.1.0 -m "release 0.1.0"
    SHA1=$(git -C "$d" rev-parse HEAD)
    echo "second" > "$d/CHANGELOG.md"
    git -C "$d" add -A
    git -C "$d" commit -q -m "second"
    git -C "$d" tag v0.2.0
    SHA2=$(git -C "$d" rev-parse HEAD)
    git clone -q --bare "$d" "$WORK/remote/$name.git" >/dev/null 2>&1
}

url_of() { echo "file://$WORK/remote/$1.git"; }
# write_conf <row>...: writes the registry used by the runner
write_conf() { : > "$WORK/demos.conf"; local r; for r in "$@"; do printf '%s\n' "$r" >> "$WORK/demos.conf"; done; }
row() { printf '%s|%s|%s|%s|%s' "$1" "$(url_of "$1")" "$2" "$3" "fixture demo"; }

# run_demo <args...>: sets OUT (stdout+stderr), RC; OUT_STD/ERR files kept separately
run_demo() {
    rm -f "$WORK/marker"
    ( PATH="$WORK/bin:$PATH" KUBECONFIG=/dev/null TMPDIR="$WORK/tmp" \
      EXTERNAL_DEMOS_CONF="$WORK/demos.conf" EXT_TEST_MARKER="$WORK/marker" \
      /bin/bash "$RUNNER" "$@" > "$WORK/stdout.txt" 2> "$WORK/stderr.txt" )
    RC=$?
    OUT="$(cat "$WORK/stdout.txt" "$WORK/stderr.txt")"
}

echo "== building fixture repos"
make_demo_repo good good;       G1="$SHA1"; G2="$SHA2"
make_demo_repo badsyntax badsyntax; B1="$SHA1"
make_demo_repo noentry noentry; N1="$SHA1"
make_demo_repo trav1 trav1;     T1="$SHA1"
make_demo_repo trav2 trav2;     T2="$SHA1"
make_demo_repo namemis namemis; M1="$SHA1"
make_demo_repo floatmin floatmin; F1="$SHA1"
make_demo_repo min36 min36;     R1="$SHA1"
make_demo_repo secret secret;   S1="$SHA1"
make_demo_repo noargs noargs;   A1="$SHA1"

echo "== 1. --list with fixture registry"
reset_state; write_conf "$(row good v0.1.0 "$G1")"
run_demo --list
expect "list rc 0" "$RC" "rc=$RC"
has "good" && expect "list shows good" 0 || expect "list shows good" 1 "$OUT"
oclog_empty; expect "list never calls oc" $?
tmp_clean; expect "list leaves no tmp" $?

echo "== 2. --list with the real registry"
( PATH="$WORK/bin:$PATH" KUBECONFIG=/dev/null /bin/bash "$RUNNER" --list >/dev/null 2>&1 ); expect "real registry list rc 0" $?

echo "== 3. unknown name"
run_demo nosuch
[ "$RC" -ne 0 ]; expect "unknown name rc != 0" $?
has "not found"; expect "unknown name says not found" $?
tmp_clean; expect "unknown name leaves no tmp" $?

echo "== 4. malformed registry row (short SHA)"
write_conf "good|$(url_of good)|v0.1.0|abc1234|short"
run_demo good --rhoai-version 3.6
[ "$RC" -ne 0 ]; expect "short SHA rc != 0" $?
has "40 lowercase hex"; expect "short SHA message" $?
tmp_clean; expect "short SHA leaves no tmp" $?

echo "== 5. happy path"
reset_state; write_conf "$(row good v0.1.0 "$G1")"
run_demo good --rhoai-version 3.6
expect "deploy rc 0" "$RC" "rc=$RC: $OUT"
marker_has "args=deploy"; expect "entrypoint got arg deploy" $?
grep -q '^cwd=.*rhoai-demo\.' "$WORK/marker" 2>/dev/null; expect "entrypoint ran in temp clone" $?
marker_has "DEMO_NAMESPACE=good-ns"; expect "namespace defaults to namespaces[0]" $?
marker_has "DEMO_REF=v0.1.0"; expect "DEMO_REF is the tag" $?
marker_has "DEMO_SHA=$G1"; expect "DEMO_SHA is the pinned commit" $?
A="$WORK/state/applied.yaml"
[ "$(yq '.metadata.name' "$A" 2>/dev/null)" = "external-demo-good" ]; expect "registration ConfigMap applied" $?
[ "$(yq '.data.sha' "$A" 2>/dev/null)" = "$G1" ]; expect "registration sha" $?
[ "$(yq '.data.pinned' "$A" 2>/dev/null)" = "true" ]; expect "registration pinned true" $?
[ "$(yq '.data["demo-specs.conf"]' "$A" 2>/dev/null)" = "$(cat "$WORK/src/good/toolkit-ops/demo-specs.conf")" ]; expect "registration carries demo-specs.conf" $?
[ "$(yq '.metadata.labels["rhoai-toolkit.io/external-demo"]' "$A" 2>/dev/null)" = "good" ]; expect "registration label" $?
tmp_clean; expect "happy path removes tmp" $?

echo "== 6. -n override"
reset_state
run_demo good --rhoai-version 3.6 -n custom-ns
expect "-n rc 0" "$RC" "$OUT"
marker_has "DEMO_NAMESPACE=custom-ns"; expect "-n reaches entrypoint" $?
[ "$(yq '.metadata.namespace' "$WORK/state/applied.yaml" 2>/dev/null)" = "custom-ns" ]; expect "-n sets registration namespace" $?

echo "== 7. lightweight tag"
reset_state; write_conf "$(row good v0.2.0 "$G2")"
run_demo good --rhoai-version 3.6
expect "lightweight tag rc 0" "$RC" "$OUT"
marker_has "DEMO_SHA=$G2"; expect "lightweight tag resolves to commit" $?

echo "== 8. SHA mismatch"
reset_state; write_conf "$(row good v0.1.0 "$G2")"
run_demo good --rhoai-version 3.6
[ "$RC" -ne 0 ]; expect "SHA mismatch rc != 0" $?
has "SHA mismatch"; expect "SHA mismatch message" $?
[ ! -f "$WORK/marker" ]; expect "SHA mismatch never runs the entrypoint" $?
tmp_clean; expect "SHA mismatch leaves no tmp" $?

echo "== 9. tag absent"
reset_state; write_conf "$(row good v9.9.9 "$G1")"
run_demo good --rhoai-version 3.6
[ "$RC" -ne 0 ]; expect "missing tag rc != 0" $?
tmp_clean; expect "missing tag leaves no tmp" $?

echo "== 10. malformed demo.yaml variants"
reset_state
chk_variant() {
    write_conf "$(row "$1" v0.1.0 "$2")"
    run_demo "$1" --rhoai-version 3.6
    [ "$RC" -ne 0 ]; expect "$1: rc != 0" $?
    has "$3"; expect "$1: message '$3'" $? "$OUT"
    [ ! -f "$WORK/marker" ]; expect "$1: entrypoint not run" $?
    tmp_clean; expect "$1: no tmp left" $?
}
chk_variant badsyntax "$B1" "not valid YAML"
chk_variant noentry "$N1" "existing file"
chk_variant trav1 "$T1" "no '..'"
chk_variant trav2 "$T2" "no '..'"
chk_variant namemis "$M1" "does not match"
chk_variant floatmin "$F1" "quoted"

echo "== 11. rhoai.min above the cluster"
reset_state; write_conf "$(row min36 v0.1.0 "$R1")"
run_demo min36 --rhoai-version 3.5
[ "$RC" -ne 0 ]; expect "min gate rc != 0" $?
has "requires RHOAI >= 3.6"; expect "min gate message" $?
[ ! -f "$WORK/marker" ]; expect "min gate blocks entrypoint" $?

echo "== 12. RHOAI newer than tested"
run_demo min36 --rhoai-version 3.7
expect "untested version still deploys" "$RC" "$OUT"
has "not in rhoai.tested"; expect "untested version warns" $?

echo "== 13. no version flag and nothing detectable"
reset_state; write_conf "$(row good v0.1.0 "$G1")"
run_demo good
[ "$RC" -ne 0 ]; expect "unknown version rc != 0" $?
has "--rhoai-version"; expect "unknown version names the flag" $?
[ ! -f "$WORK/marker" ]; expect "unknown version blocks entrypoint" $?

echo "== 14. DSC component not Managed"
reset_state
printf '%s' '{"spec":{"components":{"dashboard":{"managementState":"Removed","standard":{"managementState":"Removed"}}}}}' > "$WORK/state/dsc.json"
run_demo good --rhoai-version 3.6
[ "$RC" -ne 0 ]; expect "DSC Removed rc != 0" $?
[ ! -f "$WORK/marker" ]; expect "DSC Removed blocks entrypoint" $?
run_demo good --rhoai-version 3.6 --skip-prereqs
expect "--skip-prereqs overrides" "$RC" "$OUT"

echo "== 15. missing demo input"
reset_state; write_conf "$(row secret v0.1.0 "$S1")"
run_demo secret --rhoai-version 3.6
[ "$RC" -ne 0 ]; expect "missing secret rc != 0" $?
has "demo-token"; expect "missing secret named" $?
( DEMO_TEST_TOKEN=present-value; export DEMO_TEST_TOKEN; run_demo secret --rhoai-version 3.6; exit "$RC" )
expect "env input satisfies prereq" $?
: > "$WORK/state/secret-demo-token"
run_demo secret --rhoai-version 3.6
expect "existing cluster secret satisfies prereq" "$RC" "$OUT"

echo "== 16. entrypoint failure"
reset_state; write_conf "$(row good v0.1.0 "$G1")"
( FIXTURE_RC=3; export FIXTURE_RC; run_demo good --rhoai-version 3.6; exit "$RC" ); R=$?
[ "$R" -eq 3 ]; expect "entrypoint rc propagated" $? "rc=$R"
[ ! -f "$WORK/state/applied.yaml" ]; expect "no registration after failure" $?
tmp_clean; expect "failure removes tmp" $?

echo "== 17. unpinned ref"
reset_state
run_demo good --ref main --rhoai-version 3.6
[ "$RC" -ne 0 ]; expect "--ref without --allow-unpinned refused" $?
has "unpinned"; expect "refusal says unpinned" $?
oclog_empty; tmp_clean; expect "refusal happens before any work" $?
run_demo good --ref main --allow-unpinned --rhoai-version 3.6
expect "--allow-unpinned rc 0" "$RC" "$OUT"
marker_has "DEMO_REF=main"; expect "DEMO_REF is the ref" $?
marker_has "DEMO_SHA=$G2"; expect "DEMO_SHA is the fetched commit" $?
[ "$(yq '.data.pinned' "$WORK/state/applied.yaml" 2>/dev/null)" = "false" ]; expect "registration pinned false" $?
has "UNPINNED"; expect "unpinned warns" $?

echo "== 18. --verify"
reset_state
run_demo good --verify --rhoai-version 3.6
expect "verify rc 0" "$RC" "$OUT"
marker_has "args=verify"; expect "verify entrypoint used" $?
oclog_has "apply"; [ $? -ne 0 ]; expect "verify writes no registration" $?

echo "== 18b. entrypoint without extra args gets no empty argument"
reset_state; write_conf "$(row noargs v0.1.0 "$A1")"
run_demo noargs --rhoai-version 3.6
expect "noargs rc 0" "$RC" "$OUT"
marker_has "argc=0"; expect "noargs entrypoint receives zero args" $?

echo "== 19. --cleanup uses the recorded commit"
reset_state; write_conf "$(row good v0.2.0 "$G2")"
printf '{"data":{"tag":"v0.1.0","sha":"%s"}}' "$G1" > "$WORK/state/cm-good.json"
run_demo good --cleanup --rhoai-version 3.6
expect "cleanup rc 0" "$RC" "$OUT"
marker_has "DEMO_SHA=$G1"; expect "cleanup ran the recorded commit" $?
marker_has "args=cleanup"; expect "cleanup entrypoint used" $?
oclog_has "delete configmap external-demo-good -n good-ns"; expect "registration deleted" $?
reset_state
run_demo good --cleanup --rhoai-version 3.6
expect "cleanup without registration rc 0" "$RC" "$OUT"
has "registry pin"; expect "cleanup without registration warns" $?
marker_has "DEMO_SHA=$G2"; expect "cleanup falls back to the registry pin" $?

echo "== 20. --dry-run"
reset_state
run_demo good --dry-run
expect "dry-run rc 0" "$RC" "$(cat "$WORK/stderr.txt")"
oclog_empty; expect "dry-run makes no oc call" $?
marker_has "DEMO_DRY_RUN=true"; expect "dry-run sets DEMO_DRY_RUN" $?
[ "$(yq '.kind' "$WORK/stdout.txt" 2>/dev/null)" = "ConfigMap" ]; expect "dry-run stdout is the ConfigMap" $?
grep -qF '${' "$WORK/stdout.txt"; [ $? -ne 0 ]; expect "dry-run output has no unrendered variables" $?
tmp_clean; expect "dry-run removes tmp" $?

echo "== 21. --keep-tmp"
reset_state
run_demo good --rhoai-version 3.6 --keep-tmp
expect "keep-tmp rc 0" "$RC" "$OUT"
[ "$(ls -A "$WORK/tmp" | wc -l | tr -d ' ')" = "1" ]; expect "keep-tmp keeps the clone" $?
rm -rf "$WORK/tmp"/*

echo "== 22. CLI route and lint"
route() {
    ( PATH="$WORK/bin:$PATH" KUBECONFIG=/dev/null TMPDIR="$WORK/tmp" EXTERNAL_DEMOS_CONF="$WORK/demos.conf" EXT_TEST_MARKER="$WORK/marker" \
      /bin/bash -c 'cd "$1"; source lib/utils/colors.sh; source lib/menus/commands.sh; shift; route_demo_command "$@"' _ "$ROOT_DIR" "$@" > "$WORK/stdout.txt" 2>&1 )
    RC=$?; OUT="$(cat "$WORK/stdout.txt")"
}
reset_state; write_conf "$(row good v0.1.0 "$G1")"
route external --list
expect "route: external --list rc 0" "$RC" "$OUT"
has "good"; expect "route: external --list shows fixture" $?
route good --dry-run --rhoai-version 3.6
expect "route: registered name falls through to the runner" "$RC" "$OUT"
marker_has "DEMO_DRY_RUN=true"; expect "route: runner executed the entrypoint" $?
route nosuch
[ "$RC" -ne 0 ]; expect "route: unknown demo rc != 0" $?
has "Unknown demo"; expect "route: unknown demo message" $?

CONF="$ROOT_DIR/lib/external-demos.conf"
ROWS=$(grep -vE '^[[:space:]]*(#|$)' "$CONF" || true)
if [ -n "$ROWS" ]; then
    DUPS=$(printf '%s\n' "$ROWS" | cut -d'|' -f1 | sort | uniq -d)
else
    DUPS=""
fi
[ -z "$DUPS" ]; expect "registry names are unique" $?
BAD=0
for n in $(printf '%s\n' "$ROWS" | cut -d'|' -f1); do
    ( EXTERNAL_DEMOS_CONF="$CONF" /bin/bash -c 'source "$1/lib/functions/external-demos.sh"; ext_demo_parse_row "$2"' _ "$ROOT_DIR" "$n" >/dev/null 2>&1 ) || BAD=1
    grep -q "^${n}|" "$ROOT_DIR/lib/external-repos.conf" && BAD=1
    for d in "$ROOT_DIR/demo/$n" "$ROOT_DIR/demo/$n-demo"; do
        if [ -d "$d" ] && ! grep -q 'deploy-external-demo.sh' "$d/deploy.sh" 2>/dev/null; then BAD=1; fi
    done
done
[ "$BAD" -eq 0 ]; expect "registry rows parse, are not legacy, obey the collision rule" $?
grep -q 'kind: ConfigMap' "$RUNNER" "$ROOT_DIR/lib/functions/external-demos.sh"; [ $? -ne 0 ]; expect "no inline ConfigMap YAML in script or lib" $?
/bin/bash -n "$RUNNER" "$ROOT_DIR/lib/functions/external-demos.sh" "$ROOT_DIR/lib/menus/commands.sh"; expect "bash -n" $?

echo ""
if [ "$FAILED" -eq 0 ]; then
    echo "ALL PASS ($TOTAL/$TOTAL passed)"
    exit 0
fi
echo "$FAILED of $TOTAL FAILED"
exit 1
