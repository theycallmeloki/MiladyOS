# Secret handling

Status: active policy for every manifest, image, ISO payload, CI workflow, and
document in this repository. Read together with
[`public-private-boundary.md`](public-private-boundary.md).

## The rule

A public manifest contains a **reference** to a Secret, never the value. Secret
values are injected at runtime by the cluster, from an operator-owned object,
and are never baked into an image, ISO, ConfigMap, Helm values file, example
file, test fixture, or CI log.

Concretely:

- A credential is stored in a Kubernetes `Secret` in the component's namespace.
  The repository may contain a `SealedSecret` (ciphertext) only when the
  operator has chosen to commit deployment state; plaintext `Secret` objects
  with non-empty `data`/`stringData` are forbidden.
- A workload reads it with `valueFrom.secretKeyRef` or `envFrom.secretRef`, or
  by mounting the Secret as a file. It must not read it from a ConfigMap, an
  image `ENV`, a command-line argument, or a public values file.
- An unauthenticated endpoint must not expose the Secret or a page rendered
  from it. A dashboard that shows private data requires authentication before
  any dashboard route is served.
- An operator-owned Secret that does not live in this repository is documented
  by **name, namespace, key, owner, and rotation procedure** only. Its value
  is created out of band with `kubeseal`, an external-secret operator, or the
  cluster's secret manager.

`$VAR`, `${VAR}`, `<placeholder>`, `change-me`, and `example.com` are
references/examples, not credentials. A commented-out example is still a
public artifact: never paste a real value into a comment.

## Scope and known residuals

This change secures the dashboard path (Grafana and the MiladyOS web
dashboard) and defines the reference model for LiteLLM and OMP. It is not a
declaration that every historical manifest in the repository already complies.
Pre-existing dev-only literals outside the dashboard path (for example the ax
development PostgreSQL Secret in `deploy/ax/ax-system.yaml` and the RustFS
development keys in `deploy/ate/rustfs.yaml`) remain component-owner debt and
must be migrated or replaced before those components are treated as production
services. The automated checker covers the monitoring and dashboard manifests,
not the whole `deploy/` tree.

## Current references

| Component | Namespace | Secret reference | Keys | Consumer | Owner of value |
| --- | --- | --- | --- | --- | --- |
| Grafana admin | `monitoring` | `grafana-admin` | `admin-user`, `admin-password` | `grafana.admin.existingSecret` | cluster operator |
| Grafana ingress | `monitoring` | `grafana-basic-auth` | `auth` (htpasswd) | nginx ingress `auth-secret` | cluster operator |
| Grafana GA4 | `monitoring` | `grafana-ga4` | `measurement-id` | `envValueFrom.secretKeyRef` | operator, sealed in repo |
| MiladyOS dashboard | `miladyos` | `miladyos-admin` | `username`, `password` | `MILADY_ADMIN_ID` / `MILADY_ADMIN_PASSWORD` `secretKeyRef` | cluster operator |
| LiteLLM gateway | deployment-specific | operator-owned Secret (for example `litellm-credentials`) | `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, provider keys | `envFrom.secretRef` / `secretKeyRef` | LLM platform operator |
| OMP dashboard | deployment-specific | operator-owned Secret (for example `omp-credentials`) | operator-defined | `envFrom.secretRef` / `secretKeyRef` | OMP operator |

For the MiladyOS dashboard, choose a `MILADY_ADMIN_PASSWORD` of at least 12
characters. `startup.sh` only honors it for FileBrowser provisioning when it is
12 characters or longer; shorter values silently fall back to the built-in
`miladymilady` file-browser password. The Secret is still the source of truth for
the application login, but the fallback would expose the file-browser surfaces.

The LiteLLM and OMP manifests are **not** in this public repository today. If
they are added, they must follow the same reference-only rule; the example
names above are placeholders, not committed objects. The current AX task
manifests (`deploy/ax/milady-improve.yaml`, `deploy/ax/sandman-mcp.yaml`) use
`${GEMINI_API_KEY}` as an apply-time substitution because ax's `Task.env` has no
`secretKeyRef`. That is a known exception with a known cost: the substituted
value lands in ax's Redis, so the operator must treat ax's Redis as a
secret-bearing store, apply with a restricted `envsubst`, and rotate the key
after the task. Prefer an ax API `secretKey` reference whenever the resource
supports one, as the `Model` resource already does.

## Approved injection patterns

```yaml
# Direct environment variable.
env:
  - name: MILADY_ADMIN_PASSWORD
    valueFrom:
      secretKeyRef:
        name: miladyos-admin
        key: password
```

```yaml
# Whole credential set.
envFrom:
  - secretRef:
      name: litellm-credentials
```

```yaml
# TLS material.
volumes:
  - name: tls
    secret:
      secretName: grafana-transparentlyrotatableproxy-site-tls
```

Do not use `value:`, `args:`, `command:`, `configMapKeyRef`, or a public
`values.yaml` field for a credential. Do not put a credential in a pod label,
annotation, container image layer, shell history, or startup log.

### MiladyOS dashboard rollout

`deploy/miladyos-self/miladyos-bluegreen.yaml` reads both admin variables from
`miladyos/miladyos-admin` (`username`, `password`). Create the Secret **before**
syncing the `miladyos-self` application, otherwise the pod stays in
`CreateContainerConfigError`. When migrating an existing deployment, keep the
username the cluster already uses (the prior manifest used `admin`); changing it
creates a second Forgejo/Woodpecker admin and leaves the old account active.

```bash
read -r  -p 'MiladyOS admin username: ' MILADY_ADMIN_USER
read -rs -p 'MiladyOS admin password (12+ chars): ' MILADY_ADMIN_PASSWORD; echo
test -n "$MILADY_ADMIN_USER" && test "${#MILADY_ADMIN_PASSWORD}" -ge 12

kubectl -n miladyos create secret generic miladyos-admin \
  --from-literal=username="$MILADY_ADMIN_USER" \
  --from-literal=password="$MILADY_ADMIN_PASSWORD" \
  --dry-run=client -o yaml \
  | kubeseal --controller-namespace kube-system \
      --controller-name sealed-secrets-controller --format yaml \
  | kubectl apply -f -

unset MILADY_ADMIN_PASSWORD
```

Then sync the app and confirm the env entries use `secretKeyRef` (no literal
value):

```bash
kubectl -n miladyos get deploy -o yaml | grep -A4 MILADY_ADMIN_PASSWORD
```

The command above prints only the manifest reference, not the Secret value.

## Rotation expectations

- Every secret reference has a named owner and a documented rotation command.
  The command takes the value from an interactive prompt, a secret manager, or
  a file readable only by the operator; it never prints the value.
- Rotate on a schedule set by the owner (at most 90 days for shared service
  credentials), on operator offboarding, and immediately on suspected
  exposure. Treat any value that reached a public artifact as compromised even
  if the artifact was later deleted.
- A rotation is complete only when the consumer is restarted or reloaded, the
  old credential is revoked where the backend supports revocation, and the
  Secret's key names (not values) are verified in the namespace.
- Restarting is not a rotation for a consumer that only initializes a user.
  Grafana's admin password is set on first initialization; Forgejo/Woodpecker
  create the admin on first boot. After changing `miladyos-admin` or
  `grafana-admin`, reset the live account in the backing service as well, or
  the old password remains valid.
- Sealed-secret ciphertext is deployment state. It may be committed only when
  the deployment model requires it; otherwise keep it in the private
  operations repository. Never rewrite history as a substitute for rotation.

## Readability expectations

- Kubernetes RBAC grants `get`/`list`/`watch` on Secrets only to namespace
  operators and the sealed-secrets controller. No application service account,
  CI job, or developer default role gets cluster-wide Secret read.
- Operators read a value only through a private terminal, only when needed for
  recovery or rotation. Never paste `kubectl get secret -o yaml`,
  `kubectl describe secret`, or a decoded value into an issue, PR, chat, CI
  log, or committed file.
- Dashboard and ingress access logs are retained. Authentication failures and
  successful authenticated requests are both logged, but never with the
  password or session token in the logged fields.
- A public endpoint may show a login page or a health response. It must not
  return dashboard JSON, datasource contents, environment dumps, or secret
  material before authentication.

## If a value leaks

Follow the escalation steps in
[`public-private-boundary.md`](public-private-boundary.md#if-material-leaks).
Rotate first, remove the working-tree occurrence in a reviewed commit second,
and record the incident in the private operations repository. Do not repeat
the value in the fix.
