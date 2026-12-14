# Longhorn startup checks

Argo CD tracks the controller directory through the longhorn-readiness Application. It requires Longhorn v1 engines, Metacontroller and the existing metacontroller and longhorn-system namespaces. The cluster default is longhorn-standard. Existing claims keep their original class names. Longhorn uses standard for static bindings too. The Helm post-renderer omits the chart's legacy class generator. Use it on every Longhorn upgrade to prevent recreating the legacy class.

| Class | Distinct worker nodes | Reclaim policy |
| --- | ---: | --- |
| longhorn-critical | 3 | Retain |
| longhorn-standard | 2 | Retain |
| longhorn-scratch | 1 | Delete |
| longhorn-pg-local | 1 per CNPG instance | Retain |

Keep the storage workers on separate physical hosts. Retained PVs need deliberate cleanup after claim deletion. Replication does not replace independent backups.

## Enable for a workload

1. Choose a class above for each PVC. Use a new claim name for a migration and keep the original until application validation is complete.
2. Include the component directory in your Kustomization's components list using a relative path. Add the label `storage.miladyos.io/gate: enabled` to the Deployment or StatefulSet metadata. See [the example](example). Render with `kubectl kustomize deploy/longhorn/example`. Confirm the wait-for-longhorn init container comes before any app-specific init containers.
3. Schedule the consumer so WaitForFirstConsumer can provision its claims. Do not wait for a bound claim before creating the consumer. Use Recreate for a single-writer Deployment.

The component adds a Pod label and an init container that reads a projected annotation without API credentials. Once the container runs, the read-only sync hook verifies every direct PVC reference, the PV binding, Longhorn attachment, volume health and writable replicas on distinct nodes. Single-writer attachments must match the consumer node. Metacontroller publishes the Pod UID on success. Projection can add a kubelet sync interval. No application privileges are needed.

This is a startup check for new Pods. It does not stop running workloads on degradation or recheck individual application container restarts. A missing hook, unsupported claim, unavailable replica or loss of Metacontroller can block startup indefinitely. Critical volumes can start with two distinct writable replicas after both the mounted init container and the current degradation have lasted ten minutes. One copy, active restores and faulted volumes keep the gate closed. Standard and scratch require their full counts. Avoid gating storage infrastructure, the hook itself or workloads with mixed providers. Do not use the annotation as a security boundary.

Inspect the Pod's storage.miladyos.io/ready annotation, init logs and attach events, then check Longhorn volume, engine and replica status. To opt out, remove the workload label and roll out a replacement Pod. Removing the hook first can leave new Pods waiting. The controller never salvages, deletes or repairs data.

Run `python3 -B -m unittest discover -s tests` from this directory.

## CloudNativePG

Use `longhorn-pg-local` exclusively for replicated PostgreSQL instances.
Each claim stays on one host. The operator schedules three instances with
required hostname anti-affinity and synchronous replication to one standby.
A lost disk requires replacement of that instance from another PostgreSQL
copy. This class is excluded from the general application startup gate
because the database operator coordinates startup and failover.
Never use it as the only copy of a standalone database.
