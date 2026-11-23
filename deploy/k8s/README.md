# Deploying pi-runner on k3s

Sample manifests live in `deploy/k8s/pi-runner.yaml`. They are a **reference
only** — CI never applies them.

## 1. Create the Namespace

```bash
kubectl create namespace multica --dry-run=client -o yaml | kubectl apply -f -
```

## 2. Runtime config Secret

`runners/pi/entrypoint.sh` requires exactly **one** variable, `MULTICA_SERVER_URL`,
and refuses to start without it. Nothing else in the container is
workspace-specific.

**One runner serves every workspace the Multica PAT can see.** On start and
then every 30 minutes the daemon calls `ListWorkspaces`, registers a runtime for
each workspace it is not tracking yet, and drops the ones the PAT no longer
reaches. Inside a run the daemon has already exported `MULTICA_WORKSPACE_ID`, so
the CLI in that run is scoped correctly on its own. The container therefore
carries **no workspace slug and no default workspace** — neither in `env` nor in
the Secret.

```bash
kubectl -n multica create secret generic multica-runner \
  --from-literal=MULTICA_SERVER_URL=https://multica.example.com
```

Upgrading an existing cluster: the old `env` key is no longer read, so delete it
from the Secret while rolling out the new image.

### Choosing a workspace for a manual CLI command

A `kubectl exec` shell has no run context, so scope it explicitly — either the
flag or the env var works:

```bash
# workspace list spans every workspace the token can see — use it to find ids
kubectl -n multica exec -it deploy/multica-pi-runner -- multica workspace list

# then scope a workspace-scoped command explicitly, by flag…
kubectl -n multica exec -it deploy/multica-pi-runner -- \
  multica issue list --workspace-id <workspace-id>

# …or by env var
kubectl -n multica exec -it deploy/multica-pi-runner -- \
  env MULTICA_WORKSPACE_ID=<workspace-id> multica issue list
```

Inside an agent run you never need this: the daemon sets `MULTICA_WORKSPACE_ID`
from the task.

## 3. Git Secret (`/run/secrets/git/`)

Both tokens are mounted as files, never injected through `env`. The secret has
exactly two keys:

- `multica-pat` — multica daemon auth, read by `entrypoint.sh`.
- `github-token` — git push/PR, read by `git-credential-multica`.

```bash
kubectl -n multica create secret generic multica-git \
  --from-file=multica-pat=/path/to/pat.txt \
  --from-file=github-token=/path/to/github-token.txt
```

The volume is mounted `readOnly` at `/run/secrets/git` with `defaultMode: 0440`
so uid/fsGroup `1000` can read it while it stays non-executable. The paths must
match both scripts (`/run/secrets/git/multica-pat`,
`/run/secrets/git/github-token`).

## 3b. pi / pi-bolt

The image installs **pi-bolt** `bolt-v1.3.0` as a real binary under
`/usr/local/lib/pi-bolt`, with `/usr/local/bin/pi-bolt` and the alias
`/usr/local/bin/pi -> pi-bolt`. Nothing is installed under `$HOME`, so the
image survives `HOME` being unset or masked.

Hard constraint: **never mount a volume over `/home/agent`** (or any path under
it). That was the original failure mode: it hid the `$HOME`-dependent `pi`
symlink chain and produced `[entrypoint] pi=MISSING`. The image also no longer
depends on that chain, but masking `$HOME` still breaks the daemon workspace
under `/home/agent/workspaces`.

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
| GitHub token | repo scope | `git-credential-multica`, mounted `/run/secrets/git/github-token` |
| Multica PAT | multica daemon auth | `entrypoint.sh` login, mounted `/run/secrets/git/multica-pat` |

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

No docker and no root needed for the entrypoint behaviour test:

```bash
bash -n runners/pi/entrypoint.sh
bash runners/pi/tests/entrypoint_test.sh   # 4 behaviour cases, stubs only
shellcheck runners/pi/entrypoint.sh
actionlint .github/workflows/build-pi-runner.yml
kubeconform -strict -summary deploy/k8s/pi-runner.yaml
```

The `entrypoint-contract` job in `build-pi-runner.yml` runs the same test on
every push to `main`, on a `v*` tag, and on `workflow_dispatch` — a push to a
feature branch does not start the workflow. The `build` job declares
`needs: entrypoint-contract`, so a change that silently re-introduces a
required startup dependency fails CI before any image is built or pushed,
release tags included.
