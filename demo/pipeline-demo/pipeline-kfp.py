"""
KFP SDK v2 Pipeline: Loan Approval Model Training
===================================================
End-to-end ML pipeline: data prep -> train -> evaluate -> register in Model Registry.

Usage:
    python pipeline-kfp.py              # Compile to YAML
    python pipeline-kfp.py --run        # Compile and submit to DSPA
"""

import os

from kfp import dsl, compiler
from kfp.dsl import Input, Output, Dataset, Model, Metrics


@dsl.component(
    base_image="registry.redhat.io/ubi9/python-311:latest",
    packages_to_install=["pandas", "scikit-learn"],
)
def data_prep(
    raw_data_path: str,
    cleaned_data: Output[Dataset],
):
    """Load and clean the loan dataset."""
    import pandas as pd

    df = pd.read_csv(raw_data_path)

    df = df.dropna()
    df = df.drop_duplicates()

    numeric_cols = ["age", "income", "loan_amount", "interest_rate",
                    "credit_score", "dti_ratio", "employment_length",
                    "num_credit_lines", "delinquencies"]
    for col in numeric_cols:
        if col in df.columns:
            mean_val = df[col].mean()
            std_val = df[col].std()
            if std_val > 0:
                df[col] = (df[col] - mean_val) / std_val

    cat_cols = ["home_ownership", "loan_purpose"]
    df = pd.get_dummies(df, columns=cat_cols, drop_first=True)

    df.to_csv(cleaned_data.path, index=False)
    print(f"Cleaned data: {len(df)} rows, {len(df.columns)} columns")


@dsl.component(
    base_image="registry.redhat.io/ubi9/python-311:latest",
    packages_to_install=["pandas", "scikit-learn", "joblib"],
)
def train_model(
    cleaned_data: Input[Dataset],
    trained_model: Output[Model],
    test_data: Output[Dataset],
):
    """Train a RandomForest classifier on loan data."""
    import pandas as pd
    from sklearn.model_selection import train_test_split
    from sklearn.ensemble import RandomForestClassifier
    import joblib

    df = pd.read_csv(cleaned_data.path)

    target = "approved"
    X = df.drop(columns=[target, "loan_id"], errors="ignore")
    y = df[target]

    X_train, X_test, y_train, y_test = train_test_split(
        X, y, test_size=0.2, random_state=42, stratify=y
    )

    clf = RandomForestClassifier(
        n_estimators=100, max_depth=10, random_state=42
    )
    clf.fit(X_train, y_train)

    joblib.dump(clf, trained_model.path)
    print(f"Model trained on {len(X_train)} samples")

    test_df = X_test.copy()
    test_df[target] = y_test
    test_df.to_csv(test_data.path, index=False)


@dsl.component(
    base_image="registry.redhat.io/ubi9/python-311:latest",
    packages_to_install=["pandas", "scikit-learn", "joblib"],
)
def evaluate_model(
    trained_model: Input[Model],
    test_data: Input[Dataset],
    metrics: Output[Metrics],
):
    """Evaluate the trained model and log metrics."""
    import pandas as pd
    from sklearn.metrics import accuracy_score, precision_score, recall_score, f1_score
    import joblib

    clf = joblib.load(trained_model.path)
    test_df = pd.read_csv(test_data.path)

    target = "approved"
    X_test = test_df.drop(columns=[target])
    y_test = test_df[target]

    y_pred = clf.predict(X_test)

    accuracy = accuracy_score(y_test, y_pred)
    precision = precision_score(y_test, y_pred, zero_division=0)
    recall = recall_score(y_test, y_pred, zero_division=0)
    f1 = f1_score(y_test, y_pred, zero_division=0)

    metrics.log_metric("accuracy", accuracy)
    metrics.log_metric("precision", precision)
    metrics.log_metric("recall", recall)
    metrics.log_metric("f1_score", f1)

    print(f"Accuracy:  {accuracy:.4f}")
    print(f"Precision: {precision:.4f}")
    print(f"Recall:    {recall:.4f}")
    print(f"F1 Score:  {f1:.4f}")


@dsl.component(
    base_image="registry.redhat.io/ubi9/python-311:latest",
    packages_to_install=["boto3", "joblib", "requests"],
)
def register_model(
    trained_model: Input[Model],
    model_name: str,
    model_version: str,
    s3_bucket: str,
    s3_endpoint: str,
    registry_url: str,
):
    """Upload model to S3 and register in Model Registry."""
    import joblib
    import boto3
    import requests
    import os

    s3_key = f"models/{model_name}/{model_version}/model.joblib"
    s3_client = boto3.client(
        "s3",
        endpoint_url=s3_endpoint,
        aws_access_key_id=os.environ.get("AWS_ACCESS_KEY_ID", "admin"),
        aws_secret_access_key=os.environ.get("AWS_SECRET_ACCESS_KEY", "admin123"),
        verify=False,
    )

    try:
        s3_client.head_bucket(Bucket=s3_bucket)
    except Exception:
        s3_client.create_bucket(Bucket=s3_bucket)

    s3_client.upload_file(trained_model.path, s3_bucket, s3_key)
    s3_uri = f"s3://{s3_bucket}/{s3_key}"
    print(f"Model uploaded to {s3_uri}")

    registry_url = (registry_url or "").rstrip("/")
    if not registry_url:
        print(
            "Model Registry registration skipped: registry_url is empty. "
            "Pass registry_url=<Route URL printed by demo/pipeline-demo/deploy.sh> "
            "when starting the run."
        )
        return

    import tempfile
    import certifi

    sa_dir = "/var/run/secrets/kubernetes.io/serviceaccount"
    headers = {"Content-Type": "application/json"}
    verify = True
    if registry_url.startswith("https://"):
        # RHOAI 3.5: kube-rbac-proxy requires the pipeline ServiceAccount token
        with open(f"{sa_dir}/token") as f:
            headers["Authorization"] = "Bearer " + f.read().strip()
        # Merge every CA bundle that exists in this pod (Route: cluster trusted CA,
        # in-cluster .svc URL: service CA) into one file for requests.
        ca_candidates = [
            os.environ.get("MODEL_REGISTRY_CA", ""),
            "/etc/pki/tls/custom-certs/ca-bundle.crt",
            f"{sa_dir}/ca.crt",
            f"{sa_dir}/service-ca.crt",
            "/etc/pki/tls/certs/ca-bundle.crt",
            certifi.where(),
        ]
        merged = tempfile.NamedTemporaryFile(
            mode="w", suffix=".pem", delete=False
        )
        for ca in ca_candidates:
            if ca and os.path.exists(ca):
                with open(ca) as f:
                    merged.write(f.read() + "\n")
        merged.close()
        verify = merged.name if os.path.getsize(merged.name) > 0 else True
    else:
        import urllib3

        urllib3.disable_warnings()  # legacy plain-HTTP registry, no auth

    base = f"{registry_url}/api/model_registry/v1alpha3"

    def call(method, url, **kw):
        resp = requests.request(
            method, url, headers=headers, verify=verify, timeout=30, **kw
        )
        resp.raise_for_status()
        return resp

    try:
        # 1. Get or create the RegisteredModel
        resp = call("GET", f"{base}/registered_models")
        existing = [m for m in resp.json().get("items", []) if m.get("name") == model_name]
        if existing:
            model_id = existing[0]["id"]
            print(f"RegisteredModel '{model_name}' already exists (id={model_id})")
        else:
            resp = call(
                "POST",
                f"{base}/registered_models",
                json={"name": model_name, "description": "Loan approval classifier"},
            )
            model_id = resp.json()["id"]
            print(f"Created RegisteredModel '{model_name}' (id={model_id})")

        # 2. Skip if this version is already registered (re-runs are idempotent)
        resp = call("GET", f"{base}/registered_models/{model_id}/versions")
        if any(v.get("name") == model_version for v in resp.json().get("items", [])):
            print(f"ModelVersion '{model_version}' already registered; nothing to do")
            return

        resp = call(
            "POST",
            f"{base}/model_versions",
            json={
                "name": model_version,
                "registeredModelId": model_id,
                "customProperties": {
                    "s3_uri": {"metadataType": "MetadataStringValue", "string_value": s3_uri},
                    "framework": {"metadataType": "MetadataStringValue", "string_value": "sklearn"},
                },
            },
        )
        version_id = resp.json()["id"]
        print(f"Created ModelVersion '{model_version}' (id={version_id})")

        # 3. ModelArtifact pointing at the S3 location
        resp = call(
            "POST",
            f"{base}/model_versions/{version_id}/artifacts",
            json={
                "name": f"{model_name}-{model_version}",
                "uri": s3_uri,
                "modelFormatName": "sklearn",
                "modelFormatVersion": "1.0",
                "artifactType": "model-artifact",
            },
        )
        print(f"Registered in Model Registry: {model_name} v{model_version} ({s3_uri})")
    except requests.exceptions.HTTPError as e:
        code = e.response.status_code if e.response is not None else None
        if code in (401, 403):
            raise RuntimeError(
                f"Model Registry denied access (HTTP {code}). Grant this project's "
                "ServiceAccounts access: re-run demo/pipeline-demo/deploy.sh, or in the "
                "dashboard use Settings > AI registry settings > Manage permissions > Projects."
            ) from e
        raise


@dsl.pipeline(
    name="loan-approval-training",
    description="Train and register a loan approval ML model",
)
def loan_pipeline(
    raw_data_path: str = "https://raw.githubusercontent.com/gymnatics/RHOAI-Toolkit/main/demo/pipeline-demo/data/sample-loans.csv",
    model_name: str = "loan-approval-kfp",
    model_version: str = "v1",
    s3_bucket: str = "models",
    s3_endpoint: str = "http://seaweedfs-s3.pipeline-demo.svc:8333",
    registry_url: str = os.environ.get("MODEL_REGISTRY_URL", os.environ.get("REGISTRY_URL", "")),
):
    prep_task = data_prep(raw_data_path=raw_data_path)

    train_task = train_model(cleaned_data=prep_task.outputs["cleaned_data"])

    evaluate_model(
        trained_model=train_task.outputs["trained_model"],
        test_data=train_task.outputs["test_data"],
    )

    register_model(
        trained_model=train_task.outputs["trained_model"],
        model_name=model_name,
        model_version=model_version,
        s3_bucket=s3_bucket,
        s3_endpoint=s3_endpoint,
        registry_url=registry_url,
    )


if __name__ == "__main__":
    import sys

    output_file = "loan-pipeline.yaml"
    compiler.Compiler().compile(loan_pipeline, output_file)
    print(f"Pipeline compiled to {output_file}")

    if "--run" in sys.argv:
        print("To submit: use the RHOAI dashboard or kfp.Client().create_run_from_pipeline_package()")
