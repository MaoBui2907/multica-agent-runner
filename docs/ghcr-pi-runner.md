# pi-runner image (GitHub Actions → GHCR)

Workflow: `.github/workflows/build-push-pi-runner.yaml`
Build context: `runners/pi` (Dockerfile + entrypoint.sh)
Base image: `node:22-bookworm-slim` (installs multica CLI + pi coding agent)

## Triggers

| Event | Resulting tags |
| --- | --- |
| push to `main` | `main`, `sha-<short>`, `latest` |
| tag `v*` (e.g. `v1.2.3`) | `1.2.3`, `1.2`, `sha-<short>` |
| `workflow_dispatch` | same as the ref it is dispatched on; optional `platforms` input |

`workflow_dispatch` accepts a `platforms` input (default `linux/amd64`) so an
arm64 build can be requested without editing the workflow.

## Image reference and tags

```
ghcr.io/maobui2907/multica-agent-runner/pi-runner:<tag>
```

The registry path is derived in-workflow as
`ghcr.io/${GITHUB_REPOSITORY,,}/pi-runner`, so it always follows the repo owner
and name (lowercased, required by OCI). Tags come from `docker/metadata-action`:

- branch name (`main`)
- `latest` (default branch only)
- `sha-<short>` for every build
- semver `X.Y.Z` and `X.Y` for `v*` tags

## Registry auth

`permissions: contents: read` + `packages: write`, login uses the built-in
`secrets.GITHUB_TOKEN` with `github.actor`. No PAT or long-lived secret is stored
in the repo. Package visibility follows the repo: **private** repo → private
package.

The build sets the `org.opencontainers.image.source` label, which makes GHCR link
the package to this repository on the first push. `GITHUB_TOKEN` may only push to
a package that is linked to the workflow's repository, so do not remove that
label. If a push still returns `permission_denied`, the package already exists
under this namespace but is linked to a different repository; link it once in
the package settings, then re-run.

## Pulling on k3s

The image is private, so the cluster needs an image pull secret. Pulling a private
GHCR package from outside Actions requires a **classic** PAT with `read:packages`
(fine-grained tokens do not work for GitHub Packages).

```bash
kubectl create namespace multica --dry-run=client -o yaml | kubectl apply -f -

kubectl -n multica create secret docker-registry ghcr-pull \
  --docker-server=ghcr.io \
  --docker-username=<github-user> \
  --docker-password=<classic PAT with read:packages>
```

Then reference it in the pod spec (`deploy/k8s/pi-runner.yaml` already does):

```yaml
spec:
  imagePullSecrets:
    - name: ghcr-pull
```

Verify from the node side:

```bash
kubectl -n multica get events --sort-by=.lastTimestamp | tail
kubectl -n multica describe pod -l app.kubernetes.io/name=multica-pi-runner
```

## Runtime configuration

The entrypoint requires `MULTICA_SERVER_URL` and `MULTICA_WORKSPACE_SLUG`, and
reads the multica PAT from `/run/secrets/multica-pat`. A sample manifest with
Secrets, pull secret and Deployment lives in `deploy/k8s/pi-runner.yaml`.
Replace every `replace-me` / `REPLACE_*` value out-of-band; do not commit real
credentials.

## Local checks

```bash
actionlint .github/workflows/build-push-pi-runner.yaml
kubeconform -strict -summary deploy/k8s/pi-runner.yaml
```

## Pinning

Deployments should pin either a semver tag or a `sha-<short>` tag rather than
`latest`, so a rebuild of `main` cannot change what k3s is running.
