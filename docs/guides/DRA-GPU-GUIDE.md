# DRA GPU Guide (Dynamic Resource Allocation on OpenShift)

Concepts, support tiers and caveats behind [demo/dra-gpu-demo](../../demo/dra-gpu-demo/README.md). Facts verified 2026-12-02 against GPU Operator v26.7.3, OpenShift 4.21/4.22 docs and source, and RHOAI 3.5/3.6 sources.

## Concepts

| Object | Role |
|---|---|
| `DeviceClass` | Cluster-scoped class of devices from a driver. The GPU Operator ships `gpu.nvidia.com`, `mig.nvidia.com`, `vfio.gpu.nvidia.com`. Do not create your own. |
| `ResourceSlice` | Published by the driver per node: the devices and their attributes (`productName`, `uuid`, `architecture`, `cudaComputeCapability`, `driverVersion`, `type`, `brand`; capacity `memory`). |
| `ResourceClaim` | A request for devices, allocated by the scheduler. A standalone claim can be shared by several pods. |
| `ResourceClaimTemplate` | Stamps out one claim per pod (exclusive allocation). |
| CEL selector | Filters devices in a request, e.g. `device.attributes['gpu.nvidia.com'].productName == 'NVIDIA L4'`. |

A pod lists `spec.resourceClaims[]` and each container references them under `resources.claims[]`.

## Device plugin vs DRA

| | Device plugin | DRA |
|---|---|---|
| Request | `nvidia.com/gpu: 1` in limits | ResourceClaim / template + `resources.claims` |
| Select a GPU model | Node labels / affinity | CEL on device attributes, enforced by the scheduler |
| Sharing | Time-slicing config on the node | Property of the claim (several pods reference one claim) |
| GPU Operator CR | `ClusterPolicy` | `GPUCluster` (26.7+) |
| RHOAI 3.5 | Documented (hardware profiles) | Not documented |

## Support tiers

- OpenShift 4.21 release notes: "Allocating specific GPUs to pods (DRA) is now generally available"; `resource.k8s.io/v1`, no feature gate for basic claims. Partitionable devices (counters) are Technology Preview (`TechPreviewNoUpgrade`).
- GPU Operator: `GPUCluster` added in 26.7.0 (API `v1alpha1`). Full-GPU and existing-MIG allocation and ComputeDomains are GA in the DRA driver; DynamicMIG, MPS, time-slicing settings and others are alpha and off. NVIDIA validated the OpenShift procedure on 4.22 and requires 4.21 or later, driver 580 or later.
- Catalog: channel `v26.7` of `gpu-operator-certified` in OCP 4.21 and 4.22. `v25.10` and `v26.3` do not ship GPUCluster. The toolkit's own GPU Operator Subscription uses `stable` (see TRK-021).
- RHOAI 3.5: release notes and the managing guide document GPUs through the device plugin and hardware profiles; no DRA procedure.
- Kueue: Red Hat build of Kueue 1.4 has "DRA quota management for GPUs" (Technology Preview) via `deviceClassMappings`.

## Why a dedicated cluster

`GPUCluster` and `ClusterPolicy` cannot coexist in GPU Operator 26.7.x. The operator sets the GPUCluster `notReady` (`PrerequisiteNotMet`: "a ClusterPolicy CR and GPUCluster CR may not exist at the same time"), and the node-labelling controller errors for every node. GPUCluster has no nodeSelector or affinity (only `daemonsets.tolerations`), and per-node `nvidia.com/gpu.deploy.*` labels only partition nodes inside one active stack. NVIDIA documents the same and does not support in-place migration. The source carries a TODO to relax this, so re-check on each GPU Operator y-stream.

Consequence: the toolkit's default cluster setup (ClusterPolicy) and this demo are mutually exclusive. `deploy.sh` refuses when a ClusterPolicy exists.

## Consuming claims from RHOAI

- **KServe InferenceService** (undocumented): `spec.predictor.resourceClaims[]` plus `model.resources.claims[]` worked in the upstream workshop. See `demo/dra-gpu-demo/manifests/inferenceservice-granite.yaml.tmpl`. The workload must also carry tolerations and nodeSelector for the DRA node. It has no hardware profile.
- **Workbenches**: untested; there is no documented way to attach a claim from the dashboard on 3.5.
- **RHOAI 3.6**: the HardwareProfile API gains `spec.dra.resourceClaimTemplateName` (pre-existing template in the workload namespace). Injection by workbenches or KServe is unverified.
- **Kueue DRA quota**: Technology Preview, needs Kueue 1.4; the toolkit pins 1.3 (TRK-005), so this stays guide-only.

## `nvidia.com/gpu` on the DRA node

`DRAExtendedResource` (`extendedResourceName`) is alpha and off in OCP 4.21 and 4.22, and is not exposed as an OpenShift feature gate. `nvidia.com/gpu` requests therefore never work on the DRA stack; use ResourceClaims. It becomes default-on only with Kubernetes 1.36 (OCP 5.0).

## Avoiding the wrong GPU

A claim for `gpu.nvidia.com` with no selector can be satisfied by any GPU. Always add a CEL selector on `productName` or `cudaComputeCapability`, e.g. FP8 models need compute capability 8.0 or higher. This is the DRA analogue of the wrong-architecture crash-loop in TRK-015 (an FP8 model landing on a T4).

## Teardown

Delete workloads and claims, then the namespace, then `GPUCluster gpu-cluster` and `NVIDIADriver gpu-driver`, confirm no `nvidia.com` DeviceClass remains, then scale the `*-gpu-dra-*` MachineSet to 0. `./demo/dra-gpu-demo/deploy.sh --delete`, `--purge`, `--delete-stack` automate the first three.

## References

- [Demo README](../../demo/dra-gpu-demo/README.md)
- [Compatibility tracker](../COMPATIBILITY-TRACKER.md)
- NVIDIA GPU Operator DRA docs: https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/dra-intro-install.html
- Adapted from hultzj/rhoai-3day-field-workshop (Apache-2.0)
