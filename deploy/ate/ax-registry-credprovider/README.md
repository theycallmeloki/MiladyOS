# atelet private-registry pull credentials

Substrate `atelet` pulls task images with Substrate's own OCI cache. It does not
use the kubelet's containerd pull path, and the bare-cluster patch removes the
GKE credential-provider flags because Talos has no GKE paths. That makes task
pulls anonymous, which fails with `401 Unauthorized` for images in
`miladyosregistry.transparentlyrotatableproxy.site`.

This directory supplies a small static kubelet-style credential provider and the
atelet patch that installs it. `atelet` supports
`--image-credential-provider-config` and `--image-credential-provider-bin-dir`;
the provider reads the mounted `kaniko-registry-pull` dockerconfigjson and
returns Basic credentials for the matching registry.

## Install

1. Build and push the provider image with Kaniko and pin the digest:

   ```bash
   python3 deploy/kaniko/kaniko-submit.py \
     --context deploy/ate/ax-registry-credprovider \
     --image ax-images/ax-credprovider --tag v1 \
     --registry miladyosregistry.transparentlyrotatableproxy.site \
     --namespace sandman --name kb-ax-credprovider-v1 \
     --no-skip-if-exists
   ```

   Update the digest in `atelet-patch.yaml` if the build produces a new one.
   The current build is
   `ax-images/ax-credprovider@sha256:e5944f2d40a0600ca7c19e929ba00eb7f41b9787ad108f465b6cfd48dbd27898`.

2. Copy the registry pull secret into `ate-system` without printing it:

   ```bash
   kubectl -n ax-system get secret kaniko-registry-pull -o json |
     jq '{apiVersion:"v1",kind:"Secret",
          metadata:{name:"kaniko-registry-pull",namespace:"ate-system"},
          type:.type,data:.data}' |
     kubectl apply -f -
   ```

3. Apply the provider ConfigMap and patch the DaemonSet:

   ```bash
   kubectl apply -f deploy/ate/ax-registry-credprovider/configmap.yaml
   kubectl -n ate-system patch ds atelet --type=strategic \
     --patch-file=deploy/ate/ax-registry-credprovider/atelet-patch.yaml
   kubectl -n ate-system rollout status ds/atelet --timeout=180s
   ```

4. Confirm each running atelet logged
   `Loaded image credential providers ... providers=["local-registry"]`.

Re-apply the patch after any Substrate installer run that rewrites the atelet
DaemonSet. The init container copies the static provider into a shared emptyDir
so the distroless atelet image does not need a shell or libc.
