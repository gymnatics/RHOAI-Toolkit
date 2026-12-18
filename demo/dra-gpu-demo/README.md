# DRA GPU Demo

Dynamic Resource Allocation (DRA) for NVIDIA GPUs on OpenShift, using the GPU Operator 26.7 `GPUCluster` stack, with an optional KServe model that claims its GPU through a `ResourceClaim`.

> **Support tier**
> - DRA (`resource.k8s.io/v1`) is **GA on OpenShift 4.21** (no feature gate). Partitionable devices are Technology Preview.
> - `GPUCluster` is `nvidia.com/v1alpha1`, shipped in **GPU Operator 26.7** (channel `v26.7`). The DRA driver's full-GPU allocation is GA; its alpha features are off.
> - Consuming ResourceClaims from RHOAI 3.5 workloads (the InferenceService in `--with-model`) is **NOT a documented OpenShift AI procedure**. It worked in the upstream workshop; treat it as unsupported.
> - RHOAI 3.6 adds `HardwareProfile.spec.dra` and the Technology Preview dashboard flag `hardwareProfileDRA`. The toolkit does not use either yet; this demo still uses plain ResourceClaims.
> - Kueue DRA quota management is Technology Preview and needs Kueue 1.4 (the toolkit pins 1.3, see TRK-005). It is not part of this demo.
> - `DRAExtendedResource` is not available on OCP 4.21/4.22, so `nvidia.com/gpu` requests never work on the DRA node. Workloads must use ResourceClaims.

## Dedicated cluster only

`GPUCluster` and `ClusterPolicy` **cannot coexist** in GPU Operator 26.7.x. With both present the GPUCluster goes `notReady` (`PrerequisiteNotMet`) and the node-labelling controller errors for every node, which also breaks device-plugin nodes. `GPUCluster` has no nodeSelector (only `daemonsets.tolerations`), so node scoping cannot work around it. `deploy.sh` refuses to run if any ClusterPolicy exists and never modifies a ClusterPolicy or an existing Subscription.

If the cluster has other GPU nodes you do not want in the DRA stack, label them `nvidia.com/gpu.deploy.operands=false` (manual, not automated).

## Prerequisites

- OpenShift 4.21 or later (AWS), cluster-admin, `oc` logged in
- No ClusterPolicy on the cluster; the toolkit's default GPU setup creates one, so use a separate cluster
- NFD operator installed (labels the GPU PCI device)
- For `--with-model`: RHOAI 3.5+ with KServe and the `vllm-cuda-runtime-template` template

## Steps

```bash
# 1. Create the DRA node (label + taint rhoai-toolkit.io/gpu-stack=dra; no ClusterPolicy auto-create)
./scripts/create-gpu-machineset.sh --dra --instance-type g6.xlarge --apply --replicas 1

# 2. Install the GPU Operator on channel v26.7 (only if no Subscription exists)
./demo/dra-gpu-demo/deploy.sh --install-operator

# 3. Apply GPUCluster + NVIDIADriver and wait for ready
./demo/dra-gpu-demo/deploy.sh --setup-stack

# 4. Run the exercises
./demo/dra-gpu-demo/deploy.sh --exercises

# 5. Optional: Granite model on a claimed GPU
./demo/dra-gpu-demo/deploy.sh --with-model
```

If a GPU Operator Subscription already exists on another channel, `--install-operator` prints the exact `oc patch subscription` command and warns it upgrades the operator cluster-wide; it does not run it.

## Expected outputs

| Exercise | Expected |
|---|---|
| 1. `smi-a` (exclusive claim) | Running; `nvidia-smi -L` prints `GPU 0: NVIDIA L4 (UUID: GPU-...)` |
| 2. `smi-b` (second exclusive claim) | Pending, `cannot allocate all claims` (single-GPU node; on a multi-GPU node it runs) |
| 3. `smi-impossible` (negative control) | Pending: no device has productName `NVIDIA DOES-NOT-EXIST` |
| 4. `share-a`, `share-b` (standalone claim `shared-gpu`) | Both Running, identical GPU UUID |
| `--with-model` | InferenceService Ready; `oc get resourceclaims` shows the claim allocated and reserved for the predictor pod |

## Teardown (in this order)

```bash
./demo/dra-gpu-demo/deploy.sh --delete          # workloads, claims, templates, ISVC (keeps namespace)
./demo/dra-gpu-demo/deploy.sh --purge           # delete the namespace
./demo/dra-gpu-demo/deploy.sh --delete-stack    # GPUCluster + NVIDIADriver; confirms no nvidia DeviceClass remains
oc scale machineset <cluster>-gpu-dra-<type>-<az> -n openshift-machine-api --replicas=0
```

## Cost note

The `--dra` MachineSet is named `*-gpu-dra-*` on purpose, so the node-scheduler scale script (which matches `*gpu-worker*`) skips it. It is NOT scaled down on a schedule: scale it to 0 yourself when done.

## Dashboard note

The InferenceService has no hardware profile, so the RHOAI dashboard shows it without GPU hardware-profile information. The GPU is requested via `resourceClaims`.

## RHOAI 3.6

The RHOAI 3.6 operator API adds `HardwareProfile.spec.dra.resourceClaimTemplateName` (references a pre-existing ResourceClaimTemplate in the workload namespace). It is undocumented, and whether workbenches or KServe inject the claim is unverified.

## Files

- `deploy.sh`: all actions
- `manifests/`: namespace, ResourceClaimTemplates, standalone claim, smi pods, InferenceService (templates rendered with `envsubst` and explicit variable lists)
- `../../lib/manifests/gpu-dra/`: Subscription (v26.7), GPUCluster, NVIDIADriver template
- Guide: [docs/guides/DRA-GPU-GUIDE.md](../../docs/guides/DRA-GPU-GUIDE.md)

## Attribution

Portions adapted from [hultzj/rhoai-3day-field-workshop](https://github.com/hultzj/rhoai-3day-field-workshop) (Apache-2.0); modified. See `NOTICE` and `LICENSE.apache-2.0`.
