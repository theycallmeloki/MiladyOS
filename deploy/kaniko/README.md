# Build registry and Kaniko clients

Use `miladyosregistry.transparentlyrotatableproxy.site` over HTTPS. The registry
Service is internal. The previous plaintext MetalLB endpoint has been retired.
The Clive registry has separate credentials.

## Access

The private GitOps repository supplies namespace-bound SealedSecrets.
Install them before starting the registry or hook on a new cluster.

| Secret | Namespace | Use |
| --- | --- | --- |
| kaniko-registry-auth | sandman | bcrypt files for the nginx sidecar |
| kaniko-registry-pull | sandman, default, ax-system | GET and HEAD for image pulls and metadata |
| kaniko-registry-build | sandman | Writer access for trusted Kaniko builds |

New Kubernetes consumers need the pull secret in their own namespace and
`imagePullSecrets: [{name: kaniko-registry-pull}]` in their pod spec.
External runners such as Woodpecker need a registry credential configured
on the runner before they can pull private step images. Use a pull account
for that purpose. To populate a local Docker login without printing the
password, run the following from an authorized workstation.

```bash
REG=miladyosregistry.transparentlyrotatableproxy.site
kubectl -n sandman get secret kaniko-registry-pull \
  -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d |
  jq -er --arg reg "$REG" '.auths[$reg].password' |
  docker login "$REG" -u pull --password-stdin
```

Only trusted users should be allowed to create builds. The hook mounts
the build secret for sandman builds targeting the configured registry.
Keep explicit `spec.authSecret` for other registries. The submit client
uses read access for the existing-tag check and digest lookup. It needs
no writer password. Build pods execute user-provided Dockerfiles.

## Recovery and verification

The registry uses `sandman/kaniko-registry-data-v2` on longhorn-standard.
The registry backend listens on loopback. The authenticated proxy accepts
requests on port 5000. The hook and the submit helper can be rebuilt from
`Dockerfile.hook` and `Dockerfile.submit` in this directory. Restore those
images from a trusted external builder if the registry is empty.

Check the status of the registry, hook and a known image after changes.

```bash
kubectl -n sandman rollout status deploy/kaniko-registry
kubectl -n sandman rollout status deploy/kaniko-hook
kubectl get --raw /api/v1/namespaces/sandman/services/http:kaniko-hook:8090/proxy/healthz
curl -s -o /dev/null -w '%{http_code}\n' "https://$REG/v2/"
docker pull "$REG/kaniko-hook:3"
```

Expect `ok` from the hook, HTTP 401 from anonymous requests and a successful
authenticated pull. A pull-only credential must receive HTTP 401 on upload.
Keep an independent copy of image sources and backups of the registry.
