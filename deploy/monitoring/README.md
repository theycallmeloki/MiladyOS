# Monitoring stack: Grafana access and secret references

This directory contains the public Helm values for the `monitoring` Argo CD
application (`kube-prometheus-stack` 56.6.2, Grafana chart 7.3.x). The
`deploy/monitoring-config` application owns the namespace-scoped supporting
objects (PVCs/PVs and the `grafana-ga4` SealedSecret).

Grafana fronts private investor dashboards. It is deliberately **fail-closed**:
there is no anonymous access and no credential in this public repository.

## Access model

A request to Grafana must pass two independent gates:

1. **nginx basic auth** on the ingress. The Secret is `monitoring/grafana-basic-auth`
   and must contain an htpasswd file under the key `auth`. The annotation
   `nginx.ingress.kubernetes.io/auth-secret-type: auth-file` selects that key.
2. **Grafana login**. Anonymous access is disabled in
   `kube-prometheus-stack-values.yaml`; the login form is enabled. The admin
   user and password come from `monitoring/grafana-admin` keys `admin-user`
   and `admin-password` via the chart's `grafana.admin.existingSecret`.

A missing or unreadable `grafana-admin` Secret leaves the Grafana pod in
`CreateContainerConfigError`. A missing `grafana-basic-auth` Secret makes the
ingress return 503. Neither case falls back to a default credential.

The ingress also sets `enable-access-log: "true"` and `force-ssl-redirect:
"true"`. TLS is issued by cert-manager; the `tls.secretName` must be derived
from the current `.site` host. Do not copy a retired `.me` secret name when
changing hosts.

## Required operator-owned Secrets

| Secret | Namespace | Keys | Consumer |
| --- | --- | --- | --- |
| `grafana-admin` | `monitoring` | `admin-user`, `admin-password` | Grafana chart admin initialization |
| `grafana-basic-auth` | `monitoring` | `auth` (htpasswd file) | nginx ingress basic auth |
| `grafana-ga4` | `monitoring` | `measurement-id` | Grafana GA4 frontend (already sealed in this repo) |

Only the last one has a SealedSecret checked in. The two access credentials are
created by the operator with `kubeseal` and applied directly (or stored in the
private operations repository). **Do not add their plaintext or ciphertext to
this public repository.** Sealed-secret ciphertext is environment-specific
deployment state, not a public example.

## Create the access Secrets (no values printed)

Run these from a trusted workstation with cluster access. The commands read
credentials from environment variables so they do not appear in shell history,
and pipe the unsealed YAML straight into `kubeseal` and `kubectl`; no plaintext
file is written.

Sealed Secrets controller coordinates used by the existing manifests:

```text
controller namespace: kube-system
controller name:      sealed-secrets-controller
```

### 1. Grafana admin

```bash
read -r  -p 'Grafana admin username: ' GRAFANA_ADMIN_USER
read -rs -p 'Grafana admin password: ' GRAFANA_ADMIN_PASSWORD; echo
test -n "$GRAFANA_ADMIN_USER" && test -n "$GRAFANA_ADMIN_PASSWORD"

kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user="$GRAFANA_ADMIN_USER" \
  --from-literal=admin-password="$GRAFANA_ADMIN_PASSWORD" \
  --dry-run=client -o yaml \
  | kubeseal --controller-namespace kube-system \
      --controller-name sealed-secrets-controller --format yaml \
  | kubectl apply -f -

unset GRAFANA_ADMIN_PASSWORD
```

### 2. Ingress basic auth

`htpasswd` comes from `apache2-utils`/`httpd-tools`. Use a distinct username and
a generated password; do not reuse the Grafana admin credential.

```bash
read -r  -p 'Ingress basic-auth username: ' GRAFANA_BASIC_USER
read -rs -p 'Ingress basic-auth password: ' GRAFANA_BASIC_PASSWORD; echo
test -n "$GRAFANA_BASIC_USER" && test -n "$GRAFANA_BASIC_PASSWORD"

HTPASSWD="$(htpasswd -nbB "$GRAFANA_BASIC_USER" "$GRAFANA_BASIC_PASSWORD")"
kubectl -n monitoring create secret generic grafana-basic-auth \
  --from-literal=auth="$HTPASSWD" \
  --dry-run=client -o yaml \
  | kubeseal --controller-namespace kube-system \
      --controller-name sealed-secrets-controller --format yaml \
  | kubectl apply -f -

unset HTPASSWD GRAFANA_BASIC_PASSWORD
```

Verify only the **key names**, never the values:

```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data}' | jq -r 'keys[]'
kubectl -n monitoring get secret grafana-basic-auth -o jsonpath='{.data}' | jq -r 'keys[]'
```

Create the Secrets **before** syncing the `monitoring` Argo CD application.

## Rollout

1. Create both Secrets as above (and confirm `grafana-ga4` already exists).
2. Sync the `monitoring-config` application; it owns the PVCs/PVs and the GA4
   SealedSecret.
3. Sync `monitoring`. The Grafana pod should start, and cert-manager should
   issue a Certificate for the ingress `tls` entry.
4. **Migrate an existing stock admin password.** The chart initializes the admin
   user; it does not rewrite an admin row that already exists in Grafana's
   SQLite database. If this Grafana previously ran with the stock `admin`
   password, reset the live password to the same value now stored in
   `grafana-admin` (stdin keeps it out of the process list and logs):

   ```bash
   kubectl -n monitoring get secret grafana-admin \
     -o go-template='{{.data.admin-password | base64decode}}' \
     | kubectl -n monitoring exec -i deploy/monitoring-grafana -- \
         grafana-cli admin reset-admin-password --password-from-stdin
   ```

   This is the one-time migration; do not skip it just because the pod is
   healthy.
5. Watch the rollout and certificate:

   ```bash
   kubectl -n monitoring rollout status deploy/monitoring-grafana
   kubectl -n monitoring get certificate
   kubectl -n monitoring get ingress monitoring-grafana \
     -o jsonpath='{.spec.tls[0].secretName}{"\n"}'
   ```

6. Keep the retired `grafana-transparentlyrotatableproxy-me-tls` Secret until
   the new `.site` Certificate is `READY=True`; then delete it with the
   maintainer's approval.
7. Verify the ingress is fail-closed without credentials:

   ```bash
   curl -sS -o /dev/null -w '%{http_code}\n' "https://$GRAFANA_HOST/"
   # 401 from nginx basic auth
   ```

8. Verify Grafana itself has no anonymous session. Port-forward and call a
   user API; `401` means anonymous access is off:

   ```bash
   kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
   curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3000/api/search
   # 401
   ```

9. Confirm requests are logged:

   ```bash
   kubectl -n ingress-nginx logs -l app.kubernetes.io/component=controller \
     --tail=200 | grep -F "$GRAFANA_HOST"
   ```

   Successful and failed requests should appear with the client address,
   timestamp, request, status, and basic-auth user. Ship the ingress logs to
   Loki/Promtail and retain them according to the operator's retention policy.

## Rotation and readability

- **Grafana admin password:** the chart's `admin-password` only initializes the
  admin user. After rotating the Secret, reset the live password with the
  `--password-from-stdin` command in step 4 and restart the pod so a future
  reinitialization uses the same value. Do not pass the password as a command
  argument or paste it on a shared command line.
- **Ingress basic auth:** re-run the creation command with a new password and
  the same username. ingress-nginx watches the Secret and reloads without a
  pod restart. Rotate on offboarding or suspected exposure.
- **GA4 measurement ID:** reseal `grafana-ga4`, restart Grafana, and update the
  private analytics property if the old ID is compromised.
- **Readability:** Kubernetes RBAC remains the final control. `get`/`list` on
  Secrets is limited to namespace operators and the sealed-secrets controller;
  no workload or CI identity gets cluster-wide Secret read. Never paste
  `kubectl get secret -o yaml`, `kubectl describe secret`, or decoded values into
  an issue, PR, chat, or CI log. Use a private terminal and the private
  operations repository for recovery material.
- See [`docs/security/secret-handling.md`](../../docs/security/secret-handling.md)
  for the repository-wide rule and the LiteLLM/OMP/dashboard credential model.

## Validation

The repository check parses every YAML file in `deploy/monitoring` and
`deploy/monitoring-config`, rejects anonymous Grafana access and plaintext
`adminPassword`, verifies the Secret references, checks that TLS hosts and
secret names agree, and requires access logging:

```bash
./scripts/check-monitoring-security.sh
```

This is a manifest/static check. It does not deploy, rotate a Secret, or contact
a cluster.
