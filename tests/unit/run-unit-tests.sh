#!/bin/bash
################################################################################
# run-unit-tests.sh -- offline unit tests for platform detection, rosa-cli
# helpers and ROSA-aware installer defaults.
#
# NO live cluster: `oc` is a fake that serves JSON fixtures through the
# toolkit-ops mock-oc.py; `rosa`, `aws` and `openssl` are fakes that log.
#
# Usage:
#   bash tests/unit/run-unit-tests.sh
#   TEST_BASH=/bin/bash bash tests/unit/run-unit-tests.sh   # macOS bash 3.2
################################################################################
set -u
unset KUBECONFIG
T="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$T/../.." && pwd)"
FX="$T/fixtures"
MOCK="$REPO/.claude/skills/toolkit-ops/tests/mock-oc.py"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rosa-unit-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
export FAKE_OC_LOG="$WORK/oc.log" FAKE_ROSA_LOG="$WORK/rosa.log" FAKE_AWS_LOG="$WORK/aws.log" FAKE_OPENSSL_LOG="$WORK/openssl.log"
export FAKE_OC_SERVER="https://api.rosa-hcp-test.mock.test:443"
: > "$FAKE_OC_LOG"; : > "$FAKE_ROSA_LOG"; : > "$FAKE_AWS_LOG"; : > "$FAKE_OPENSSL_LOG"

# --- fake oc -----------------------------------------------------------------
cat > "$WORK/bin/oc" <<EOS
#!/bin/bash
echo "\$*" >> "\$FAKE_OC_LOG"
if [ "\${1:-}" = "whoami" ] && [ "\${2:-}" = "--show-server" ]; then
    [ -n "\${MOCK_OC_UNREACHABLE:-}" ] && exit 1
    echo "\${FAKE_OC_SERVER:-}"; exit 0
fi
case "\${1:-}" in
    get|whoami|auth) exec python3 -I "$MOCK" "\$@" ;;
    *) exit 0 ;;
esac
EOS

# --- fake rosa ---------------------------------------------------------------
cat > "$WORK/bin/rosa" <<'EOS'
#!/bin/bash
echo "$*" >> "$FAKE_ROSA_LOG"
prev=""
for a in "$@"; do
    [ "$prev" = "--from-file" ] && ls -l "$a" >> "$FAKE_ROSA_LOG" 2>&1
    prev="$a"
done
case "${1:-}" in
    whoami) [ "${FAKE_ROSA_WHOAMI_RC:-0}" = "0" ] && echo "OCM Account Email: tester@example.test"; exit "${FAKE_ROSA_WHOAMI_RC:-0}" ;;
    version) echo "1.2.0"; exit 0 ;;
    list)
        case "${2:-}" in
            clusters)     cat "${FAKE_ROSA_CLUSTERS:-/dev/null}" ;;
            machinepools) cat "${FAKE_ROSA_MACHINEPOOLS:-/dev/null}" ;;
            idps)         cat "${FAKE_ROSA_IDPS:-/dev/null}" ;;
        esac; exit 0 ;;
    describe) cat "${FAKE_ROSA_DESCRIBE:-/dev/null}"; exit 0 ;;
    *) exit 0 ;;
esac
EOS

# --- fake aws / openssl ------------------------------------------------------
cat > "$WORK/bin/aws" <<'EOS'
#!/bin/bash
echo "$*" >> "$FAKE_AWS_LOG"
exit 1
EOS
cat > "$WORK/bin/openssl" <<'EOS'
#!/bin/bash
echo "$*" >> "$FAKE_OPENSSL_LOG"
prev=""
for a in "$@"; do
    case "$prev" in -out|-keyout) : > "$a" ;; esac
    prev="$a"
done
exit 0
EOS
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

TB="${TEST_BASH:-bash}"
pass=0; fail=0
OUT=""; RC=0

# run_bash <script>: run in a fresh shell with strict mode; sets OUT (stdout+stderr) and RC
run_bash() {
    OUT=$("$TB" -c "set -euo pipefail; cd \"$REPO\"; $1" 2>&1) && RC=0 || RC=$?
}
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); echo "  FAIL: $1"; echo "        got rc=$RC out: $(echo "$OUT" | tail -5)"; }
# expect_out <name> <expected exact output (last line)> <script>
expect_out() {
    run_bash "$3"
    local last; last=$(echo "$OUT" | tail -1)
    if [ "$RC" = "0" ] && [ "$last" = "$2" ]; then ok; else bad "$1 (expected '$2')"; fi
}
# expect_contains <name> <substring> <script>   (any rc)
expect_contains() {
    run_bash "$3"
    case "$OUT" in *"$2"*) ok ;; *) bad "$1 (expected substring '$2')" ;; esac
}
# expect_rc <name> <rc-is-zero|rc-nonzero> <script>
expect_rc() {
    run_bash "$3"
    if [ "$2" = "rc-zero" ] && [ "$RC" = "0" ]; then ok
    elif [ "$2" = "rc-nonzero" ] && [ "$RC" != "0" ]; then ok
    else bad "$1 ($2)"; fi
}
use_oc() { export MOCK_OC_FIXTURE="$FX/$1"; unset MOCK_OC_UNREACHABLE TOOLKIT_PLATFORM TOOLKIT_PLATFORM_DETECTED 2>/dev/null || true; : > "$FAKE_OC_LOG"; }

PD="source lib/utils/platform-detect.sh;"
RC_LIB="source lib/utils/rosa-cli.sh;"

echo "== platform_from_fields =="
use_oc oc-rosa-hcp.json
expect_out "External/AWS"            rosa-hcp     "$PD platform_from_fields External AWS ''"
expect_out "External/Azure"          hcp-other    "$PD platform_from_fields External Azure ''"
expect_out "External/empty type"     hcp-other    "$PD platform_from_fields External '' ''"
expect_out "HA/AWS/rosa tag"         rosa-classic "$PD platform_from_fields HighlyAvailable AWS rosa"
expect_out "HA/AWS/no tag"           ocp-aws      "$PD platform_from_fields HighlyAvailable AWS ''"
expect_out "SingleReplica/AWS"       ocp-aws      "$PD platform_from_fields SingleReplica AWS ''"
expect_out "HA/BareMetal"            ocp-other    "$PD platform_from_fields HighlyAvailable BareMetal ''"
expect_out "all empty"               unknown      "$PD platform_from_fields '' '' ''"

echo "== detect_platform per fixture =="
use_oc oc-rosa-hcp.json;     expect_out "detect rosa-hcp"     rosa-hcp     "$PD detect_platform"
use_oc oc-ocp-aws.json;      expect_out "detect ocp-aws"      ocp-aws      "$PD detect_platform"
use_oc oc-rosa-classic.json; expect_out "detect rosa-classic" rosa-classic "$PD detect_platform"
use_oc oc-hcp-other.json;    expect_out "detect hcp-other"    hcp-other    "$PD detect_platform"
use_oc oc-rosa-hcp.json
export MOCK_OC_UNREACHABLE=1
expect_out "unreachable -> unknown" unknown "$PD detect_platform"
expect_rc  "unreachable exit 0" rc-zero "$PD detect_platform >/dev/null"
expect_out "unreachable predicates false" "no" "$PD if is_rosa_cluster || is_hcp_cluster; then echo yes; else echo no; fi"
unset MOCK_OC_UNREACHABLE

echo "== predicates =="
use_oc oc-rosa-hcp.json
expect_out "hcp predicates" "yes yes yes" "$PD is_hcp_cluster && a=yes || a=no; is_rosa_cluster && b=yes || b=no; is_rosa_hcp_cluster && c=yes || c=no; echo \$a \$b \$c"
use_oc oc-rosa-classic.json
expect_out "classic predicates" "no yes no" "$PD is_hcp_cluster && a=yes || a=no; is_rosa_cluster && b=yes || b=no; is_rosa_hcp_cluster && c=yes || c=no; echo \$a \$b \$c"
use_oc oc-ocp-aws.json
expect_out "ocp-aws predicates" "no no no" "$PD is_hcp_cluster && a=yes || a=no; is_rosa_cluster && b=yes || b=no; is_rosa_hcp_cluster && c=yes || c=no; echo \$a \$b \$c"

echo "== TOOLKIT_PLATFORM override =="
use_oc oc-ocp-aws.json
expect_out "override rosa-hcp" rosa-hcp "export TOOLKIT_PLATFORM=rosa-hcp; $PD detect_platform"
expect_out "override ocp alias" ocp-other "export TOOLKIT_PLATFORM=ocp; $PD detect_platform"
expect_rc  "invalid override rc 1" rc-nonzero "export TOOLKIT_PLATFORM=bogus; $PD detect_platform"
expect_contains "invalid override message" "Invalid TOOLKIT_PLATFORM" "export TOOLKIT_PLATFORM=bogus; $PD detect_platform || true"
expect_out "platform_set_override + auto" "ocp-aws" "$PD platform_set_override rosa-hcp; platform_set_override auto; detect_platform"
expect_rc  "platform_set_override invalid" rc-nonzero "$PD platform_set_override nonsense"

echo "== cache =="
use_oc oc-ocp-aws.json
run_bash "$PD detect_platform >/dev/null; detect_platform >/dev/null; is_rosa_cluster || true"
n=$(grep -c 'get infrastructure' "$FAKE_OC_LOG")
if [ "$n" = "1" ]; then ok; else RC=0; OUT="infrastructure calls: $n"; bad "oc called once across calls"; fi

echo "== require_rosa_cli =="
export FAKE_ROSA_WHOAMI_RC=1
expect_rc "whoami rc=1 -> rc 1" rc-nonzero "$RC_LIB require_rosa_cli"
expect_contains "login hint" "rosa login --use-auth-code" "$RC_LIB require_rosa_cli || true"
export FAKE_ROSA_WHOAMI_RC=0
expect_contains "whoami printed" "OCM Account Email" "$RC_LIB require_rosa_cli"

echo "== rosa_resolve_cluster =="
use_oc oc-rosa-hcp.json
export FAKE_ROSA_CLUSTERS="$FX/rosa/list-clusters.json" FAKE_ROSA_DESCRIBE="$FX/rosa/describe-cluster-hcp.json"
expect_out "via env" "rosa-hcp-test true" "$PD $RC_LIB export ROSA_CLUSTER_NAME=rosa-hcp-test; rosa_resolve_cluster; echo \$ROSA_CLUSTER_NAME \$ROSA_CLUSTER_IS_HCP"
expect_out "via arg" "rosa-hcp-test true" "$PD $RC_LIB rosa_resolve_cluster rosa-hcp-test; echo \$ROSA_CLUSTER_NAME \$ROSA_CLUSTER_IS_HCP"
expect_out "via external_id" "rosa-hcp-test true" "$PD $RC_LIB unset ROSA_CLUSTER_NAME; rosa_resolve_cluster; echo \$ROSA_CLUSTER_NAME \$ROSA_CLUSTER_IS_HCP"
# via API URL: external_id does not match, api.url does
python3 -I - "$WORK" <<'EOP'
import json, sys
w = sys.argv[1]
c = [{"name": "rosa-hcp-test", "external_id": "11111111-1111-1111-1111-111111111111",
      "api": {"url": "https://api.rosa-hcp-test.mock.test:443/"}, "hypershift": {"enabled": True}}]
json.dump(c, open(w + "/list-url.json", "w"))
dup = [{"name": "rosa-a", "external_id": "00000000-0000-0000-0000-000000000000", "api": {"url": "https://a.mock.test:443"}},
       {"name": "rosa-b", "external_id": "00000000-0000-0000-0000-000000000000", "api": {"url": "https://b.mock.test:443"}}]
json.dump(dup, open(w + "/list-dup.json", "w"))
EOP
export FAKE_ROSA_CLUSTERS="$WORK/list-url.json"
expect_out "via API url" "rosa-hcp-test" "$PD $RC_LIB unset ROSA_CLUSTER_NAME; rosa_resolve_cluster; echo \$ROSA_CLUSTER_NAME"
export FAKE_ROSA_CLUSTERS="$WORK/list-dup.json"
expect_rc "ambiguous -> error" rc-nonzero "$PD $RC_LIB unset ROSA_CLUSTER_NAME; rosa_resolve_cluster"
expect_contains "ambiguous message" "--cluster" "$PD $RC_LIB unset ROSA_CLUSTER_NAME; rosa_resolve_cluster || true"
export FAKE_ROSA_CLUSTERS="$FX/rosa/list-clusters.json"

echo "== machinepool helpers =="
run_bash "$RC_LIB rosa_mp_tsv \"\$(cat $FX/rosa/machinepools-hcp.json)\""; hcp_tsv="$OUT"
run_bash "$RC_LIB rosa_mp_tsv \"\$(cat $FX/rosa/machinepools-classic.json)\""; cls_tsv="$OUT"
if [ -n "$hcp_tsv" ] && [ "$hcp_tsv" = "$cls_tsv" ]; then ok; else RC=0; OUT="hcp: $hcp_tsv / classic: $cls_tsv"; bad "rosa_mp_tsv same output for HCP and classic"; fi
case "$hcp_tsv" in *"workers-auto	m5.2xlarge	0	1-4	0	false"*"gpu-pool	g5.2xlarge	1	-	1	true"*) ok ;; *) OUT="$hcp_tsv"; bad "rosa_mp_tsv columns" ;; esac
expect_out "untainted count" 2 "$RC_LIB rosa_untainted_pool_count \"\$(cat $FX/rosa/machinepools-hcp.json)\""
expect_out "untainted count all tainted" 0 "$RC_LIB rosa_untainted_pool_count \"\$(cat $FX/rosa/machinepools-all-tainted.json)\""
expect_rc "untainted pool min replicas 2 ok" rc-zero "$RC_LIB rosa_untainted_pool_with_min_replicas 2 \"\$(cat $FX/rosa/machinepools-hcp.json)\""
expect_rc "untainted pool min replicas 3 fails" rc-nonzero "$RC_LIB rosa_untainted_pool_with_min_replicas 3 \"\$(cat $FX/rosa/machinepools-hcp.json)\""
expect_rc "all tainted -> no untainted pool" rc-nonzero "$RC_LIB rosa_untainted_pool_with_min_replicas 1 \"\$(cat $FX/rosa/machinepools-all-tainted.json)\""
export FAKE_ROSA_IDPS="$FX/rosa/list-idps.json"
expect_rc "idp exists" rc-zero "$RC_LIB rosa_idp_exists htpasswd-test rosa-hcp-test"
expect_rc "idp missing" rc-nonzero "$RC_LIB rosa_idp_exists nope rosa-hcp-test"

echo "== apply_platform_defaults =="
IC="export ROOT_DIR=\"$REPO\"; QUIET=1; source lib/utils/colors.sh; source lib/utils/common.sh; source lib/utils/platform-detect.sh; source lib/functions/install-common.sh;"
APD="SKIP_NODE_SCALING=false; SKIP_ADMIN_USER=false; CREATE_ADMIN_USER=; apply_platform_defaults >/dev/null; echo \$SKIP_NODE_SCALING \$SKIP_ADMIN_USER"
use_oc oc-rosa-hcp.json;     expect_out "defaults rosa-hcp"     "true true"   "$IC $APD"
use_oc oc-rosa-classic.json; expect_out "defaults rosa-classic" "true true"   "$IC $APD"
use_oc oc-hcp-other.json;    expect_out "defaults hcp-other"    "true true"   "$IC $APD"
use_oc oc-ocp-aws.json;      expect_out "defaults ocp-aws"      "false false" "$IC $APD"
use_oc oc-rosa-hcp.json; export MOCK_OC_UNREACHABLE=1
expect_out "defaults unreachable" "false false" "$IC $APD"
unset MOCK_OC_UNREACHABLE
use_oc oc-rosa-hcp.json
expect_contains "CREATE_ADMIN_USER warning" "ignored" "$IC SKIP_NODE_SCALING=false; SKIP_ADMIN_USER=false; CREATE_ADMIN_USER=yes; apply_platform_defaults"
expect_contains "rosa edit machinepool hint" "rosa edit machinepool" "$IC SKIP_NODE_SCALING=false; SKIP_ADMIN_USER=false; apply_platform_defaults"
use_oc oc-ocp-aws.json
expect_out "override flag on ocp-aws" "true true" "$IC $PD platform_set_override rosa-hcp; $APD"

echo "== TLS on ROSA (create_gateway_tls_secret) =="
mkdir -p "$WORK/fakeroot/scripts" "$WORK/fakeroot/lib/manifests"
cat > "$WORK/fakeroot/scripts/setup-letsencrypt-tls.sh" <<EOS
#!/bin/bash
echo "\$*" >> "$WORK/le-marker"
exit 0
EOS
chmod +x "$WORK/fakeroot/scripts/setup-letsencrypt-tls.sh"
IC2="export ROOT_DIR=\"$WORK/fakeroot\" CLUSTER_DOMAIN=rosa-hcp-test.mock.test; QUIET=1; source lib/utils/colors.sh; source lib/utils/common.sh; source lib/utils/platform-detect.sh; source lib/functions/install-common.sh;"
use_oc oc-rosa-hcp.json; rm -f "$WORK/le-marker"; : > "$FAKE_AWS_LOG"
expect_rc "rosa-hcp TLS returns 0" rc-zero "$IC2 create_gateway_tls_secret"
if [ ! -e "$WORK/le-marker" ]; then ok; else RC=0; OUT="marker written"; bad "rosa-hcp: Let's Encrypt script not run"; fi
if grep -q 'create secret tls default-gateway-tls' "$FAKE_OC_LOG"; then ok; else RC=0; OUT="$(cat "$FAKE_OC_LOG" | tail -5)"; bad "rosa-hcp: router-ca secret created"; fi
if [ ! -s "$FAKE_AWS_LOG" ]; then ok; else RC=0; OUT="$(cat "$FAKE_AWS_LOG")"; bad "rosa-hcp: aws not called"; fi
expect_contains "rosa-hcp skip message" "skipping Let's Encrypt/Route53" "$IC2 create_gateway_tls_secret"
use_oc oc-ocp-aws.json; rm -f "$WORK/le-marker"
run_bash "$IC2 create_gateway_tls_secret || true"
if [ -s "$WORK/le-marker" ]; then ok; else bad "ocp-aws: Let's Encrypt script IS run"; fi
use_oc oc-rosa-hcp.json; : > "$FAKE_AWS_LOG"
run_bash "bash scripts/setup-letsencrypt-tls.sh letsencrypt </dev/null"
if [ "$RC" != "0" ]; then ok; else bad "setup-letsencrypt-tls.sh letsencrypt exits non-zero on rosa-hcp"; fi
case "$OUT" in *"TOOLKIT_PLATFORM=ocp-aws"*) ok ;; *) bad "letsencrypt error mentions override" ;; esac
if [ ! -s "$FAKE_AWS_LOG" ]; then ok; else RC=0; OUT="$(cat "$FAKE_AWS_LOG")"; bad "letsencrypt on rosa-hcp: aws not called"; fi

echo "== _htpasswd_add password injection =="
# Stub bcrypt (not installed everywhere): hashpw returns "$2b$12$" + hex(password) so the test can
# prove the password reached python byte-for-byte. The code under test only changes how it is passed in.
mkdir -p "$WORK/pymods"
cat > "$WORK/pymods/bcrypt.py" <<'EOP'
def gensalt():
    return b"salt"
def hashpw(pw, salt):
    return b"$2b$12$" + pw.hex().encode()
EOP
PW="it's \"q\" \$(touch $WORK/pwned) back\\slash"
export PYTHONPATH="$WORK/pymods"
rm -f "$WORK/htp" "$WORK/pwned"
IH="export ROOT_DIR=\"$REPO\"; QUIET=1; source lib/utils/colors.sh; source lib/utils/common.sh; source lib/functions/install-common.sh;"
run_bash "$IH _htpasswd_add \"$WORK/htp\" tester \"\$(printf '%s' \"it's \\\"q\\\" \\\$(touch $WORK/pwned) back\\\\slash\")\""
if [ "$RC" = "0" ] && [ ! -e "$WORK/pwned" ]; then ok; else bad "no code execution from password"; fi
line=$(cat "$WORK/htp" 2>/dev/null || true)
case "$line" in 'tester:$2b$'*) ok ;; *) OUT="$line"; bad "htpasswd line format user:\$2b..." ;; esac
want=$(python3 -I -c 'import sys; print(sys.argv[1].encode().hex())' "it's \"q\" \$(touch $WORK/pwned) back\\slash")
case "$line" in *"$want") ok ;; *) OUT="$line / want $want"; bad "password reached python intact" ;; esac
unset PYTHONPATH

#@@CASES@@

echo "== rosa/aws safety =="
if grep -qE '^(create|edit|delete|grant|revoke|login|logout|init) ' "$FAKE_ROSA_LOG" || grep -vE '^(whoami|list|describe|version)( |$)|^-rw|^ls' "$FAKE_ROSA_LOG" | grep -q .; then
    RC=0; OUT="$(cat "$FAKE_ROSA_LOG")"; bad "rosa log contains only whoami|list|describe|version"
else ok; fi

echo ""
echo "Assertions: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
