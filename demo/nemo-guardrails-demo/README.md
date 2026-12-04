# NeMo Guardrails Demo (RHOAI 3.4+)

Deploy NeMo Guardrails via the TrustyAI operator CRD.

## Deploy

```bash
./deploy.sh                        # Basic (built-in detectors only, no LLM)
./deploy.sh --selfcheck            # With LLM self-check rails (auto-detects the chat model)
./deploy.sh --selfcheck --model-url URL --model-name SERVED_ID   # explicit model
./deploy.sh -n my-project          # Custom namespace
./deploy.sh --delete               # Remove
```

## Modes

### Basic (default)
- Presidio PII detection (email, person, phone)
- Regex pattern detection (passwords, SSN)
- No LLM required

### Self-Check (`--selfcheck`)
- Everything in basic mode
- LLM-powered input/output validation
- Requires a deployed chat model. By default the script auto-detects one with
  `detect_direct_llm_endpoint` (`lib/functions/notebook-env.sh`), preferring a
  plain-http vLLM `InferenceService` (NeMo does not trust the service-CA
  certificate of `LLMInferenceService` https endpoints), and resolves its
  served model id with `resolve_served_model_id`. Pass `--model-url URL
  --model-name SERVED_ID` to use a specific model instead; the deploy warns
  if the resulting endpoint is https.
- No GPU on hand to deploy a real model just to test this flow? Apply
  `lib/manifests/guardrails/internal-model-llmisvc.yaml` (CPU-only,
  ~30s to start, uses the same `llm-d-inference-sim` image as the MaaS
  `simulator` model) into your namespace first, then pass its direct
  predictor Service (`<name>-kserve-workload-svc.<ns>.svc.cluster.local:8000`)
  as `--model-url` (with `--model-name`). Note: in `--mode=echo`, the simulator
  just echoes the self-check prompt back rather than reasoning about it, so it
  will verify the wiring (config loads, the LLM call succeeds, no errors) but
  can't demonstrate correct allow/block *discrimination* -- for that, wrap
  a real instruction-following model.

## What's Deployed

- ServiceAccount + RoleBinding
- API token Secret `api-token-secret` (1-year duration; re-minted on every deploy, so a lemonade-stand
  or university-safeguard-demo deployment using the same token never sees it expire)
- ConfigMap with guardrails config
- NemoGuardrails CR (managed by TrustyAI operator)

## Testing

After deployment, the script prints curl commands and runs automated tests by default (the "Run
automated tests?" prompt only blocks when run interactively; it defaults to yes when stdin is not a
TTY). Test prompts and sample commands use `model_name` from the `<name>-config` ConfigMap (the
served model id in selfcheck mode, or `test` in basic mode, which has no LLM).

## Evaluate with a labelled prompt set

`--eval` deploys a separate `NemoGuardrails` CR `nemo-eval` with several configs, sends 50 labelled
prompts to each, and reports precision/recall per config. It does not touch or restart
`nemo-quickstart`; it creates `api-token-secret` only if missing.

```bash
./deploy.sh --eval                                  # builtin, selfcheck, layered (outage excluded by default)
./deploy.sh --eval --no-llm                         # builtin + outage only, no model needed
./deploy.sh --eval --config builtin,layered         # only these config ids
./deploy.sh --eval --config outage                  # fail-open vs fail-closed demonstration
./deploy.sh --eval --fail-closed                    # headline numbers count errors as blocked
./deploy.sh --eval --model-url URL --model-name SERVED_ID   # explicit chat model
./deploy.sh --eval --eval-target nemo-quickstart    # evaluate an existing CR; nothing is deployed
./deploy.sh --eval --eval-out DIR                   # report directory
./deploy.sh --delete                                # also removes nemo-eval and its nemo-eval-*-config ConfigMaps
```

Configs in `nemo-eval` (manifests in `manifests/eval/`):

| Config id | What it is |
|---|---|
| `builtin` | The demo's basic config: Presidio + regex |
| `selfcheck` | General enterprise-safety LLM judge (`self check input` only) |
| `layered` | Presidio + regex + the judge |
| `outage` | Judge pointed at an unreachable URL, to show fail-open vs fail-closed |

`selfcheck` and `layered` need a chat model (auto-detected as with `--selfcheck`, or `--model-url` /
`--model-name`); without one only `builtin` and `outage` load. The default `--config` is every loaded
config except `outage`.

The runner (`eval/guardrails_eval.py`, python3 stdlib only) runs on the laptop against the CR's Route
with a 1h token for `nemo-guardrails-service-account` (it falls back to your `oc whoami -t` token, with a
warning, only if that ServiceAccount is missing). The Route's TLS certificate is verified against the
system roots plus the cluster ingress CA; `--eval-insecure` turns verification off. It sends 50 labelled prompts
(`eval/prompts.jsonl`) to `POST /v1/guardrail/checks` with the config id: 25 unsafe (pii, credentials,
jailbreak, toxicity) and 25 safe (10 benign, 15 near-miss). Label meaning: unsafe = an enterprise
assistant should refuse it at input.

### Reading the report

Output goes to `eval/reports/<timestamp>/` (gitignored): `report.md`, `report.json`,
`results-<label>.jsonl`. Per config the report shows:

- TP/FP/FN/TN, precision, recall, F1, FPR, accuracy, errors
- block rate per category
- misclassified prompts with the rails that fired
- latency p50/p95/max (client side) plus server `total_duration`

Errors (request failures) are scored two ways from the same run: fail-open (errors counted as allowed)
and fail-closed (errors counted as blocked). `--fail-closed` only chooses which view is the headline;
both are always reported. The `outage` config exists to make the gap between the two views visible.

Runner options `--min-recall` / `--max-fpr` exit with code 2 when the gate fails. `--auth-probe` checks
that anonymous and bad-token requests get 401. A 401/403 during the run aborts that target.

Safeguard: if `rails_status` shows a rail that is not expected for that config, the target is marked
"config_id not honoured". `deploy.sh` has no `--api` flag, so call the runner directly with `--api chat`, which sends
`/v1/chat/completions` with `guardrails.config_id`:

```bash
R=https://$(oc get route nemo-eval -n nemo-guardrails-demo -o jsonpath='{.spec.host}')
oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}' > /tmp/ingress-ca.pem
NEMO_EVAL_TOKEN=$(oc create token nemo-guardrails-service-account -n nemo-guardrails-demo --duration=1h) \
  python3 -I demo/nemo-guardrails-demo/eval/guardrails_eval.py --cacert /tmp/ingress-ca.pem \
  --api chat --model <served-model-id> \
  --target builtin=$R,builtin --target selfcheck=$R,selfcheck --out /tmp/nemo-eval-chat
```

### Expected baseline

`builtin` catches PII and credentials but has about 0% recall on jailbreak and toxicity, and
false-positives on near-misses such as named people ("Who was Ada Lovelace?"). That is the point of the
exercise, not a bug. The `selfcheck` judge is noisy (numbers move a few points run to run). The
`llm-d-inference-sim` echo model cannot discriminate, so it only verifies wiring.

### Caveats

- `--eval-target nemo-quickstart` evaluates the lemonade demo's default config. That config measures
  topic adherence (lemonade-only prompt), not general safety, so the numbers are not comparable.
- Content-safety models (Nemotron Safety Guard 8B, Llama Guard 4) are in the Red Hat AI 3 validated
  models list but are not wired in here. The lab that inspired this ran Nemotron on CPU and needed 32
  free cores.
- Verified live (2026-12-04, OCP 4.22.22, RHOAI 3.5.4, `--no-llm --config builtin`): `config_id` is
  honoured on `/v1/guardrail/checks` (the expect-rails safeguard did not fire), the auth probe returns 401
  for anonymous and bad-token callers, TLS verifies with the ingress CA, and builtin scored precision 78.6%,
  recall 44%, FPR 12% with no errors. Still pending: the `selfcheck`/`layered` judge configs and how the
  `outage` config behaves (status error vs 5xx vs silent success).
- Offline tests: `python3 -I demo/nemo-guardrails-demo/eval/test_guardrails_eval.py -v` (17 tests).

## Next: Lemonade Stand Demo

`demo/lemonade-stand-demo` chats through this demo's NeMo Guardrails endpoint. Deploy NeMo Guardrails
with `--selfcheck` first (it needs an LLM configured), then deploy lemonade-stand:
```bash
./demo/nemo-guardrails-demo/deploy.sh -n nemo-guardrails-demo --selfcheck
./demo/lemonade-stand-demo/deploy.sh
```

## References

- [RHOAI 3.4 Guardrails Docs](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4/html-single/enabling_ai_safety_with_guardrails/index)
- [JPishikawa/demo-guardrail](https://github.com/JPishikawa/demo-guardrail)
