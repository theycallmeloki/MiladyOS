# AX control-plane verification runbook

Operator-facing runbook for bringing ax up on Agent Substrate and proving it
end to end. It is the checkable companion to
[`deploy/ate/README.md`](../ate/README.md), which covers the install order.

**Status: AX v0.4.0-rc.3 control plane and artifact holder live; OMP + Beads
artifact upload and host promotion verified 2026-12-21.** The 2026-11-24
degraded state was recovered by migrating AX PostgreSQL to a three-instance
CloudNativePG cluster on `longhorn-critical`, rebuilding the control-plane
images, granting the global AX access policy, and giving atelet
private-registry pull credentials. The control plane is now rc.3 with a custom
runner-volume image that uploads task artifacts in `OnCommandExit` to the
authenticated `ax-artifacts` holder. OMP + Beads runs are scheduled from the
pemqual repository; production promotion and human review remain outside this
runbook.

Pinned components:

| Component | Revision | Reference |
|---|---|---|
| Kubernetes | **1.36+** (cluster runs 1.36) | v1.0.1 Substrate requires the certificate APIs; see section 0 |
| Substrate | `v1.0.1` (tag commit `20778a6d`) | upstream `ghcr.io/agent-substrate/substrate:<component>:v1.0.1` |
| ax | tag `v0.4.0-rc.3` | `ax-images/ax-server@sha256:2beeb037…`, custom `ax-images/ax-runner-volume:v0.4.0-rc3-omp@sha256:4fab1cf0…` |
| artifacts | custom `v0.1.1` | `ax-images/ax-artifacts:v0.1.1@sha256:800b4a06…` |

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

Use the [Kaniko reader login](../kaniko/README.md) before checking images. The server pod references the namespace-local pull secret.

```bash
REG=miladyosregistry.transparentlyrotatableproxy.site
check() {
  img=$1; digest=$2
  got=$(docker pull "$REG/ax-images/$img@$digest" | awk '/^Digest:/ {print $2}')
  printf '%s: pinned=%s served=%s\n' "$img" "$digest" "${got:-<missing>}"
}
check ax-server sha256:2beeb0377c130cafcb5a41db7c4e5ddb4d4a5831424b09cb5f2b0ec7e2e5be40
check ax-runner-volume sha256:4fab1cf094193b3ad6d9168b8f86c24fe4376fcbecda563576c89856bd36ff85
check ax-artifacts sha256:800b4a06ebcb39329ed677114c23262d98976bf086d1ab22c2c46315cf894471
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
kubectl -n ax-system get deploy,cluster,pods,svc,pdb -o wide
kubectl -n ax-system logs deploy/ax-server --tail=80
kubectl -n ax-system get --raw \
  '/api/v1/namespaces/ax-system/services/http:ax-server:8080/proxy/healthz'
```

Expect `ax-server` Ready, `Cluster/ax-postgres` showing `3/3` Ready and
`Cluster in healthy state`, Service `ax-server` (`:8080`, `:9090`), and
`ax-artifacts` Ready on `:8080` with its Service/Ingress and PVC bound, and no
`ImagePullBackOff`. rc.3 uses a runner-volume mount at `/opt/ax/ax-runner` and
does not expose the legacy `ax-server-runner` `:8081` service. The old
`Secret/ax-postgres` and NFS-backed StatefulSet are gone; the CNPG-generated
`ax-postgres-app` Secret supplies the database password. The historical
`ax-postgres-data-nfs` PVC/PV remain retained but are not mounted. The PDB must
select the Deployment's pods:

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

### Artifact holder (`ax-artifacts`)

The artifact holder is ArgoCD-managed from `deploy/ax-artifacts/` via
`deploy/argocd-apps/apps/ax-artifacts.yaml`. It stores uploaded runs on the
`ax-artifacts-data` PVC (`longhorn-standard`, 1Gi) and is exposed at
`https://ax-artifacts.transparentlyrotatableproxy.site`. Credentials are
manually managed in `ax-system/ax-artifacts-auth` (labels
`ax.io/credential=true`), with keys `upload-token` (write-only Bearer token
used by the Gateway) and `view-password` (viewer Basic auth for the browser,
JSON list, downloads, and delete). Never commit or print either value.

```bash
kubectl -n ax-system get deploy,pvc,ingress ax-artifacts
kubectl -n ax-system get secret ax-artifacts-auth --show-labels
curl -fsS https://ax-artifacts.transparentlyrotatableproxy.site/healthz
kubectl -n argocd get application ax-artifacts
```

The uploaded file allowlist is `change.bundle`, `manifest.json`,
`status.json`, `patch`, and `patch.sha256`. Task uploads use `PUT` with Bearer
auth; viewers use Basic auth on `/`, `/v1/artifacts`, and run downloads.

## 3. Post-upgrade evidence (the actual acceptance)

Run from a host with `ax` pointed at the cluster, and save the whole transcript
under a dated evidence file. All commands are non-destructive except the task
creation.

```bash
ax apply -f deploy/ax/simple-task.yaml
ax resume task simple-task   # rc.1 creates the actor suspended
ax get tasks
ax describe task simple-task
ax ssh simple-task -- uname -a
ax ssh simple-task -- ls -la /workspace
```

Capture, per command, the exact output and the time:

| Check | Passing evidence |
|---|---|
| `ax apply` | Task accepted, no `failed setup` / `lacks` error |
| `ax resume task simple-task` | Resume succeeds; no `ActorResumeFailed` |
| `ax get tasks` | `simple-task` `State=Working`, actor non-empty |
| `ax describe task simple-task` | `Ready=True`, `WorkspaceReady=True` |
| `ax ssh simple-task -- uname -a` | `Linux actor 4.19.0-gvisor ...` |
| `ax ssh simple-task -- ls -la /workspace` | the task-runner workspace listing |

Current 2026-12-20 evidence: `simple-task` reached `Ready=True` /
`WorkspaceReady=True`; `ax ssh simple-task -- uname -a` returned
`Linux actor 4.19.0-gvisor #1 SMP ...`; the workspace listing succeeded.

### Running tasks in parallel and reading finished output

Each Task is an immutable named resource in the atespace. Apply and resume one
Task per Bead/unit of work; the two gVisor worker pods accepted two concurrent
actors on one worker during the 2026-12-20 check. Scale
`WorkerPool/gvisor-workers` and ensure worker nodes have the
`ate.dev/substrate-version=v1.0.1` label for more capacity.

For one-shot tasks, set `spec.commands`. On rc.3 a Task intentionally stays
`TASK_STATE_RUNNING` after its command exits and does not expose a
`status.outcome`; the sandbox is kept inspectable until deleted or suspended.
The OMP + Beads Task writes `/workspace/.ax/change.bundle` and
`manifest.json` and the custom runner uploads them, followed by `status.json`,
to the artifact holder in `OnCommandExit`. Host tooling polls
`status.json`/`manifest.json` for completion and promotes the verified bundle
with `pemqual/scripts/ax_promote.py`. The actor log is still available through
`kubectl ate logs actor <actor> -a default --source=containers`. The historical
rc.1 `status.outcome.output`/64 KiB behavior described in older notes no longer
applies to the rc.3 lane.

`uname -r` reporting `4.19.0-gvisor` is the proof the workload is inside a
gVisor sandbox, not the host kernel. If `ax ssh` fails while the task is
`Running`, record the error verbatim: an unknown-field error naming
`stubPKCS10Request` means the API server is older than 1.36, and a refused
connection on port 80 is the dead router fallback. Neither is fixed by
applying the manifests again.

If `WorkspaceReady=False` with reason `Initializing`, read
[the historical rc.1 behavior below](#4-historical-ax-rc1-workspace-behavior)
before calling it a regression.

## 4. Historical AX rc.1 workspace behavior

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
from a manifest re-apply (on Kubernetes 1.36, rc.1's PKIX write path was
verified working by the 2026-12-20 `ax ssh` test):

- PKIX public-key PodCertificateRequest instead of `stubPKCS10Request` (the
  upstream alternative to requiring Kubernetes 1.36);
- removal of the `atenet-router:80` `ax ssh` fallback (the current router
  exposes no port 80);
- truthful workspace readiness and setup-error surfacing (above);
- relocating the clone out of the task command.

Rebuilding and re-pinning ax is a separate change. Until it is done, the
runbook's evidence is the only acceptance signal.

## 5. Blocker notes and recovery status

### 2026-12-21 rc.3 upgrade and artifact handoff

- Rebuilt `ax-server` from `v0.4.0-rc.3` with `CGO_ENABLED=0` for the Alpine
  runtime and pinned `ax-server@sha256:2beeb037…`; `AX_RUNNER_VOLUME_IMAGE`
  points at the custom runner volume `ax-runner-volume@sha256:4fab1cf0…`.
  The legacy `:8081` listener/service is not part of rc.3.
- Deployed `ax-artifacts` v0.1.1 (`sha256:800b4a06…`) from
  `deploy/ax-artifacts/` as ArgoCD application `ax-artifacts`; it is Synced
  and Healthy, TLS is Ready, and the PVC is bound.
- Created `ax-system/ax-artifacts-auth` with `ax.io/credential=true`; the
  Gateway rule injects `Bearer ` + `upload-token` only for the artifact host.
- Verified the rc.3 Task-stays-Running semantics: completion is signalled by
  `status.json`; synthetic run `pemqual-ax-artifact-2` uploaded bundle,
  manifest, and status, the scheduler reported `TASK_STATE_COMPLETED`, and
  `ax_promote.py` applied commit `355c4e62…` and passed 48 host tests.

Resolved by the 2026-12-21 rc.3 upgrade:

- Built and pinned the OMP + Beads task image (`ax-images/ax-omp-bd`, including
  Go 1.26.5, bd 1.3.4, the dispatcher and bundled evidence fallback) and the
  custom rc.3 runner volume (`ax-runner-volume:v0.4.0-rc3-omp`) with
  `OnCommandExit` artifact upload.
- Gateway `pemqual-issue-egress` allows LiteLLM, GitHub, Go module hosts, and
  `ax-artifacts.transparentlyrotatableproxy.site` with credential injection
  from labelled `ax-system` Secrets.
- Deployed the authenticated `ax-artifacts` holder (PVC, Service, Ingress,
  TLS, ArgoCD app) and verified a synthetic pemqual run: bundle + manifest +
  status uploaded, host scheduler completed, and `scripts/ax_promote.py`
  applied and revalidated the commit in a fresh worktree.
- Remaining outside this runbook: human review/merge of promoted Beads,
  production rollout criteria, and approval for confidential Bead payloads.
  The old `milady-improve.yaml`/`sandman-mcp.yaml` examples remain rc.0-era
  historical files and are not part of the active OMP + Beads lane.

### 2026-12-20 rc.1 bring-up result (historical)

Verified live:

- Kubernetes server is 1.36; PodCertificateRequest/ClusterTrustBundle APIs are
  served and ATE v1.0.1 workloads are Running.
- AX PostgreSQL is `Cluster/ax-postgres` with three Ready instances on
  `longhorn-critical`; the database secret is `ax-postgres-app`. The old NFS
  claim did not finish mounting within the 60-second inspection window and its
  data was not migrated.
- Rebuilt and pinned `ax-server@sha256:046628e2…` and
  `ax-task-runner@sha256:df34ff64…` from tag `v0.4.0-rc.1`.
- Global access policy grants `ax-server` owner; the `ax-server-runner` Service
  and NetworkPolicy expose `:8081` to `atenet-egress`.
- atelet uses the static credential provider described in
  [`../ate/ax-registry-credprovider/README.md`](../ate/ax-registry-credprovider/README.md)
  to authenticate private task-image pulls. Without it, task images fail with
  `401 Unauthorized` during actor restore.
- `simple-task` (`uname -a` -> `Linux actor 4.19.0-gvisor ...`) and two
  parallel command tasks completed and returned `status.outcome.output`.

The rc.1-era parallel Beads blockers (task-image pin, Gateway credential
rules, artifact handling) were resolved by the rc.3 upgrade above. The
`milady-improve.yaml`/`sandman-mcp.yaml` examples remain rc.0-era historical
files outside the active lane.

### Historical state (2026-11-24)

Last recorded state before the recovery, retained so the next operator does
not mistake an older repository fix for a working platform:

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
