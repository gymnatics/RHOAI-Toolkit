# Micro Financial Loan Demo

Predictive ML + LLM-powered explanation for loan approval decisions.

Based on [cbtham/micro-financial-loan](https://github.com/cbtham/micro-financial-loan).

## What It Does

1. **Predictive Model** (scikit-learn) -- classifies loan applications as approved/rejected based on credit score, income, DTI ratio, etc.
2. **LLM Explanation** (Qwen3 via MaaS) -- explains the prediction in natural language, helping loan officers understand why
3. **Web Application** -- Flask app that combines both models into a single interface

## Deploy

```bash
./deploy.sh                         # Deploy to 'financial-loan-demo' namespace
./deploy.sh --llm-url URL           # Specify LLM endpoint manually
./deploy.sh -n <ns> --deploy-model  # (Re)deploy only the predictive model and repoint the web app, then exit
./deploy.sh --delete                # Remove
```

The deploy script:
- Clones the repo from GitHub
- Deploys a workbench for notebook development
- Sets up MinIO for model storage
- Auto-detects the MaaS gateway or InferenceService endpoint for LLM inference
- Configures the web app with both model endpoints
- If a trained model already exists in S3, also deploys the predictive model (same as `--deploy-model`, non-fatal if it fails)

### Deploying the predictive model (end-to-end)

The predictive model isn't deployed on a first `deploy.sh` run; it needs a trained artifact first:

1. `./deploy.sh -n financial-loan-demo` — deploys the workbench, storage and web app (web app falls back to mock predictions until a model is deployed).
2. In the `model-training` workbench, run `notebooks/predictive-model-development.ipynb`. It trains the scikit-learn classifier and uploads `model.joblib` to `s3://models/microloan/model.joblib` via data connection `aws-connection-minio`.

   **Training data:** the notebook uses, in order, `s3://datasets/microloan-dataset/application_train.csv` (the real Kaggle [Home Credit Default Risk](https://www.kaggle.com/c/home-credit-default-risk) file, uploaded by `deploy.sh` when you give it a Kaggle API token), a Kaggle download if `KAGGLE_API_TOKEN` (or `KAGGLE_USERNAME`/`KAGGLE_KEY`) is set in the workbench, and otherwise **synthetic data** generated in the notebook (50,000 seeded rows, no Kaggle account, no egress for the data). The synthetic data has the 17 columns the notebook uses with the Home Credit category values, so the model's 49 features match the web app unchanged, and a ~8% default rate. Metrics then describe synthetic applicants, not real loans. Kaggle's competition rules do not allow redistributing the real file, so it is never bundled.
3. `./deploy.sh -n financial-loan-demo --deploy-model` — creates `ServingRuntime` `mlserver-runtime` (from template `mlserver-runtime-template` in `redhat-ods-applications`) and `InferenceService` `microloan-sklearn`, waits up to 300s for it to be Ready, sets `SKLEARN_API_URL` in `ConfigMap` `webapp-config`, and restarts `deployment/microloan-webapp`.

**Web app encoding (toolkit fix):** the vendored `web-application/backend/app.py` maps the form's categorical values to the model's training columns (dataset values with spaces, e.g. `NAME_EDUCATION_TYPE_Higher education`) and derives the income type from the occupation. The upstream app used underscore names that the model never saw, so education, family status, housing and occupation had no effect on predictions.

Confirm it worked from the web app logs:
- `✓ Using API endpoint for prediction` — the real model is being used.
- `Using mock prediction` — no predictive model deployed yet (fallback).

`/api/explain` reads the last prediction from the Flask session cookie, so call `/api/predict` first in the same session — otherwise it returns "No prediction data available. Please run a prediction first." (expected, not a bug).

## Model Registry (optional)

If a Model Registry exists, `deploy.sh` wires it into the workbench so cell 26 of `notebooks/predictive-model-development.ipynb` can register the trained classifier (`loan-approval-classifier` version + artifact).

- **Detection:** `resolve_model_registry_endpoint` (`lib/functions/model-registry.sh`) reads the Service port names: `https-api` (RHOAI 3.5, 8443, kube-rbac-proxy) or legacy `http-api`.
- **Route:** for https it uses the operator's HTTPS Route (`https://<route-host>`) with CA `/etc/pki/tls/custom-certs/ca-bundle.crt`. The operator-owned NetworkPolicy `<registry>-https-route` in `rhoai-model-registries` only admits ingress routers and namespaces labelled `opendatahub.io/generated-namespace=true` on 8443, so a normal project namespace cannot reach the Service (connections time out). `MODEL_REGISTRY_USE_SERVICE=1` forces the in-cluster `.svc` URL with the service CA; you must then allow ingress yourself.
- **Access:** `grant_model_registry_access` creates RoleBinding `<registry>-<project>-sa-access` in `rhoai-model-registries` (template `lib/manifests/model-registry/registry-project-access-rolebinding.yaml.tmpl`), binding Group `system:serviceaccounts:<project>` to the operator Role `registry-user-<registry>`.
- **Notebook env:** `notebook-env` gets `MODEL_REGISTRY_URL`, `MODEL_REGISTRY_NAME`, `MODEL_REGISTRY_NS`, `MODEL_REGISTRY_CA`. When no registry exists these keys are removed and cell 26 skips.
- **No pip or egress:** the cell uses the REST API with the ServiceAccount token as Bearer (the `model_registry` SDK is not in the workbench image). It prints hints on 401/403 (RoleBinding) and SSL errors (CA).
- **Dashboard alternative:** Settings > AI registry settings > Manage permissions > Projects, add the project. The default `<registry>-users` group is deprecated since RHOAI 3.4.
- **Cleanup:** `./deploy.sh --delete` removes the RoleBinding by label `rhoai-toolkit/registry-access-for=<ns>`.
- **Verify:** `.claude/skills/toolkit-ops/checks/check-notebooks.sh --demo financial-loan-demo` (`registry-auth`: 200 PASS, 401/403 FAIL missing RoleBinding, SSL FAIL CA, plain http WARN legacy).

Non-interactive runs: `deploy.sh` no longer exits 1 when stdin is not a terminal and the Kaggle dataset is missing; EOF at the Kaggle token prompt is treated as "skip" (the notebook then uses synthetic data).

## Architecture

```
User → Web App (Flask) ──→ scikit-learn InferenceService (CPU, v2 protocol)
                        └─→ Qwen3-4B via MaaS gateway (GPU, OpenAI protocol)
```

The LLM is shared across all demos via the MaaS inference gateway. No dedicated GPU needed for this demo alone.

## Model Endpoints

| Model | Protocol | GPU | Purpose |
|-------|----------|-----|---------|
| scikit-learn classifier | KServe v2 inference | No | Loan approval prediction |
| Qwen3-4B (or fine-tuned) | OpenAI-compatible | Yes (shared) | Explain prediction results |

## Notebooks

Vendored in `notebooks/` with auto-configured environment (no hardcoded cluster URLs):

1. `notebooks/predictive-model-development.ipynb` -- train the scikit-learn classifier
2. `notebooks/llm-model-fine-tuning.ipynb` -- fine-tune Qwen3 on custom loan data (optional, improves explanations)

The deploy script creates a `demo-config-env` ConfigMap with cluster-specific values.
Mount it as `.env` in your workbench, or the notebooks auto-detect defaults.

Original notebooks: [cbtham/micro-financial-loan](https://github.com/cbtham/micro-financial-loan) (see `notebooks/ATTRIBUTION.md`)

## Prerequisites

- RHOAI 3.4 with a model deployed (e.g. Qwen3-4B via MaaS)
- MinIO or S3-compatible storage for the trained classifier
