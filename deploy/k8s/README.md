# Deploying pi-runner on k3s

Sample manifests live in `deploy/k8s/pi-runner.yaml`. They are a **reference
only** — CI never applies them.

## 1. Create the Namespace

```bash
kubectl create namespace multica --dry-run=client -o yaml | kubectl apply -f -
```

## 2. Runtime config Secret

`runners/pi/entrypoint.sh` requires these two variables and refuses to start
without them.

```bash
kubectl -n multica create secret generic multica-runner \
  --from-literal=MULTICA_SERVER_URL=https://multica.example.com \
  --from-literal=MULTICA_WORKSPACE_SLUG=my-workspace
```

## 3. Multica PAT Secret (`/run/secrets/multica-pat`)

The daemon PAT is mounted as a file, never injected through `env`.

```bash
kubectl -n multica create secret generic multica-pat \
  --from-file=multica-pat=/path/to/pat.txt
```

The volume is mounted `readOnly` at `/run/secrets` with `defaultMode: 0440` so
uid/fsGroup `1000` can read it while it stays non-executable.

## 4. Image pull Secret for private GHCR

The GHCR package is private, so the kubelet needs credentials to pull it. This
is a **different token** from the Multica PAT.

```bash
kubectl -n multica create secret docker-registry ghcr-pull \
  --docker-server=ghcr.io \
  --docker-username=<github-user> \
  --docker-password=<PAT with read:packages>
```

The Deployment already references it:

```yaml
spec:
  imagePullSecrets:
    - name: ghcr-pull
```

### Two tokens, never interchangeable

| Token | Scope | Used for |
| --- | --- | --- |
| GitHub PAT | `read:packages` | kubelet pulling the private image |
| Multica PAT | multica daemon auth | `entrypoint.sh` login, mounted `/run/secrets/multica-pat` |

Never put either token in `env`, in the manifest, or in git.

GitHub Packages only accepts **classic** PATs for registry auth; fine-grained
tokens are rejected.

## 5. Image reference and tags

```
ghcr.io/maobui2907/multica-agent-runner/pi:<tag>
```

| Event | Tags |
| --- | --- |
| push `main` | `latest`, `main`, `sha-<short7>` |
| push tag `vX.Y.Z` | `vX.Y.Z`, `X.Y.Z`, `X.Y`, `sha-<short7>` |
| `workflow_dispatch` | `sha-<short7>` (`latest`/`main` only when run on `main`) |

A release tag never moves `latest`, so a cluster pinned to `latest` cannot jump
version just because a release was published.

Production should pin `sha-<short7>` or `vX.Y.Z`, never `latest`.

## 6. Apply and verify

```bash
kubectl apply -f deploy/k8s/pi-runner.yaml

kubectl -n multica get events --sort-by=.lastTimestamp | tail
kubectl -n multica logs -l app.kubernetes.io/name=multica-pi-runner -f
```

If the pod fails with `ImagePullBackOff`, the `ghcr-pull` secret is wrong or
missing `read:packages`. If it fails with `permission_denied` while *pushing*
from Actions, the package is not linked to the repository yet: open the
package's settings and enable "Inherit access from source repository".

## 7. Local checks

```bash
actionlint .github/workflows/build-pi-runner.yml
kubeconform -strict -summary deploy/k8s/pi-runner.yaml
```
