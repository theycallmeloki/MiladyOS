# MiladyOS Kubernetes Bootstrap Guide

This guide explains how to bootstrap a fresh MiladyOS Kubernetes cluster from scratch using the provided Helm values files.

## Prerequisites

- Kubernetes cluster running (e.g., Talos, k3s, etc.)
- `kubectl` configured with cluster access
- `helm` CLI installed

## Bootstrap Order

The components must be installed in this specific order due to dependencies:

1. **Longhorn** (Storage provider)
2. **ArgoCD** (GitOps operator)
3. **MetalLB + NGINX Ingress** (LAN-accessible ingress)
4. **App of Apps** (deploys everything else via ArgoCD)
5. **Monitoring Stack** (via ArgoCD app)

## Step 1: Install Longhorn Storage

Longhorn provides distributed storage for all persistent volumes in the cluster.

```bash
# Create namespace with privileged PSA (required for Longhorn's hostPath and privileged containers)
kubectl create namespace longhorn-system
kubectl label namespace longhorn-system \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged

# Add Longhorn Helm repository
helm repo add longhorn https://charts.longhorn.io
helm repo update

# Install Longhorn with custom values
helm install longhorn longhorn/longhorn \
  --namespace longhorn-system \
  --values deploy/longhorn-values.yaml

# Wait for Longhorn to be ready
kubectl -n longhorn-system wait --for=condition=ready pod -l app=longhorn-manager --timeout=600s
```

## Step 2: Install ArgoCD

ArgoCD will manage all other applications via GitOps.

```bash
# Add ArgoCD Helm repository
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

# Install ArgoCD with custom values
helm install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace \
  --values deploy/argocd-values.yaml

# Wait for ArgoCD to be ready
kubectl -n argocd wait --for=condition=ready pod -l app.kubernetes.io/name=argocd-server --timeout=600s

# Get ArgoCD admin password
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d
```

## Step 3: Install MetalLB + NGINX Ingress Controller

For bare-metal/homelab clusters, MetalLB provides LoadBalancer IPs on your LAN and NGINX Ingress Controller routes traffic to services.

### 3a: Install MetalLB

MetalLB assigns real LAN IPs to LoadBalancer services using ARP advertisement.

```bash
# Add MetalLB Helm repository
helm repo add metallb https://metallb.github.io/metallb
helm repo update

# Create namespace with privileged PSA (MetalLB speaker needs host networking)
kubectl create namespace metallb-system
kubectl label namespace metallb-system \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged

# Install MetalLB
helm install metallb metallb/metallb \
  --namespace metallb-system

# Wait for MetalLB to be ready
kubectl -n metallb-system wait --for=condition=ready pod -l app.kubernetes.io/name=metallb --timeout=300s
```

After MetalLB is running, configure an IP address pool and L2 advertisement.
Pick a range on your LAN subnet that is **outside your DHCP range** and not used by any other hosts:

```bash
kubectl apply -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: lan-pool
  namespace: metallb-system
spec:
  addresses:
    - 192.168.1.200-192.168.1.210  # Adjust to a free range on your LAN
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: lan-l2
  namespace: metallb-system
spec:
  ipAddressPools:
    - lan-pool
EOF
```

### 3b: Install NGINX Ingress Controller

```bash
# Add ingress-nginx Helm repository
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update

# Install NGINX Ingress Controller
helm install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace ingress-nginx \
  --create-namespace

# Wait for the controller to be ready
kubectl -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=300s

# Verify it got an external IP from MetalLB
kubectl -n ingress-nginx get svc ingress-nginx-controller
```

The ingress controller should receive an EXTERNAL-IP from your MetalLB pool (e.g. `192.168.1.200`).
You can then access any Ingress resource from your LAN by pointing DNS or `/etc/hosts` entries to that IP.

## Step 4: Port Forwarding / DMZ

For internet-accessible ingress with Let's Encrypt TLS, forward ports 80 and 443 from your ISP-facing router through to the MetalLB NGINX Ingress IP (e.g. `192.168.1.200`).

If you have a double-NAT setup (two routers):
- **Router 1** (ISP-facing): DMZ to Router 2's WAN IP
- **Router 2** (LAN-facing): DMZ to `192.168.1.200` (or port forward 80+443)

cert-manager is deployed as part of the App of Apps and automatically provisions Let's Encrypt certificates using HTTP-01 challenges through the NGINX ingress.

## Step 5: Deploy App of Apps

Deploy the main application that manages all other apps:

```bash
kubectl apply -f deploy/argocd-apps/app-of-apps.yaml
```

This will automatically deploy all applications defined in `deploy/argocd-apps/apps/`.

## Step 6: Post-Deploy PSA Labeling

Several namespaces created by the App of Apps require privileged Pod Security Admission labels.
Without these, daemonsets and privileged pods will fail to schedule.

```bash
# Monitoring namespace (required for node-exporter hostPath and privileged containers)
kubectl label namespace monitoring \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
```

Any namespace that runs pods with hostPath volumes, host networking, or privileged containers
will need these labels. Common examples: monitoring, GPU operators, storage drivers.

## Monitoring Stack

The monitoring stack (Prometheus, Grafana, Alertmanager) is deployed automatically via ArgoCD using the values in `deploy/monitoring/kube-prometheus-stack-values.yaml`.

### Access Grafana

Grafana is available via ingress at `grafana.example.com` (replace
`example.com` with your own base domain).
- Anonymous access is **disabled**.
- The ingress requires nginx basic auth (`grafana-basic-auth` Secret) and the
  Grafana login requires the admin account (`grafana-admin` Secret). Neither
  credential is in this repository.
- TLS is issued by cert-manager; the certificate secret name follows the
  current ingress host.
- Ingress access logging is enabled for the authenticated path.

Create the two access Secrets with `kubeseal`, then sync the `monitoring` app:

```bash
# Full procedure, including rotation and verification, is in:
less deploy/monitoring/README.md
```

A missing access Secret fails closed (Grafana pod will not start, or the
ingress returns 503); there is no default password to fall back to.

### Google Analytics 4

Grafana loads GA4 through `[analytics] google_analytics_4_id`. The measurement ID is
not in this public values file: it lives in the `grafana-ga4` Secret (key
`measurement-id`), projected into the container as
`GF_ANALYTICS_GOOGLE_ANALYTICS_4_ID`. The Secret is owned by the
`deploy/monitoring-config` ArgoCD app as a SealedSecret.

To rotate the ID, reseal and commit:

```bash
kubectl create secret generic grafana-ga4 -n monitoring \
  --from-literal=measurement-id=G-XXXXXXXXXX --dry-run=client -o yaml \
  | kubeseal --controller-namespace kube-system \
      --controller-name sealed-secrets-controller --format yaml \
  > deploy/monitoring-config/grafana-ga4-sealed.yaml
```


## Home Assistant

`deploy/ha` is managed by the `homeassistant` ArgoCD app. Two bootstrap pieces run in the pod:

- `http-config-bootstrap` (init container) seeds `/config/.storage/http` on a fresh
  volume. HA 2026.11+ owns HTTP settings there and ignores `http:` in
  `configuration.yaml` (re-adding the block brings back the "YAML configuration is
  ignored after migration" repair).
- `onboarding-bootstrap` (sidecar) creates the owner from the sealed
  `homeassistant-owner` Secret, finishes the onboarding steps, and mints a
  long-lived access token into `monitoring/homeassistant-token` (keys `token` and
  `HASS_TOKEN`) for wiz-exporter and Grafana. A valid existing token is reused, so
  restarts are no-ops.

```bash
# owner password (sealed in homeassistant-owner)
kubectl -n homeassistant get secret homeassistant-owner -o jsonpath='{.data.password}' | base64 -d

# API token consumed by wiz-exporter / Grafana
kubectl -n monitoring get secret homeassistant-token -o jsonpath='{.data.token}' | base64 -d
```

Env vars are read at container start; after a token rotation restart the consumer:

```bash
kubectl -n monitoring rollout restart deploy/wiz-exporter
```

## Values Files Reference

### `argocd-values.yaml`
- Configures ArgoCD with high availability (2 replicas)
- Sets generous resource limits
- Uses Longhorn as default storage class
- Disables authentication features (can be enabled later)

### `longhorn-values.yaml`
- Sets three-replica volumes with soft anti-affinity (see the note below)
- Configures Longhorn as default storage class
- Allows 200% over-provisioning for flexibility
- Schedules on all worker nodes automatically (control-plane nodes excluded via taints)

Replica count is 3 in three places — `defaultSettings.defaultReplicaCount`,
`storageClass.parameters.numberOfReplicas` and
`persistence.defaultClassReplicaCount` — and they have to agree. There are four
Longhorn storage nodes (`talos-5oi-fsg`, `talos-e03-w4r`, `talos-koo-1jr`,
`talos-of4-m85`) and `replica-soft-anti-affinity` is enabled, so all replicas
can be placed even when capacity is tight. With fewer than three storage nodes
this must be lowered to two, or volumes stay `degraded` permanently.

Note that `longhorn-manager` owns the default StorageClass and recreates it from
its own desired state, so a StorageClass's `parameters` cannot be changed in
place (they are immutable) and deleting the object just makes the manager
restore it. Changing the replica count requires a `helm upgrade` with these
values.

### Optional `longhorn-3` storage class

The default `longhorn` class remains **one replica**. For data whose
availability justifies the extra capacity, `deploy/miladyos-self/longhorn-3-storageclass.yaml`
adds an explicit three-replica class:

```yaml
storageClassName: longhorn-3
```

This is opt-in per PVC; it does not change the default or existing volumes.
Three replicas tolerates one node/disk failure with the current three
schedulable Longhorn nodes, but it is not a backup.

### `monitoring/kube-prometheus-stack-values.yaml`
- Enables Grafana with anonymous access disabled and both login gates active
- Reads the admin credential from the `grafana-admin` Secret and the nginx
  basic-auth htpasswd from `grafana-basic-auth`; neither value is committed
- Configures 365-day retention for Prometheus (20Gi storage)
- Uses Longhorn for persistent storage
- Auto-discovers all ServiceMonitors in the cluster
- Disables etcd/controller-manager/scheduler/kube-proxy metrics (Talos-specific)

## Talos Prerequisites

Talos worker nodes must have the following system extensions installed for Longhorn storage:
- `iscsi-tools` — required for Longhorn volume attachment
- `util-linux-tools` — required for block device operations

These can be added via the Talos machine config or Image Factory schematic.

### Agent Substrate certificate APIs (prerequisite for `ax`)

Agent Substrate's `podcertcontroller` depends on two APIs that are BETA and
**disabled by default** in Kubernetes v1.35 and v1.36:

- `certificates.k8s.io/v1beta1` `PodCertificateRequest`
- `certificates.k8s.io/v1beta1` `ClusterTrustBundle`

A stock cluster serves only `CertificateSigningRequest`, so anything referencing
`clustertrustbundles` or `podcertificaterequests` fails with
`the server doesn't have a resource type`. Two levers are needed, not one:

- the feature gates `ClusterTrustBundle`, `ClusterTrustBundleProjection` and
  `PodCertificateRequest`
- `--runtime-config=certificates.k8s.io/v1beta1=true` on the apiserver, without
  which the `v1beta1` group version is not served at all

Apply per node. No reboot is required — Talos restarts the apiserver static pod
and the kubelet service, and running pods are unaffected:

```bash
# control-plane nodes
talosctl -n <cp-ip> patch machineconfig --patch-file deploy/talos/ate-feature-gates-controlplane.yaml

# worker nodes
talosctl -n <worker-ip> patch machineconfig --patch-file deploy/talos/ate-feature-gates-worker.yaml
```

Verify (expect `clustertrustbundles` and `podcertificaterequests` to appear):

```bash
kubectl api-resources --api-group=certificates.k8s.io
kubectl get clustertrustbundles
```

The cluster's PodSecurity admission defaults to `baseline` enforcement with only
`kube-system` exempt, which rejects Agent Substrate's `atelet` DaemonSet — it
mounts four hostPaths and pins `runAsUser: 0`. `deploy/ate/namespaces.yaml`
creates the namespaces with the labels they actually need:

```bash
kubectl apply -f deploy/ate/namespaces.yaml
```

- `ate-system` gets the privileged PSA labels, the same treatment
  `longhorn-system` and `monitoring` already get.
- `ax-system` deliberately does **not**: it holds only the ax control plane
  (`ax-server` + `ax-postgres`), which runs as ordinary containers with no
  hostPath, hostNetwork or extra capabilities. The sandboxes that do need
  privileges run as Substrate actors inside worker pods in `ate-system`.

`podcertificate-controller-system` and `otel-system` are created by the Substrate
installer itself and need no PSA labels.

For the full Substrate + ax bring-up — object store, the patches the upstream
manifests need on a non-GCP cluster, worker pools, and the ax control plane —
see [`ate/README.md`](ate/README.md). For the pre/post-upgrade checks and the
evidence an upgrade must produce, see [`ax/README.md`](ax/README.md).

## Troubleshooting

### Pod Security Admission (PSA)

If daemonset pods show 0/N ready or pods fail with `violates PodSecurity "baseline:latest"`,
the namespace needs privileged PSA labels:
```bash
kubectl label namespace <namespace> \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
```

### MetalLB Speakers Not Joining

MetalLB speakers use memberlist (port 7946) for leader election. If speakers show
`connection refused` errors on startup, restart the daemonset — this is a race condition
during initial deployment:
```bash
kubectl -n metallb-system rollout restart daemonset metallb-speaker
```

### Check Longhorn Status
```bash
kubectl -n longhorn-system get pods
kubectl -n longhorn-system get nodes.longhorn.io
```

### Check ArgoCD Applications
```bash
kubectl -n argocd get applications
```

### View ArgoCD Logs
```bash
kubectl -n argocd logs -l app.kubernetes.io/name=argocd-server
kubectl -n argocd logs -l app.kubernetes.io/name=argocd-application-controller
```

## TLS Certificates

cert-manager is deployed via ArgoCD and uses Let's Encrypt HTTP-01 challenges.

- **Staging issuer** (`letsencrypt-staging`): Active by default. Issues fake certs for testing — browsers will show warnings but the ACME flow is validated.
- **Production issuer** (`letsencrypt-prod`): Uncomment in `deploy/cert-manager/cluster-issuer.yaml` and update ingress annotations once staging is confirmed working.

All ingress resources use the `cert-manager.io/cluster-issuer` annotation to auto-provision TLS certificates.

### Domains

Point your own `@` and `*` A records at the static ingress IP. This public
reference deployment uses `example.com` as the placeholder base domain; a real
deployment supplies its own domain through a private values overlay (the live
hostnames are deliberately not committed here).

Service subdomains:
- `argocd.example.com` — ArgoCD
- `grafana.example.com` — Grafana
- `ha.example.com` — Home Assistant
- `litellm.example.com` — LiteLLM Proxy
- `pachd.example.com` — Pachyderm

## Next Steps

After bootstrap:
1. Verify staging certs are issued: `kubectl get certificates -A`
2. Switch to production Let's Encrypt once confirmed
3. Customize application configurations in their respective folders
4. Add more applications by creating new files in `deploy/argocd-apps/apps/`