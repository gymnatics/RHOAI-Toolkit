# AI Pipeline Demo

End-to-end ML pipeline showing data cleaning, training, evaluation, and model registration.

## Deploy

```bash
./deploy.sh                     # Deploy to 'pipeline-demo' namespace
./deploy.sh -n my-namespace     # Custom namespace
./deploy.sh --no-run            # Upload the pipeline, do not start a run
./deploy.sh --no-pipeline       # Skip the upload and the run
./deploy.sh --delete            # Remove
```

## Automatic Pipeline Upload and Run

`deploy.sh` waits for the DSPA (Ready and `/apis/v2beta1/healthz`), then uses the DSPA REST API with your `oc whoami -t` token to:

1. Upload `loan-pipeline.yaml` as pipeline `loan-approval-training`.
2. Create run `loan-approval-run-1`.

Both steps are idempotent: an existing pipeline or run is skipped. The helpers are in `lib/functions/pipeline-server.sh` (`wait_for_dspa_ready`, `dspa_api_url`, `dspa_find_pipeline`, `dspa_upload_pipeline`, `dspa_latest_version_id`, `dspa_ensure_run`).

Run parameters: `raw_data_path` (GitHub raw `sample-loans.csv`; override with `PIPELINE_RAW_DATA_URL`), `model_name=loan-approval-kfp`, `model_version=v1`, `s3_bucket=models`, `s3_endpoint` (in-cluster S3), `registry_url` (the resolved Model Registry Route).

- **Opt-outs:** `--no-run` or `PIPELINE_DEMO_RUN=false` (upload only); `--no-pipeline` or `PIPELINE_DEMO_UPLOAD=false` (skip both).
- **Egress:** step pods need internet access (PyPI, GitHub raw).
- **S3 credentials:** the run is skipped when the S3 credentials are not the demo defaults, because the register step uses the default credentials (known follow-up).
- **No token:** with a certificate kubeconfig there is no token, so the upload and run are skipped with a warning. Upload `loan-pipeline.yaml` in the dashboard instead.
- **Status:** Dashboard > Develop and train > Pipelines > Runs > `loan-approval-run-1`, or check the step pods: `oc get pods -n pipeline-demo`.
- **Verified:** live on RHOAI 3.5.4: upload worked and `loan-approval-run-1` SUCCEEDED end to end, including Model Registry registration (`loan-approval-kfp` v1).

## Pipelines

### KFP SDK Pipeline (`pipeline-kfp.py`)

A Kubeflow Pipelines v2 pipeline with 5 components:

1. **data_prep** -- load and normalize loan dataset
2. **train_model** -- train RandomForest classifier
3. **evaluate_model** -- compute accuracy, precision, recall, F1
4. **register_model** -- upload to S3 and register in Model Registry

Compile: `python pipeline-kfp.py` (needs `kfp`; `deploy.sh` also compiles it when `kfp` is importable locally, which overwrites the tracked `loan-pipeline.yaml`).
Upload the generated `loan-pipeline.yaml` to RHOAI Dashboard > Pipelines. The committed YAML has `registry_url` empty; set the `registry_url` run parameter to the Route URL `deploy.sh` prints (see Model Registry below). Compiling inside the workbench bakes in `MODEL_REGISTRY_URL` from `notebook-env`.

### Elyra Notebook Pipeline (`pipeline-elyra/`)

Visual notebook pipeline for JupyterLab:

1. `01-data-prep.ipynb` -- data loading and cleaning
2. `02-train.ipynb` -- model training
3. `03-evaluate.ipynb` -- evaluation metrics
4. `04-register.ipynb` -- S3 upload + Model Registry

#### Elyra Runtime Setup (one-time, inside workbench)

Before submitting an Elyra pipeline, configure a Kubeflow Pipelines runtime:

1. Open the **Runtime Configuration** panel (wrench icon in left sidebar)
2. Click **+** and select **Kubeflow Pipelines**
3. Fill in:

| Field | Value |
|-------|-------|
| **Display Name** | `pipeline-demo` |
| **Kubeflow Pipelines API Endpoint** | `https://ds-pipeline-pipelines-definition.<namespace>.svc:8443` |
| **Authentication Type** | `KUBERNETES_SERVICE_ACCOUNT_TOKEN` |
| **Cloud Object Storage Endpoint** | `http://minio.<namespace>.svc:9000` |
| **Cloud Object Storage Bucket Name** | `pipelines` |
| **Cloud Object Storage Authentication Type** | `USER_CREDENTIALS` |
| **Cloud Object Storage Username** | *(from `pipelines-s3-credentials` secret, key `AWS_ACCESS_KEY_ID`)* |
| **Cloud Object Storage Password** | *(from `pipelines-s3-credentials` secret, key `AWS_SECRET_ACCESS_KEY`)* |

Replace `<namespace>` with your project name (default: `pipeline-demo`).

To retrieve the S3 credentials, run in the workbench terminal:

```bash
oc extract secret/pipelines-s3-credentials --to=-
```

4. Click **Save**
5. Open a `.pipeline` file and submit -- the runtime should now appear in the dropdown.

> **Note:** The deploy script grants workbench service accounts the `edit` role so Elyra can upload and run pipelines.

## Model Registry (optional)

If a Model Registry exists, `deploy.sh` wires it into the workbench and the pipeline so the register step can create the model, a version and an artifact. Offline-verified only; not yet verified live on a cluster.

- **Detection:** `resolve_model_registry_endpoint` (`lib/functions/model-registry.sh`) reads the Service port names: `https-api` (RHOAI 3.5, 8443, kube-rbac-proxy) or legacy `http-api`. For https it uses the operator's HTTPS Route, because the operator NetworkPolicy `<registry>-https-route` blocks project namespaces from the Service.
- **Access:** `grant_model_registry_access` creates RoleBinding `<registry>-<project>-sa-access` in `rhoai-model-registries` (label `rhoai-toolkit/registry-access-for=<project>`), binding Group `system:serviceaccounts:<project>` to Role `registry-user-<registry>`. This covers the workbench and the `pipeline-runner-<dspa>` ServiceAccount used by KFP steps. Dashboard alternative: Settings > AI registry settings > Manage permissions > Projects.
- **Notebook env:** `notebook-env` gets `MODEL_REGISTRY_URL`, `MODEL_REGISTRY_NAME`, `MODEL_REGISTRY_NS`, `MODEL_REGISTRY_CA`, plus `REGISTRY_URL` (alias for older notebooks). With no registry these keys are removed.
- **KFP:** `register_model` sends the ServiceAccount token as Bearer, trusts a merged CA bundle and fails on 401/403 with a hint. `deploy.sh` compiles with the registry variables unset so `loan-pipeline.yaml` stays cluster-neutral, and prints `KFP run parameter: registry_url=<Route URL>` in the next steps. Set that parameter when you upload via the dashboard; if `registry_url` is empty the step skips registration.
- **Compile in the workbench:** `python pipeline-kfp.py` uses `MODEL_REGISTRY_URL` from `notebook-env` as the `registry_url` default.
- **Elyra:** `04-register.ipynb` reads `MODEL_REGISTRY_URL` (falls back to `REGISTRY_URL`) and skips if unset. Elyra pipeline nodes do not get `notebook-env`, so add `MODEL_REGISTRY_URL` to the 04-register node's environment variables.
- **Cleanup:** `./deploy.sh --delete` removes the RoleBinding.
- **Known gap:** the KFP register step still uses the default S3 credentials `admin/admin123`; nothing injects real ones into step pods.

## Data Flow (Elyra Pipeline)

Each Elyra notebook step runs in an isolated container. Data is passed between steps via MinIO (S3):

```
MinIO (data bucket)         ← input
└── sample-loans.csv

MinIO (pipelines bucket)    ← intermediate artifacts
├── pipeline-artifacts/cleaned-data.csv  ← step 1 output
├── pipeline-artifacts/model.joblib      ← step 2 output
├── pipeline-artifacts/test-data.csv     ← step 2 output
└── pipeline-artifacts/metrics.json      ← step 3 output

MinIO (models bucket)       ← final model for serving
└── models/loan-approval-classifier/v1/model.joblib  ← step 4 output
```

> **Future:** Adding RWX (ReadWriteMany) shared storage would allow notebooks to use local file paths instead of S3, simplifying the pipeline notebooks.

## Sample Data

`data/sample-loans.csv` -- 20 sample loan applications with features like income, credit score, DTI ratio.

Upload to the `data` bucket in MinIO before running the Elyra pipeline:
```bash
# From the workbench terminal
pip install boto3
python -c "
import boto3
s3 = boto3.client('s3', endpoint_url='http://minio:9000',
                  aws_access_key_id='minio', aws_secret_access_key='minio123', verify=False)
try: s3.head_bucket(Bucket='data')
except: s3.create_bucket(Bucket='data')
s3.upload_file('data/sample-loans.csv', 'data', 'sample-loans.csv')
print('Uploaded to s3://data/sample-loans.csv')
"
```
