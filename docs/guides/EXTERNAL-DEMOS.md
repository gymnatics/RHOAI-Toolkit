# External Demos

New demos live in their own public repositories instead of `demo/*`. The toolkit does not vendor them. `scripts/deploy-external-demo.sh` clones the demo into a temporary directory at a pinned tag and commit, validates its `demo.yaml`, checks the RHOAI version and prerequisites, runs the demo's own entrypoint, records a registration ConfigMap in the cluster, and deletes the temporary clone.

The 26 demos under `demo/*` are unchanged. They can be migrated one at a time (see [Migrating an in-repo demo](#migrating-an-in-repo-demo)).

Code: `lib/external-demos.conf` (registry), `lib/functions/external-demos.sh` (`ext_demo_*` functions), `scripts/deploy-external-demo.sh` (CLI), `lib/manifests/demo/external-demo-registration.yaml` (ConfigMap template). Offline test: `tests/test-external-demos.sh`.

Requirements on the workstation: `git`, `jq`, `envsubst`, mikefarah `yq` v4, and (unless `--dry-run`) an `oc` login.

## Registry

`lib/external-demos.conf` has one row per demo:

```
NAME|REPO_URL|TAG|COMMIT_SHA|DESC
my-demo|https://github.com/example-org/my-demo.git|v0.1.0|<40-hex-sha>|One-line description
```

| Field | Rule |
|---|---|
| `NAME` | Unique. Matches `^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$`. Must equal `name` in the demo's `demo.yaml`. Must not appear in `lib/external-repos.conf` (the legacy registry, which is untouched). |
| `REPO_URL` | Required. Any URL `git` can fetch. |
| `TAG` | Required. Every demo is pinned to a release tag. |
| `COMMIT_SHA` | Required. 40 lowercase hex characters: the commit the tag must resolve to. |
| `DESC` | Short free text. Everything after the fourth `|`. Keep credential wording out of it (the pre-commit hook flags it). |

The file ships with zero data rows. A bump is a reviewed PR that changes `TAG` and `COMMIT_SHA` together. Lines starting with `#` and blank lines are ignored.

A row with a bad name, an empty URL or tag, a non-40-hex SHA, or a duplicate `NAME` makes the script fail before any network call.

### Registered demos

| Name | Tag | Commit | RHOAI | Description |
|---|---|---|---|---|
| openshell-sandbox | v0.1.0 | a9fd51a | RHOAI 3.6 | OpenShell sandbox contains a prompt-injected coding agent |

## CLI usage

```bash
./scripts/deploy-external-demo.sh --list
./scripts/deploy-external-demo.sh my-demo --rhoai-version 3.6 -n my-ns
./scripts/deploy-external-demo.sh my-demo --verify
./scripts/deploy-external-demo.sh my-demo --cleanup
./scripts/deploy-external-demo.sh my-demo --dry-run > registration.yaml
./scripts/deploy-external-demo.sh my-demo -- --some-demo-flag
```

The same script is reachable through the toolkit CLI:

```bash
./rhoai-toolkit.sh deploy demo external --list
./rhoai-toolkit.sh deploy demo external my-demo [options]
./rhoai-toolkit.sh deploy demo my-demo [options]      # registry fallback
```

`route_demo_command` in `lib/menus/commands.sh` handles `external` explicitly. For any other name it matches the in-repo demo names first; if none matches and the name is in `lib/external-demos.conf`, it runs `deploy-external-demo.sh <name>`. In-repo demos keep precedence. There is no interactive menu entry.

### Actions

Default action is deploy.

| Flag | Effect |
|---|---|
| `--verify` | Runs the demo's `entrypoints.verify`. Writes no registration. |
| `--cleanup` | Runs the demo's `entrypoints.cleanup`, then deletes the registration ConfigMap (`oc delete configmap external-demo-<name> -n <ns> --ignore-not-found`). Uses the commit recorded at deploy time (see [Pinning](#pinning)). |
| `--list` | Prints name, tag, first 8 characters of the SHA, and description for each registered demo. No network, no cluster. |

### Options

| Flag | Effect |
|---|---|
| `-n`, `--namespace <ns>` | Namespace. Default: the first entry of `namespaces` in `demo.yaml`. Fails if neither is set. |
| `--rhoai-version <X.Y>` | Skips cluster version detection. Must match `^[0-9]+\.[0-9]+$`. Required when not logged in. |
| `--dry-run` | No cluster access. See [Dry run](#dry-run). |
| `--skip-prereqs` | Skips the DSC, operator and required-input checks. |
| `--ref <ref> --allow-unpinned` | Deploys a branch or commit instead of the pinned tag. Development only. Each flag alone is refused. |
| `--keep-tmp` | Keeps the temporary clone and prints its path. |
| `-h`, `--help` | Prints the help block (`#|` lines at the top of the script). |
| `-- <args>` | Everything after `--` is appended to the entrypoint's argument list. |

Unknown options exit 1. A second positional argument exits 1.

### Run order

1. Parse flags. `--ref` without `--allow-unpinned` is refused before any git call.
2. Look up the registry row (fails on a bad row).
3. Unless `--dry-run`: `oc whoami` must succeed ("Not logged in to OpenShift").
4. Fetch the demo into `${TMPDIR:-/tmp}/rhoai-demo.XXXXXX/repo`.
5. Validate `demo.yaml`.
6. For `--cleanup`: switch to the recorded commit if it differs from the registry pin.
7. RHOAI version gate.
8. Prerequisite checks (deploy action only).
9. Run the entrypoint. A non-zero exit code is propagated and nothing is registered.
10. Deploy: apply the registration ConfigMap. Cleanup: delete it.

The temporary directory is removed on exit (including failure, INT and TERM) unless `--keep-tmp` is set.

## Pinning

- The tag is fetched first: `git fetch --depth 1 origin refs/tags/<TAG>:refs/tags/<TAG>`. A missing tag or unreachable repo is an error.
- `<TAG>^{commit}` must equal the registry `COMMIT_SHA`. Otherwise the script stops with `SHA mismatch for tag '<TAG>': registry pins <sha>, tag resolves to <sha>`. Annotated and lightweight tags both work, because the commit is resolved.
- On success the clone is checked out detached at that SHA.
- Git runs with `GIT_TERMINAL_PROMPT=0`, so a private or missing repo fails instead of prompting.
- `--ref X --allow-unpinned` fetches `X` (branch, tag or commit) and checks out `FETCH_HEAD`. The script prints `UNPINNED: fetching ref ...` and the registration records `pinned: "false"`. The registry row is still required (for the URL) but its TAG and SHA are not used.
- `--cleanup` reads the registration ConfigMap `external-demo-<name>` in the target namespace. If the recorded SHA differs from the registry SHA (and `--ref` was not given), it first tries the recorded tag (which must still resolve to the recorded SHA), then fetches the recorded commit by SHA, and runs that version's cleanup entrypoint. If there is no ConfigMap, it warns and cleans up with the registry pin.

## Demo repo contract

### Layout

```
demo.yaml            # metadata + entrypoints (schemaVersion: 1)
deploy.sh            # standalone: deploy | verify | cleanup | status | render  [-n NS] [--dry-run]
Architecture.md      # committed: components, data flow, namespaces, "Imperative steps" list
README.md  COMPATIBILITY.md  LICENSE (Apache-2.0)  .gitignore
PRD.md  Decisions.md # LOCAL ONLY (gitignored)
manifests/base/  manifests/overlays/<default|...>/   # kustomize only
scripts/             # imperative helpers called by deploy.sh
app/ (+Containerfile)  notebooks/  toolkit-ops/{demo,notebook}-specs.conf
tests/{offline,live}/  recording/{storyboard.yaml,scenario.spec.ts,*.tape}  .github/workflows/ci.yml
```

The toolkit itself only needs `demo.yaml`, the files `demo.yaml` names as entrypoints, and optionally `toolkit-ops/demo-specs.conf` and `toolkit-ops/notebook-specs.conf`. The rest is the convention the template and shared kit enforce.

The toolkit calls `deploy`, `verify` and `cleanup` through `demo.yaml` `entrypoints`. `status` and `render` are part of the demo's own interface (CI and a future Argo Application use `render`); the toolkit does not call them.

### `deploy.sh` rules (ArgoCD-ready)

- `deploy`: preflight, then imperative pre-steps (`scripts/`), then `oc apply -k manifests/overlays/${DEMO_OVERLAY:-default}`, then `oc rollout status` / `oc wait`, then post-steps.
- `render`: `kustomize build manifests/overlays/${DEMO_OVERLAY:-default}`. This is what an Argo Application would apply. CI runs it.
- `verify`: writes TSV rows `area<TAB>id<TAB>STATUS<TAB>msg<TAB>hint` to `$TOOLKIT_OPS_RESULTS` or stdout. Exit 1 on any FAIL.
- `cleanup`: idempotent. `oc delete -k ... --ignore-not-found` plus the undo of any imperative step.
- Manifests: no `envsubst`. Use overlays, replacements and `configMapGenerator`. No Secrets in git.
- Namespace override (`-n`): a generated overlay or `kustomize edit set namespace` on a temporary copy. Never `sed`.
- Every imperative step is listed in `Architecture.md` (each is a future Argo hook or Job).
- Inputs are optional, with standalone defaults: `DEMO_NAMESPACE`, `DEMO_DRY_RUN`, `RHOAI_VERSION`, `DEMO_REF`, `DEMO_SHA` (default `git rev-parse HEAD`), `TOOLKIT_DIR` (never required).
- No state in the checkout, no background processes (the temporary clone is deleted when the toolkit exits, so port-forwards would die), no sourcing of toolkit libraries, bash 3.2 compatible on macOS and Linux.

### `demo.yaml`

```yaml
schemaVersion: 1
name: openshell-sandbox            # ^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$, must equal the registry NAME
version: 0.1.0
description: OpenShell sandbox blocks the OpenClaw jailbreak
rhoai: {min: "3.6", max_tested: "3.6", tested: ["3.6"]}
features: [{name: openshell, tier: TP}]
prereqs:
  dsc_components: [dashboard]
  operators: []
  model: {tool_calling: true, min_ctx: 32768}
gpu: {count: 0}
namespaces: [openshell-demo]
secrets_required: [{name: maas-demo-token, env: MAAS_TOKEN}]
entrypoints:
  deploy:  [deploy.sh, deploy]
  verify:  [deploy.sh, verify]
  cleanup: [deploy.sh, cleanup]
notebooks: {workbench_image: s2i-generic-data-science-notebook, repo_dir: openshell-sandbox}
```

Quote every RHOAI version. Unquoted YAML parses `3.10` as the float `3.1`, so `3.10` would be read as `3.1`. The toolkit rejects unquoted values (`rhoai.min must be a quoted string like "3.6"`).

`entrypoints.<name>` is an argv array: element 0 is a script path relative to the repo root, the rest are fixed arguments. The toolkit runs `bash <script> <args...> <args after -->` with the clone as the working directory. There is no `eval` and no hard-coded path.

### Environment passed to the entrypoint

| Variable | Value |
|---|---|
| `DEMO_NAMESPACE` | `-n` value, or `namespaces[0]` |
| `RHOAI_VERSION` | Detected cluster version, or `<X.Y>.0` from `--rhoai-version` |
| `RHOAI_MM` | RHOAI `major.minor` used for the gate |
| `DEMO_REF` | The registry tag, or the `--ref` value |
| `DEMO_SHA` | The commit that was checked out |
| `DEMO_REPO_URL` | Registry repository URL |
| `DEMO_DRY_RUN` | `true` with `--dry-run`, otherwise `false` |
| `TOOLKIT_DIR` | Toolkit checkout root (a demo must work without it) |

### `.gitignore`

```
# Local-only planning docs (never commit; back up outside the repo)
/PRD.md
/Decisions.md
/prd.md
/decisions.md
# Recording output: videos live locally + Google Drive only
/recording/out/
/recording/.auth/
*.mp4
*.webm
*.mov
# Test output
/test-results/
/playwright-report/
/tests/out/
node_modules/
.ipynb_checkpoints/
.DS_Store
```

The lowercase duplicates are there because Linux CI is case-sensitive. CI asserts `git ls-files PRD.md Decisions.md prd.md decisions.md` is empty.

## Validation rules the toolkit enforces

`ext_demo_load_manifest` converts `demo.yaml` to JSON with `yq -o=json` and checks:

| Rule | Error text starts with |
|---|---|
| File exists and is valid YAML | `demo.yaml not found in the demo repository` / `demo.yaml is not valid YAML` |
| `schemaVersion` is `1` | `demo.yaml: schemaVersion must be 1` |
| `name` is a string matching the name regex | `demo.yaml: name missing or invalid` |
| `name` equals the registry `NAME` | `demo.yaml: name '<x>' does not match registry name '<y>'` |
| `version` is a semver string (`1.2.3`, optional `-pre` / `+build`) | `demo.yaml: version must be a semver string` |
| `rhoai.min` is a quoted `X.Y` string | `demo.yaml: rhoai.min must be a quoted string like "3.6" ...` |
| `rhoai.max_tested` (if present) is a quoted `X.Y` string | `demo.yaml: rhoai.max_tested must be a quoted X.Y string` |
| `rhoai.tested` (if present) is a list of quoted `X.Y` strings | `demo.yaml: rhoai.tested must be a list of quoted X.Y strings` |
| `entrypoints.deploy` is a non-empty array of strings | `demo.yaml: entrypoints.deploy must be a non-empty array of strings` |
| `entrypoints.deploy[0]`, and `verify[0]` / `cleanup[0]` when present, is a relative path with no `..` component and an existing file | `demo.yaml: entrypoints.<name>[0] '<path>' must be a relative path (no '..') to an existing file` |

Other keys are tolerated and ignored by the toolkit unless listed below. `entrypoints.verify` and `entrypoints.cleanup` are optional in the schema, but `--verify` / `--cleanup` fail with `demo.yaml has no entrypoints.<name>` if the demo omits them. The path check is repeated just before the entrypoint runs.

The shared kit's JSON Schema is a superset of these rules.

### RHOAI version gate

| Condition | Result |
|---|---|
| Cluster (or `--rhoai-version`) older than `rhoai.min` | FAIL: `This demo requires RHOAI >= <min> (cluster/flag is <X.Y>)` |
| `rhoai.tested` is set and the version is not in it | WARN: `RHOAI <X.Y> is not in rhoai.tested (...); continuing` |
| No `tested`, `max_tested` set, version newer | WARN: `... is newer than rhoai.max_tested ...; continuing` |
| Version unknown (not logged in, no flag) | FAIL naming `--rhoai-version X.Y` |

## Prerequisite checks

Run for the deploy action only, unless `--dry-run` (declared prerequisites are printed, not checked) or `--skip-prereqs`.

| Source in `demo.yaml` | Check | Result if not met |
|---|---|---|
| `prereqs.dsc_components` | Component `managementState` is `Managed`. The names `dashboard`, `modelregistry`, `feast`, `maas`, `trustyai`, `llamastack`, `trainingoperator` go through `dsc_component_state` (v2/v3 DSC paths). Any other name reads `.spec.components[<name>].managementState` from `default-dsc`. | FAIL |
| `prereqs.operators` | A ClusterServiceVersion whose name starts with the given prefix exists | FAIL |
| `gpu.count` | Sum of allocatable `nvidia.com/gpu` over all nodes is at least the count | WARN |
| `secrets_required[]` (`name`, `env`) | The environment variable `env` is non-empty, or Secret `name` exists in the target namespace | FAIL |

Any FAIL stops the run with `Prerequisites not met (override with --skip-prereqs)`. `prereqs.model`, `features`, `description` and `notebooks` are documentation for people and other tools; the toolkit does not check them.

## Dry run

`--dry-run` runs without any `oc` call:

- No login check. No prerequisite checks (they are listed instead).
- The version gate does not query the cluster. Without `--rhoai-version` it gates against `rhoai.min` and prints a WARN.
- The temporary clone and validation still happen, so git access to the demo repo is needed.
- The entrypoint still runs, with `DEMO_DRY_RUN=true`. A demo must treat that as render-only (no cluster writes).
- Everything the script prints goes to stderr. Stdout carries only the registration ConfigMap (deploy action), so `--dry-run > registration.yaml` produces clean YAML.
- Nothing is applied or deleted. With `--cleanup --dry-run` the cleanup entrypoint runs with `DEMO_DRY_RUN=true` and the ConfigMap is not deleted.

## Registration ConfigMap

Written with `oc apply -f -` after a successful deploy entrypoint, in the target namespace. The template is `lib/manifests/demo/external-demo-registration.yaml` (only `EXT_DEMO_NAME` and `EXT_DEMO_NAMESPACE` are substituted; the data keys are added with `yq`).

| Item | Value |
|---|---|
| Name | `external-demo-<name>` |
| Namespace | the target namespace (`-n` or `namespaces[0]`) |
| Labels | `app.kubernetes.io/managed-by: rhoai-toolkit`, `rhoai-toolkit.io/external-demo: <name>` |

| Data key | Content |
|---|---|
| `repo` | Registry repository URL |
| `tag` | Registry tag (or the `--ref` value when unpinned) |
| `sha` | Deployed commit |
| `pinned` | `"true"`, or `"false"` for `--ref --allow-unpinned` |
| `demoVersion` | `version` from `demo.yaml` |
| `rhoaiVersion` | RHOAI `X.Y` used for the gate |
| `deployedAt` | UTC timestamp, `%Y-%m-%dT%H:%M:%SZ` |
| `namespaces` | `demo.yaml` `namespaces`, comma-joined |
| `demo-specs.conf`, `notebook-specs.conf` | Copied verbatim from the demo repo's `toolkit-ops/` directory, each only if the file exists |

`--cleanup` deletes the ConfigMap after the cleanup entrypoint succeeds.

## toolkit-ops integration

The `toolkit-ops` skill (`.claude/skills/toolkit-ops/`) reads demo specs from three sources, so an external demo is checked without editing the toolkit:

1. `checks/demo-specs.conf` / `checks/notebook-specs.conf` (in-repo demos).
2. Every directory in `TOOLKIT_OPS_EXTRA_SPECS` (colon-separated) that contains `demo-specs.conf` or `notebook-specs.conf`.
3. Registration ConfigMaps labelled `rhoai-toolkit.io/external-demo`, data keys `demo-specs.conf` / `notebook-specs.conf` (read with `oc get configmap -A -l ...`; silent when there is no cluster).

Later sources win by demo name. If a demo name (first column) appears in a later source, all rows for that name are dropped from every earlier source. A migrated demo is therefore checked once, from its registration, even if the base rows are still present.

`check-notebooks.sh` additions:

- `notebook-specs.conf` has an optional 8th column `repo_dir`: the directory under `/opt/app-root/src` that holds the repo. Empty means `RHOAI-Toolkit`.
- For a row with a non-default `repo_dir` and a registration for that demo, check `wb:<wb>-repo-pin` compares `git -C <repo_dir> rev-parse HEAD` in the pod with the registration's `sha`. PASS: `Repo <dir> at pinned commit <sha12>`. FAIL: `pod at <sha12>, pinned <sha12>`.
- `--execute` runs `jupyter nbconvert --execute --allow-errors` and counts cells with error output (`ERRCELLS`). A non-zero count is a FAIL naming the executed notebook in the pod (`/tmp/toolkit-ops/<name>.out.ipynb`). If the count cannot be read, the result is a WARN.

A demo repo ships its rows in `toolkit-ops/demo-specs.conf` and `toolkit-ops/notebook-specs.conf` using the same formats as the toolkit's files (headers in `.claude/skills/toolkit-ops/checks/`). See `.claude/skills/toolkit-ops/SKILL.md` and `reference/demo-checks.md`.

Workbench demos pass the pinned commit to the clone helpers: `clone_repo_in_workbench` and `clone_if_missing` in `lib/functions/workbench.sh` take an optional 5th argument `REF` (`clone_repo_in_workbench NS WB URL DIR REF`). With a REF the repo is fetched shallow at that ref and checked out detached. An existing clone is never reset; with a 40-hex REF a HEAD mismatch is only warned about. `check_repo_freshness` skips detached checkouts.

## Migrating an in-repo demo

The registry NAME must not equal an in-repo demo unless the old entry point becomes a pointer. Rule: the same name is allowed only if `demo/<name>/deploy.sh` (or `demo/<name>-demo/deploy.sh`) is a thin script that `exec`s `scripts/deploy-external-demo.sh <name>`, translating its old flags (for example `--delete` to `--cleanup`). `tests/test-external-demos.sh` checks the rule.

Migration PR checklist:

1. Create the demo repo from the template, move the content, tag a release, note the tag's commit SHA.
2. Add the registry row (`NAME` equal to the demo's `name`).
3. Replace `demo/<name>[-demo]/deploy.sh` with the pointer; keep the old flags working by translating them.
4. Remove the demo's rows from `checks/demo-specs.conf` and `checks/notebook-specs.conf` (the registration now supplies them).
5. Run the offline tests.

## Shared kit and template

| Repo | Purpose |
|---|---|
| `github.com/gymnatics/rhoai-demo-kit` (v0.2.0) | `demo.yaml` JSON Schema; `rdk validate`, `rdk redact`, `rdk render`, `rdk login`, `rdk term`; Playwright recorder (`@gymnatics/rhoai-demo-kit/recorder`); a reusable CI workflow |
| `github.com/gymnatics/rhoai-demo-template` | Starting repo with the layout above |

Use the CI workflow from a demo repo:

```yaml
jobs:
  ci:
    uses: gymnatics/rhoai-demo-kit/.github/workflows/demo-ci.yml@v0.2.0
```

## ArgoCD

Not implemented. Demo repos are structured to be ArgoCD-ready (kustomize overlays, `deploy.sh render`, imperative steps listed in `Architecture.md`). ArgoCD support is planned once three or more external demos are stable.

## Testing

```bash
KUBECONFIG=/dev/null bash tests/test-external-demos.sh
```

The test builds throwaway git repos (file:// remotes with runtime SHAs) and a stub `oc`, so it needs no cluster. It requires `git`, `yq` v4, `jq` and `envsubst`. Related offline suites: `tests/test-lib-regressions.sh` (workbench clone helpers) and `.claude/skills/toolkit-ops/tests/run-tests.sh` (spec sources, repo pin, `ERRCELLS`).
