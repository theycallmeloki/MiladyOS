# AX control-plane verification runbook

Operator-facing runbook for bringing ax up on Agent Substrate and proving it
end to end. It is the checkable companion to
[`deploy/ate/README.md`](../ate/README.md), which covers the install order.

**Status: target state, not a completion report.** The last recorded live state
(2026-11-24) was degraded and no step below had been re-verified after the
Kubernetes 1.36 / Substrate v1.0.1 cutover. The blocker notes at the end list
what is owner-only. No cluster contact is made by this repository change.

Pinned components:

| Component | Revision | Reference |
|---|---|---|
| Kubernetes | **1.36+** required by ax rc.1 | `spec.stubPKCS10Request` does not exist before 1.36 |
| Substrate | `v1.0.1` (tag commit `20778a6d`) | upstream `ghcr.io/agent-substrate/substrate:<component>:v1.0.1` |
| ax | tag `v0.4.0-rc.1` | `ax-images/ax-server@sha256:62cb6d44…`, `ax-images/ax-task-runner@sha256:a7fa1dfd…` |

Keep the digests pinned. A tag in the local registry can be moved; a digest
cannot, and the Task API requires a digest-pinned image.

## 0. Preconditions

Run these before touching ax. Each failure stops the sequence.

### Client and API server

```bash
kubectl version -o yaml
kubectl get --raw='/version' | jq -r .gitVersion
```

- `kubectl` client is within one minor of the API server (normal skew policy).
- Server reports **at least 1.36**. ax rc.1 sends
  `spec.stubPKCS10Request`; a 1.35 API server rejects it as an unknown field,
  and `ax ssh` then falls through to the dead `atenet-router:80` path.
- The API is reachable through a control-plane node, not only the Talos VIP
  (`.45` has flapped). Record the exact `--kubeconfig` used.

### Node readiness

```bash
kubectl get nodes -o wide
kubectl get nodes -o json | jq -r '
  .items[] |
  [.metadata.name,
   (.spec.unschedulable // false),
   (.status.conditions[] | select(.type=="Ready") | .status),
   .status.nodeInfo.kubeletVersion] | @tsv'
```

- Every node that will host a worker is **Ready**, not cordoned, and reports
  the same Kubernetes minor as the API server.
- At least two untainted workers are schedulable (the pool wants
  `replicas: 2`, `minAvailable: 1`).
- Do not proceed with a node the Talos API cannot reach; remove or repair it
  first. A Node object without a live kubelet leaves pods Pending and hides
  the real failure.
- Do not use preemptible/auto-upgraded workers: a deleted node while an actor
  is awake is terminal (`ACTOR_STATE_CRASHED`).

### Certificate APIs and feature gates

```bash
kubectl api-resources --api-group=certificates.k8s.io | grep -E \
  'podcertificaterequests|clustertrustbundles'
kubectl get clustertrustbundles
```

Both resources must be served. On 1.35/1.36 the gates and
`--runtime-config=certificates.k8s.io/v1beta1=true` are both required; apply
[`../talos/ate-feature-gates-controlplane.yaml`](../talos/ate-feature-gates-controlplane.yaml)
and
[`../talos/ate-feature-gates-worker.yaml`](../talos/ate-feature-gates-worker.yaml)
per node. A missing runtime-config produces
`the server doesn't have a resource type "clustertrustbundles"`.

### Namespaces

```bash
kubectl get ns ate-system ax-system \
  -o custom-columns=NAME:.metadata.name,PSA:.metadata.labels.pod-security\\.kubernetes\\.io/enforce,APIACCESS:.metadata.labels.ate\\.dev/api-access
```

- `ate-system` is `privileged` (atelet and worker pods need it).
- `ax-system` carries `ate.dev/api-access=true` and needs no privileged label.

### Registry availability

The nodes pull the ax images anonymously from the LAN registry:

```bash
REG=192.168.1.202:5000
check() {
  img=$1; digest=$2
  got=$(curl -sI -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
    "http://$REG/v2/ax-images/$img/manifests/$digest" |
    tr -d '\r' | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}')
  printf '%s: pinned=%s served=%s\n' "$img" "$digest" "${got:-<missing>}"
}
check ax-server sha256:62cb6d44debdf00307c8046da70c94d950a38e1a7d97037847a30aa262e67f79
check ax-task-runner sha256:a7fa1dfd2d8da76e8a6b7eb305338479d3b5c00e1ca48056c9a1da69bf21dadd
```

Each line must print the same digest twice. A 404 or a different digest means
the pinned image is not in the registry; do not apply manifests that reference
it.

An ingress/TLS failure on `miladyosregistry…` is a registry-reachability
problem, not an image problem. After applying, confirm nodes actually pulled
the digests:

```bash
kubectl -n ax-system get events --sort-by=.lastTimestamp |
  grep -Ei 'ImagePull|Failed to pull|BackOff' || echo 'no pull failures'
kubectl -n ate-system get events --sort-by=.lastTimestamp |
  grep -Ei 'ImagePull|Failed to pull|BackOff' || echo 'no pull failures'
```

## 1. Substrate v1.0.1 health

```bash
kubectl -n ate-system get deploy,sts,ds,svc
kubectl -n ate-system get pods -o wide
kubectl -n ate-system get workerpools.ate.dev
kubectl -n ate-system get sandboxconfigs.ate.dev
kubectl -n ate-system get clustertrustbundles
```

Expectations:

- `ate-api-server`, `ate-controller`, `ate-idp-server`, `atenet-router` and the
  egress gateway Deployments are available; `atelet` is one Ready pod per
  worker that can host sandboxes; `postgres` and any NFS-backed StatefulSet are
  Ready with its claim bound.
- `WorkerPool/gvisor-workers` exists and reports the replicas you expect; on
  v1.0.1 it uses `ateworker-gvisor` and `sandboxClasses`.
- `SandboxConfig/gvisor-default` exists and its `gs://gvisor/...` asset URLs
  were left intact.
- No pod is in `Pending`, `CrashLoopBackOff` or `ImagePullBackOff`.

### Router ports

rc.1's `ax ssh` fallback assumes a router that serves port 80; Substrate v1.0.1
does not. Confirm what the cluster actually exposes before debugging `ax ssh`:

```bash
kubectl -n ate-system get svc atenet-router \
  -o jsonpath='{range .spec.ports[*]}{.name}={.port}->{.targetPort}{"\n"}{end}'
```

Expected: `https=443->8443` and `connect-tls=8444->8444`, no port 80. This is
why `ax ssh` cannot fall back in this pin.

### API and authentication

```bash
kubectl -n ate-system get cm ate-api-authentication -o yaml |
  grep -E 'issuer|certificateAuthorityFile|discoveryTokenFile'
kubectl -n ate-system get deploy ate-api-server \
  -o jsonpath='{.status.readyReplicas}/{.spec.replicas}{"\n"}'
kubectl -n ate-system logs deploy/ate-api-server --tail=80 |
  grep -Ei 'invalid bearer token|Rewriting ate-system/ate-api-authentication' ||
  echo 'no auth rewrites or JWT rejections in the tail'
kubectl get --raw /.well-known/openid-configuration | jq -r .issuer
```

The issuer in the ConfigMap must equal the live issuer, and the ConfigMap must
still contain `certificateAuthorityFile` and `discoveryTokenFile`. If an
installer run logged a rewrite, re-apply
[`../ate/authentication-config.yaml`](../ate/authentication-config.yaml).

### Storage and crash loops

```bash
kubectl -n ate-system get pvc
kubectl -n ate-system get pods --field-selector=status.phase!=Running
kubectl -n ate-system get events --sort-by=.lastTimestamp | tail -40
```

A recreated PostgreSQL volume needs
[`../ate/postgres-bootstrap.yaml`](../ate/postgres-bootstrap.yaml) and the
sidecar patch; without the Substrate/OpenFGA roles, `ate-api-server`
crash-loops on a fresh database. Longhorn attach failures show as
`AttachVolume`/`FailedAttachVolume` events and a Pending pod, not an application
error — fix the volume, not the API.

## 2. AX control plane

```bash
kubectl -n ax-system get deploy,sts,svc,pdb,pods -o wide
kubectl -n ax-system logs deploy/ax-server --tail=80
kubectl -n ax-system get --raw \
  '/api/v1/namespaces/ax-system/services/http:ax-server:8080/proxy/healthz'
```

Expect `ax-server` and `ax-postgres` Running and Ready, and no
`ImagePullBackOff`. The PDB must select the Deployment's pods:

```bash
kubectl -n ax-system get pdb ax-server \
  -o jsonpath='{.spec.selector.matchLabels}{"\n"}'
kubectl -n ax-system get pods -l app.kubernetes.io/name=ax-server \
  --no-headers | wc -l
kubectl -n ax-system get pdb
```

`pdb/ax-server` should list one pod under `ALLOWED DISRUPTIONS=0` for the
singleton. If the selector prints `app: ax-server`, the old bug is back and the
PDB protects nothing.

Log lines to expect/act on:

- `workspace setup failed` — the pre-warm actor failed; read
  `ax describe workspace <name>` for `LastSetupError`.
- `substrate unavailable` / `Unauthenticated` / `lacks "can_create_atespace"` —
  the Substrate endpoint, token audience, CA bundle, or
  `ax-access-policy.yaml` is wrong; check section 1 before touching ax.

## 3. Post-upgrade evidence (the actual acceptance)

Run from a host with `ax` pointed at the cluster, and save the whole transcript
under a dated evidence file. All commands are non-destructive except the task
creation.

```bash
ax apply -f deploy/ax/simple-task.yaml
ax get tasks
ax describe task simple-task
ax ssh simple-task -- uname -a
ax ssh simple-task -- ls -la /workspace
```

Capture, per command, the exact output and the time:

| Check | Passing evidence |
|---|---|
| `ax apply` | Task accepted, no `failed setup` / `lacks` error |
| `ax get tasks` | `simple-task` with `PHASE=Running` and a non-empty worker IP |
| `ax describe task simple-task` | `Ready=True`, `WorkspaceReady=True` |
| `ax ssh simple-task -- uname -a` | `Linux … 4.19.0-gvisor …` |
| `ax ssh simple-task -- ls -la /workspace` | the task-runner workspace listing |

`uname -r` reporting `4.19.0-gvisor` is the proof the workload is inside a
gVisor sandbox, not the host kernel. If `ax ssh` fails while the task is
`Running`, record the error verbatim: an unknown-field error naming
`stubPKCS10Request` means the API server is older than 1.36, and a refused
connection on port 80 is the dead router fallback. Neither is fixed by
applying the manifests again.

If `WorkspaceReady=False` with reason `Initializing`, read
[the rc.1 behavior below](#4-ax-rc1-workspace-behavior) before calling it a
regression.

## 4. AX rc.1 workspace behavior

These are properties of the pinned images (upstream tag `v0.4.0-rc.1`), not of
the operator's Task YAML alone.

### Failed setup is not ready

A Workspace with `spec.setup` (git repos, files or commands) is pre-warmed in a
temporary setup actor before the Task mounts it. If any setup step fails, no
initialized marker is written, no snapshot Tag is created, the Workspace goes
`Phase=Failed` with `LastSetupError` set, and later Tasks refuse to start
against it (`workspace … failed setup`). Setup is retried at most twice, and
the next actor start retries a failed maiden run.

Caveat for this pin: the Task runner's own
`/readyz?check=workspace` is flipped to ready after its SETUP assignment even
when `SetupWorkspace` returned an error, so a setup failure that happens in the
task's sandbox is visible only in the runner log (`workspace setup failed`).
The Workspace `Phase`/`LastSetupError` is the trustworthy signal on rc.1.
Upstream after rc.1 reports the failure on `/readyz` and keeps the sandbox up
for inspection; that fix is **not deployed**.

### Pre-warm 5-minute semantics

Each `spec.setup.commands` entry is capped at **5 minutes**. A hung command
fails setup instead of leaving the Workspace `Initializing` forever. Pre-warm
builds a snapshot once and later Tasks reuse it; it is not a per-task timeout.
Plan long dependency installs as separate steps or bake them into the Task
image, and keep any step under the 5-minute cap.

### 15-second task cold-boot window

`ax resume`/Task creation polls `/readyz?check=workspace` every 500 ms for
**15 seconds** after the actor resumes. If the workspace is not ready in that
window, the Task records `WorkspaceReady=False` with reason `Initializing` and
the resume still succeeds; rc.1 does not keep polling or re-evaluate on its own,
so the condition **latches** until another resume/reconcile. A 60-second setup
that is healthy will still show `Initializing` on the first resume. Resume the
task again, or wait for the pre-warm snapshot, rather than deleting it.

### Clone in the command is log-only

When a Task's `spec.command` runs `git clone` itself (as `milady-improve.yaml`
and `sandman-mcp.yaml` do, because the maiden clone races actor egress), ax does
not observe or gate on that clone. Its output is task log output only:
`WorkspaceReady` describes `spec.setup`, not the command, so a failed clone in
the command leaves the readiness conditions unchanged. rc.1 has no `ax logs`
command (the log stream is an API RPC); read the Task status from
`ax describe task <name>` and the sandbox output from the worker pod's logs.
rc.1 does not relocate clones out of the command automatically.

### New upstream fixes are not deployed

The pinned rc.1 images predate these upstream changes, so do not expect them
from a manifest re-apply:

- PKIX public-key PodCertificateRequest instead of `stubPKCS10Request` (the
  upstream alternative to requiring Kubernetes 1.36);
- removal of the `atenet-router:80` `ax ssh` fallback (the current router
  exposes no port 80);
- truthful workspace readiness and setup-error surfacing (above);
- relocating the clone out of the task command.

Rebuilding and re-pinning ax is a separate change. Until it is done, the
runbook's evidence is the only acceptance signal.

## 5. Current blocker notes (owner-only)

Last recorded state (2026-11-24), reproduced here so the next operator does not
mistake a repository fix for a working platform:

- Kubernetes 1.35 → 1.36 was attempted; surviving nodes report 1.36, but
  `talos-of4-m85` was unreachable and removed from Kubernetes, and
  **etcd/CRI flapped**, with kube-controller-manager lease timeouts and
  `talos-5oi-fsg`/`talos-8qv` NotReady again.
- Longhorn CSI was not registered on some nodes after reboot; volumes fail to
  attach. Postgres was moved to a bare `emptyDir` pod, and `ate-api-server`
  only responds from a bare pod on one node. Those are temporary, non-durable
  arrangements.
- AX/worker pods were Pending because workers were tainted, cordoned or
  NotReady. The `ax-server` + `ax-postgres` pair has not been shown Ready under
  the v1.0.1 install.
- No rollback was performed. Do not present any of this as a completed
  upgrade.

Owner-only work, not done by this repository change:

1. Stabilize Talos/etcd/Longhorn and node readiness, and finish the 1.36
   kubelet roll.
2. Recreate durable PostgreSQL storage (or the documented TrueNAS NFS fallback)
   and re-run the bootstrap SQL/sidecar.
3. Install/repair Substrate v1.0.1 and its certificate plumbing, then re-apply
   the auth ConfigMap.
4. Deploy `ax-system` from these manifests and run the acceptance evidence in
   section 3.
5. Rebuild ax from a post-rc.1 upstream commit (PKIX + router fallback +
   readiness fixes), push digests, and update every image reference; that is a
   new pin, not a patch to this one.
6. Leave the retained Nebula key untouched; it is owner material and must not
   be modified, rotated or reissued as part of this work.
