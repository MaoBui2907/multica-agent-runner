# Deploying pi-runner on k3s

Two manifests live in `deploy/k8s/`, both **reference only** — CI never applies
them:

| File | Object | Dùng khi nào |
| --- | --- | --- |
| `pi-runner-statefulset.yaml` | StatefulSet `multica-agent`, **3 replicas**, one Longhorn PVC per ordinal, 3 subPath mounts, ConfigMap `pi-models` | **Đây là object production đang chạy** (`multica-agent-0/1/2`). Đọc/ soát file này trước khi tin bất cứ điều gì về hình dạng workload. |
| `pi-runner.yaml` | Deployment `multica-pi-runner`, 1 replica, no PVC | Dựng một runner đơn lẻ bằng tay. Không phải hình dạng production. |

Section nào nói "giá trị production" thì ý là file StatefulSet. Trước HYP-320
repo chỉ có Deployment, nên "manifest trong git" và "thứ đang chạy" là hai
object khác nhau — đó là drift khiến lỗi quyền dưới đây không thể review bằng PR
(xem §11).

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

Hard constraint: **never mount a volume over `/home/agent` itself** (the `$HOME`
directory). That was the original failure mode: it hid the `$HOME`-dependent `pi`
symlink chain and produced `[entrypoint] pi=MISSING`, and it masks the daemon
workspace. Mounting a volume *under* `$HOME` is different and is what production
does: `pi-runner-statefulset.yaml` mounts three subPaths of one PVC at
`/home/agent/.pi`, `/home/agent/.multica`, `/home/agent/workspaces`.

SubPath mounts have one trap, and it is the root cause of HYP-319 (§11):
`fsGroup` only applies to the **volume root**, and the kubelet creates any
missing parent directory of a **file mount** as `root:root 0755`. So never mount
anything — ConfigMap, Secret, PVC — **inside** `/home/agent/.pi/agent`; `pi` must
be able to `mkdir` its lockfile there. `entrypoint.sh` creates that directory as
uid 1000 and verifies it is writable before the daemon starts.

## 3c. Agent env file (`/run/secrets/env/runner.env`)

Optional. `entrypoint.sh` sources `$RUNNER_ENV_FILE` (default
`/run/secrets/env/runner.env`) with `set -a` before the daemon starts, so the
daemon inherits those variables and passes them to every agent run. Compose's
`env_file:` reads the same file, no code involved.

```bash
chmod 600 ./runner.env
kubectl -n multica create secret generic runner-env \
  --from-file=runner.env=./runner.env
shred -u ./runner.env   # or rm -f
```

Mount it `readOnly` at `/run/secrets/env` with `defaultMode: 0440` (fsGroup
`1000` reads it); see the volume in `pi-runner.yaml`, and apply the same mount to
the **live** workload per §6 — this file is only the reference. A missing Secret
keeps the pod in `ContainerCreating`, while a missing *file* inside an existing
mount only logs a WARN and the container starts normally. A **syntax error** in
this file is fatal, though: it is `source`d under `set -e`, so one bad quote
kills the whole container (not just that variable). Run `bash -n ./runner.env`
before creating the Secret.

**Rotate:** editing the Secret does **not** reach a running container — the env
is read once, at process start. You must `kubectl -n multica rollout restart`
the workload, and that kills every task currently running on the pod. Pick a
quiet window.

**Scope:** the variables are visible to **every agent on the pod**. Creds that
belong to one agent go through `multica agent env set` instead (agent env is
appended after the container env, so it wins on name clashes). Also note that
keys starting with `MULTICA_` never reach the agent process — the daemon strips
them and rebuilds its own — so do not name agent creds `MULTICA_*`.

**Never** put `GITHUB_TOKEN` or the Multica PAT in this file. The
git credential helper and the `gh` wrapper read the **file**
`/run/secrets/git/github-token`; a `GITHUB_TOKEN` in the env file makes section 3
take the `GITHUB_TOKEN` branch only, with no token file to fall back on when you
rotate. Keep the file pattern.

## 3d. Infisical: sync the env file instead of writing it by hand

§3c above describes the Secret. This section describes where its content can
come from: the **Infisical Kubernetes Operator** keeps Secret `runner-env` in
sync with a folder in Infisical. It is **Mức 1** of HYP-206.

Manifest: `deploy/k8s/infisical-runner-env.yaml` (reference, CI never applies
it). Static contract: `bash deploy/k8s/tests/infisical_manifest_test.sh`.

### Luồng sync

```
Infisical (project/env/folder)
  → Infisical Operator (in-cluster, watches the CRs)
    → Secret multica/runner-env  key runner.env
      → volume mount  /run/secrets/env   (pi-runner.yaml, HYP-108)
        → entrypoint.sh sources it with set -a
          → `multica daemon start` inherits it
            → every agent run on that pod sees those variables
```

Nothing in the image or in `runners/pi/` changes. The operator only produces the
Secret that §3c already mounts; if the mount is missing, sync succeeds and no
agent sees anything.

### Cài operator (pinned)

CRDs and the ClusterRole/RBAC belong to the **operator**, not to this repo — do
not copy them here, or an upgrade becomes a manual merge.

```bash
# Helm is the supported install route: the chart ships eight CRDs
# (installCRDs: true by default), including the three v1beta1 kinds this
# manifest uses, and pins the operator image.
helm repo add infisical \
  'https://dl.cloudsmith.io/public/infisical/helm-charts/helm/charts/'
helm repo update
helm upgrade --install infisical-secrets-operator infisical/secrets-operator \
  --namespace infisical --create-namespace \
  --version 0.11.19
```

`--version 0.11.19` is the **chart** version and has no `v` (its `appVersion` is
`v0.11.19`, i.e. the operator tag). `helm search repo infisical/secrets-operator
--versions` confirms it: chart `0.11.19` → image
`infisical/kubernetes-operator:v0.11.19`.

Of the chart's eight CRDs, four are v1beta1 (`infisicalconnections`,
`infisicalauths`, `infisicalstaticsecrets`, `infisicalstaticsecretpushes`) and
four are still v1alpha1 — only the v1beta1 ones matter here.

**Do not install from `kubectl-install/install-secrets-operator.yaml`.** At this
tag that bundle only ships three CRDs, all `v1alpha1`
(`infisicalsecrets`, `infisicaldynamicsecrets`, `infisicalpushsecrets`) — none of
the three kinds this manifest needs — and it pins
`image: infisical/kubernetes-operator:latest`, undoing the version pin. Applying
the CRs from `infisical-runner-env.yaml` against it fails with
`no matches for kind "InfisicalConnection"`.

If your GitOps tool installs the operator itself and you only need the CRDs, the
v1beta1 definitions are at `config/crd/bases/` in the operator repo:

```bash
BASE=https://raw.githubusercontent.com/Infisical/kubernetes-operator/infisical-k8-operator/v0.11.19/config/crd/bases
kubectl apply -f "$BASE/secrets.infisical.com_infisicalconnections.yaml" \
              -f "$BASE/secrets.infisical.com_infisicalauths.yaml" \
              -f "$BASE/secrets.infisical.com_infisicalstaticsecrets.yaml"
```

Repo is `Infisical/kubernetes-operator` (not `infisical-k8-operator`, which is
only the tag prefix). The chart's ClusterRole/ClusterRoleBinding and its
`Role`/`RoleBinding` are installed by Helm — they belong to the operator, not to
this repo. The ClusterRole is needed because the operator watches CRs in
`multica` while living in `infisical`.

### Credentials cho operator (out-of-band, không vào git)

Universal auth keeps a static client secret in a k8s Secret. Create it yourself;
the manifest only *references* it, and a test asserts the manifest never declares
a Secret of its own:

```bash
kubectl -n multica create secret generic infisical-universal-auth \
  --from-literal=clientId=<universal-auth-client-id> \
  --from-literal=clientSecret=<universal-auth-client-secret>
```

Then fill the placeholders in `infisical-runner-env.yaml` — `spec.address`,
`spec.sources[0].projectId`/`environmentSlug`/`secretPath` — and apply the three
CRs. Confirm the operator actually wrote the Secret before blaming the mount:

```bash
# CR reconciled? status.conditions says Synced/Ready, otherwise it names the error.
kubectl -n multica get infisicalstaticsecret runner-env \
  -o jsonpath='{.status}{ "\n" }'

# Secret produced? Print KEY NAMES ONLY — never the values.
kubectl -n multica get secret runner-env \
  -o jsonpath='{.data.runner\.env}' | base64 -d | cut -d= -f1

# Non-empty? Byte count only, still no values.
kubectl -n multica get secret runner-env \
  -o jsonpath='{.data.runner\.env}' | base64 -d | wc -c
```

**Never `-o jsonpath='{.data}'`** on this Secret. `.data` is the base64 of every
key, so printing it puts all the creds one `base64 -d` away from the terminal
scrollback, the CI log, and any screenshot pasted into an issue. Same rule as the
verification recipe below: names and lengths are safe, contents are not.

### Rotate

1. Edit the value in Infisical.
2. Wait up to `syncOptions.refreshInterval` (**60s** in the reference manifest)
   for the operator to rewrite Secret `runner-env`.
3. `kubectl -n multica rollout restart statefulset/multica-agent` (verify the
   workload name per §6 — production is `multica-agent-0/1/2`).

**Step 3 kills every task currently running on that pod.** The env file is
sourced once, at container start; a Secret update alone reaches no running
process. Pick a quiet window, or accept losing in-flight tasks.

No git change, no image rebuild, no new tag — that is the whole point of Mức 1.
If you would rather not remember step 3, put
`secrets.infisical.com/auto-reload: "true"` in the workload's own `metadata`
(not the pod template — the reconciler reads `statefulSet.Annotations`, so a
pod-template annotation does nothing) and the operator patches the pod template
when the Secret's etag changes. It only fires for a workload that actually
mounts the Secret. Same blast radius: an auto-reload is still a rollout that
kills running tasks, just without you typing the command.

### Giới hạn — đừng đọc thành "agent không thấy secret"

- **Mọi agent trên pod đều đọc được** các biến này. Đó là toàn bộ mô hình bảo
  mật của Mức 1: một pod = một tập creds = mọi run trên pod đó.
- Agent chạy shell trong pod, nên secret nào **dùng được** thì **đọc được**.
  Ba mức của HYP-206 khác nhau ở nguồn sự thật, thời gian sống, ai cấp/thu hồi —
  **không** phải ở "ẩn với model". Không hứa điều ngược lại.
- Muốn tách creds theo agent → `multica agent env set` (agent env append sau
  container env nên thắng khi trùng tên), hoặc Mức 2 bên dưới.

### Ràng buộc giá trị

- **Một dòng mỗi giá trị.** Multi-line không hỗ trợ: nó làm hỏng file env cho
  *mọi* biến trong file, và file được `source` dưới `set -e` nên container chết.
- **`MULTICA_*` bị template loại** (`if not (hasPrefix "MULTICA_" $k)`). Đây là
  guard trong code, không chỉ là lời khuyên: daemon strip `MULTICA_*` rồi dựng
  lại token/workspace của chính nó, nên key từ nguồn ngoài sẽ làm mọi lệnh
  `multica` trong run fail.
- **PAT GitHub và Multica PAT không đi đường này.** Chúng giữ đường file
  `/run/secrets/git/*` (§3, §3c) để rotate không cần restart pod.
- **Không dùng `ConfigMap`** cho secret — target luôn `kind: Secret`, và test
  assert không có `kind: ConfigMap` trong manifest.

### Self-host

- `spec.address` phải trỏ instance self-hosted của bạn (`https://infisical.example.com`
  là placeholder). Trỏ nhầm về `https://app.infisical.com` là gửi creds của agent
  lên US Cloud — test chặn đúng trường hợp này.
- Cần **≥ v0.116.0** nếu bạn muốn mask / describe-only ở phía Infisical.
- **kubernetes auth** (không lưu client secret tĩnh) chỉ dùng được khi Infisical
  gọi được API server của cluster để token-review (CA + endpoint). Instance nằm
  ngoài cluster thường không gọi được ⇒ dùng universal auth, kém hơn vì client
  secret tĩnh nằm trong một k8s Secret. Block comment cuối
  `infisical-runner-env.yaml` có sẵn biến thể `method: kubernetes` để copy.

### Ba mức của HYP-206

| Mức | Trạng thái | Cách làm | Điều kiện để đáng làm |
| --- | --- | --- | --- |
| **1** — sync vào Secret, mọi agent trên pod dùng chung | **đã làm** (§3d này) | Operator → Secret `runner-env` → mount → entrypoint `source` | — |
| **2** — per-agent scope qua runtime profile + Infisical CLI | **chưa làm** | wrapper `infisical secrets-manager run --projectId <p> --env <e> --path <f> -- pi "$@"`, rồi `multica runtime profile create --command-name infisical-pi --protocol-family pi`; mỗi nhóm agent một machine identity scope hẹp | ≥2 agent cần creds **khác nhau**, hoặc cần revoke theo từng agent, hoặc cần TTL ngắn. Chi phí: bake Infisical CLI vào image (rebuild + tag + contract test) và `INFISICAL_DOMAIN` **bắt buộc** cho self-host, nếu không CLI đi US Cloud và fail khó hiểu |
| **3** — agent không bao giờ thấy giá trị | **chưa làm** | creds dạng *account* (DB/SSH/Kubernetes/cloud) qua Infisical PAM gateway (máy chỉ thấy localhost proxy), hoặc dynamic secret TTL ngắn | Chỉ đúng cho creds dạng account hoặc dynamic secret. **Không** có cho API key tuỳ ý ⇒ đừng hứa |

Mức 2 và 3 không phải "làm sau cho đẹp": chúng chỉ đáng khi điều kiện ở cột
cuối đúng. Với 3 pod / 1 người dùng, Mức 1 là mức rẻ nhất giải quyết được nhu
cầu thật (nguồn sự thật duy nhất, rotate không sửa git).

### Chứng minh trên runner thật (không in giá trị)

Chỉ in `ok`/`missing`. **Không** `echo $VAR`, **không** `env | grep` — log của
pod và comment của issue là nơi secret hay rò nhất.

```bash
# 1. restart để nhận Secret mới (tên workload thật: §6)
kubectl -n multica rollout restart statefulset/multica-agent
kubectl -n multica rollout status  statefulset/multica-agent

# 2. biến có mặt trong env của tiến trình trên pod hay không — chỉ in ok/missing
kubectl -n multica exec multica-agent-0 -- sh -c \
  'test -n "${MY_AGENT_API_KEY:-}" && echo ok || echo missing'
```

`ok` = operator + mount + entrypoint đều đúng. `missing` = chia ba: Secret chưa
có key đó (`kubectl -n multica get secret runner-env`), mount thiếu (§6), hoặc
pod chưa restart sau khi Secret đổi.

Để chứng minh *rotate* chứ không chỉ *có mặt*: đổi giá trị trong Infisical, chờ
> `refreshInterval`, `rollout restart` lại, rồi chạy lại lệnh trên. Không có
bước đổi giá trị thì bạn mới chỉ chứng minh sync một lần.

## 3e. `pi-models`: model config (`models.json`, `settings.json`)

Optional. Production keeps pi's model config in a ConfigMap named `pi-models`
with two keys, `models.json` and `settings.json`. The StatefulSet mounts it at
**`/run/pi-models`**, `readOnly`, and `entrypoint.sh` copies both files into
`$HOME/.pi/agent` before the daemon starts.

```bash
kubectl -n multica create configmap pi-models \
  --from-file=models.json=./models.json \
  --from-file=settings.json=./settings.json
```

Mount it `readOnly` at `/run/pi-models` — **never at `/home/agent/.pi/agent`**.
That path is the HYP-319 bug: a file mount there makes the kubelet create the
directory as `root:root 0755`, and `pi` (uid 1000) can no longer `mkdir` its
lockfile. See §11.

Behaviour and limits:

- **Missing mount** (no ConfigMap, `optional: true`): `WARN: pi_models /run/pi-models
  không có — dùng model config sẵn trong image` and the container starts anyway.
  The contract "`MULTICA_SERVER_URL` + PAT is enough to start" holds.
- **Present**: the log says `pi_models       = /run/pi-models (2 file(s) →
  /home/agent/.pi/agent)`. The copies belong to uid 1000 and are `chmod u+w`,
  so pi can rewrite them; a `readOnly` ConfigMap mount could not be written.
- **Changed ConfigMap**: kubelet updates the mounted files, but the **copy** in
  `$HOME` is made once, at container start. A `rollout restart` is needed — and
  that kills running tasks. Pick a quiet window.
- Override the source path with `PI_MODELS_DIR` if you mount the ConfigMap
  somewhere else; the entrypoint and the manifest must agree (a static test
  asserts the default does).

### 3e-1. Classifier models (`classifiers.json`) — HYP-389

Optional, and independent of the two files above. A **classifier** (System One
`/v1/systemone`: jev, clef-flash) answers typed questions about JSON state —
`pass`/`rework`, `bool`, `score` — instead of chatting. Pi only reads classifiers
from an extension, never from `models.json`, so this feature is two halves:

| Half | Where it lives | Who changes it |
| --- | --- | --- |
| engine (`router-classifier.ts`) | **in the image**, `/usr/local/lib/pi-runner/pi-extensions/`; `entrypoint.sh` copies it to `$HOME/.pi/agent/extensions/` | a PR in this repo |
| config (`classifiers.json`) | **ConfigMap** `pi-models`, key `classifiers.json` | you, by editing JSON |

Adding, removing or repricing a model is therefore a ConfigMap edit plus a
`rollout restart` — **no image rebuild**. The extension is deliberately outside
`$HOME` in the image: `/home/agent/.pi` is a subPath of the PVC, so an image file
placed there would be shadowed by the volume.

The directory holding the engine must stay **traversable** (`0755`):
`COPY --chmod=<X> <dir>/ <dst>/` applies `<X>` to the directory itself too, and a
`0644` directory loses the search bit, so the entrypoint's `[ -f … ]` check fails
for every file and the engine is silently never installed. `image_contract_test.sh`
asserts this statically (no docker needed) and again as uid 1000 on the built
image — that is the bug the first CI run of this feature caught.

**1. Add the key to the ConfigMap.** Start from
[`runners/pi/classifiers.example.json`](../../runners/pi/classifiers.example.json)
(it is a sample, not production config):

```bash
kubectl -n multica create configmap pi-models \
  --from-file=models.json=./models.json \
  --from-file=settings.json=./settings.json \
  --from-file=classifiers.json=./classifiers.json \
  --dry-run=client -o yaml | kubectl apply -f -
```

Rules the engine enforces, and the warnings it prints when you break them:

- `providers.<name>.baseUrl` is required; `endpoint` defaults to `/systemone`.
- `apiKey` must be an env reference (`"$ROUTER_API_KEY"`), never a literal key.
  The value is resolved **at call time** from the runner env file (§3c), so
  rotating it needs no rebuild — only a pod restart.
- Every `models[]` entry needs `id`, `contextWindow` and `cost.input`/`cost.output`.
  A model missing one is skipped on its own, with a WARN; the other models still
  register.
- The `id` keeps its provider prefix (`openrouter/typesafe/jev-1.14`). The router
  picks credentials by prefix: `typesafe/jev-1.14` answers
  `400 No credentials for provider: typesafe`.
- A provider must **not** be named `openrouter`: Pi would strip that prefix from
  the model id. Such a provider is refused with a WARN.
- `wire.questionTypeMap` / `wire.answerTypeMap` translate Pi's question/answer
  types to the service's. `bool → noul` is **required** for System One; without
  it the service answers `400 invalid_union`. Omit `wire` for a passthrough.
- `.ts`/JSON syntax errors, a missing `providers` object or a broken provider do
  not stop the container: each is a WARN in the log and the rest keeps working.

**2. `settings.json` needs codemode.** `classifiers.json` only makes models
*exist*; the agent reaches them through the `codemode` tool, which is off by
default:

```json
{ "defaultTools": ["+codemode"] }
```

Without it the feature is silently absent, so the entrypoint logs
`WARN: classifiers.json đã cài nhưng settings.json THIẾU "defaultTools": ["+codemode"]`.
That WARN is the whole diagnosis — fix the `settings.json` key in the same
ConfigMap.

**3. Credential.** Put the key `ROUTER_API_KEY` in the runner env file (§3c) so
it reaches every run on the pod. The extension never logs it, never writes it, and
redacts anything that looks like a bearer token before logging an error.

**4. Restart.** The copies in `$HOME` are made once at container start:

```bash
kubectl -n multica rollout restart statefulset/multica-agent   # kills running tasks
```

**Verify** (log lines, no secrets in them):

```
[entrypoint] pi_extensions   = /usr/local/lib/pi-runner/pi-extensions (1 file(s) → /home/agent/.pi/agent/extensions)
[entrypoint] pi_models       = /run/pi-models (3 file(s) → /home/agent/.pi/agent)
[router-classifier] registered provider "router-classifier" api="router-classifier-systemone" models=[openrouter/typesafe/jev-1.14] → https://router.maobui.com/v1/systemone
```

A live smoke test from inside the pod (the only proof the router accepts the
credential and the wire mapping; CI cannot do this, it has no key):

```bash
kubectl -n multica exec -it multica-agent-0 -- bash -lc \
  'pi -e /home/agent/.pi/agent/extensions/router-classifier.ts --list-models >/dev/null && echo engine-ok'
```

Then run one real classify from a `codemode` script in a session:
`models.getModelOfType("classifier", "router-classifier", "openrouter/typesafe/jev-1.14")`
and check `stopReason === "stop"` — `classify()` does **not** throw on failure, it
returns `stopReason: "error"` with empty `answers`, so a caller that ignores
`stopReason` silently loses the decision.

Limits worth remembering: a classifier cannot replace `agent.model` (no tool
calls, no multi-step); it is cheap per call but **not per character** — the state
is truncated to `PI_CLASSIFIER_MAX_STATE_CHARS` (default 16000) because 300k
characters costs about $0.0063, more than a chat turn; and `clef-flash` is cheaper
but was measured letting a hardcoded-API-key diff through 8/8 times — use jev for
any gate.

**Rollback** (feature off, runtime unaffected):

```bash
# 1. drop the key (the engine then registers nothing and logs one WARN)
kubectl -n multica patch configmap pi-models --type=json \
  -p '[{"op":"remove","path":"/data/classifiers.json"}]'
# 2. restart so the copies in $HOME disappear
kubectl -n multica rollout restart statefulset/multica-agent
```

Or roll back the image (`git revert <sha>` + the previous tag, §5) — the
pre-HYP-389 image simply never copies the extension. Neither step requires
removing `models.json`, `settings.json`, or `defaultTools: ["+codemode"]`: leaving
codemode enabled with no classifier config does nothing.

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
| GitHub token (shared) | repo scope | `gh` wrapper (`/usr/local/bin/gh` → reads the same `/run/secrets/git/github-token` at call time) |
| Multica PAT | multica daemon auth | `entrypoint.sh` login, mounted `/run/secrets/git/multica-pat` |

Two clarifications on the `gh` row: `gh` is installed as a pinned, checksum-verified
release binary at `/usr/local/bin/gh-real`; `/usr/local/bin/gh` is a wrapper that
reads `/run/secrets/git/github-token` into `GH_TOKEN` at call time and `exec`s
`gh-real`. The token never enters `env` of the daemon, never lands in
`~/.config/gh/hosts.yml` (no `gh auth login`), and is never written to logs.
Missing/empty secret → the wrapper prints a clear error and exits non-zero.
`gh auth status` output goes to the caller only — do not log it.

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

> **Production runs `deploy/k8s/pi-runner-statefulset.yaml`**, not the Deployment
> in `pi-runner.yaml`. The live runners are three pods named
> `multica-agent-0/1/2`, each with its own daemon identity, its own runtime row
> and its own Longhorn PVC — an object whose shape (StatefulSet, PVC subPaths,
> ConfigMap `pi-models`) is now recorded in git (HYP-320). Read that file, apply
> the settings below to the live object, and keep the two in sync: it is a
> reference (CI never applies it), so a `kubectl set env` that is not mirrored
> there is exactly the drift §7 warns about. Applying `pi-runner.yaml` as-is
> would create a *second*, single-replica workload — do not.

Set the settings on the live workload and confirm the object you are editing is
the one that owns the runner pods:

```bash
# 1. find it — do not assume the name in this file is the live one
kubectl -n multica get sts,deploy
kubectl -n multica get pods -l app.kubernetes.io/name=multica-pi-runner -o wide

# 2. confirm which object owns a runner pod (this file cannot be trusted for it)
pod=$(kubectl -n multica get pods -o name | grep -m1 -E 'agent-|pi-runner')
kubectl -n multica get "$pod" -o jsonpath='{.metadata.ownerReferences[*].kind}/{.metadata.ownerReferences[*].name}{"\n"}'

# 3. apply to that object (example: a StatefulSet named multica-agent)
WL=statefulset/multica-agent    # <- from step 2
kubectl -n multica set env "$WL" \
  MULTICA_DAEMON_MAX_CONCURRENT_TASKS=8 \
  PI_BUILD_SLOTS=2 PI_BUILD_WAIT_TIMEOUT=900 PI_BUILD_GATE_REAP_GRACE=10 \
  PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_METRIC=working_set

kubectl -n multica rollout status "$WL"
```

A `set env` edit restarts the pods. That is expected: the daemon reads its
concurrency at start, and the image must be rebuilt for the gate anyway (see
§5 and §8). Do not set these by hand in the UI console without writing the same
values here — that is exactly the drift described in §7.

Verify inside a runner pod (read-only, changes nothing):

```bash
kubectl -n multica exec <pod> -- /usr/local/lib/pi-runner/verify-runner
# or: kubectl -n multica cp runners/pi/verify-runner.sh <pod>:/tmp/ && kubectl -n multica exec <pod> -- sh /tmp/verify-runner.sh
```

It prints `memory.max`, `memory.current`, `inactive_file`, `anon`, the sampled
**working set** (the metric every threshold below uses), `memory.peak` for
information only, oom counters, CPU throttling, whether the heavy-work gate is
actually on `PATH`, gate slot wait + slot records, brake kills and aborted
sessions, then `PASS` / `WARN` / `FAIL` per threshold (§9).

Pod start-up should log, from `entrypoint.sh`:

```
[entrypoint] env_file        = /run/secrets/env/runner.env (3 keys)
[entrypoint] max_concurrent  = 8
[entrypoint] build_gate      = slots=2 wait=900s reap_grace=10s on PATH=/usr/local/lib/pi-runner/gate-bin/npm
[entrypoint] memory_brake    = metric=working_set pct=85 hold=20s
```

`env_file` prints the path and the number of keys loaded — never the values. If
the file is absent you get `WARN: env_file ... không đọc được — bỏ qua` and the
container starts anyway (only `MULTICA_SERVER_URL` + the PAT are required).

If you see `WARN: build_gate MISSING` or `WARN: memory_brake disabled`, the image
is older than the manifest — rebuild before trusting the concurrency change.

If the pod fails with `ImagePullBackOff`, the `ghcr-pull` secret is wrong or
missing `read:packages`. If it fails with `permission_denied` while *pushing*
from Actions, the package is not linked to the repository yet: open the
package's settings and enable "Inherit access from source repository".

## 7. Drift: `memory: 4Gi` in git vs 3 GiB in the cluster

The live runners report `memory.max = 3221225472` = **3 GiB exactly**, while this
manifest claimed `memory: 4Gi`. Anyone sizing concurrency from the file budgeted
1 GiB per pod of RAM that never existed — that mismatch is why 20 concurrent
tasks looked affordable on paper and why HYP-47 had to be measured against the
real ceiling.

Resolved in HYP-48 by declaring `memory: 3Gi` here, which is the measured truth.
Wanting 4Gi for real (or 6 GiB, plan B of HYP-47) is a cluster change of
3 × 1 GiB, not a one-line edit — decide it explicitly, then change both the
cluster and this file in the same PR.

How to not drift again:

- the running value is whatever `kubectl -n multica get <workload> -o yaml`
  shows; check it against this file whenever you touch either (§6, §9),
- `verify-runner` prints `memory.max` — paste that number into the PR that
  changes concurrency,
- never edit env/resource values through the console without the same change in
  git: the 8 vs 20 and 4Gi vs 3Gi gaps both came from console-side edits.

## 8. Heavy-work gate and memory brake

`MULTICA_DAEMON_MAX_CONCURRENT_TASKS` bounds concurrent *tasks*, not the heavy
processes a task spawns. Measured (HYP-47): one pi session is ~20 MiB anonymous,
but one `npm install next` adds ~386 MiB, a build tool-child keeps ~56 MiB, and
the pod runs with `memory.oom.group=1` + `memory.swap.max=0` — touching
`memory.max` kills **every task on that runner**, not just the build that
overshot. At 8 concurrent tasks, 8 simultaneous heavy installs model at ~3.7 GiB
> 3 GiB.

Two mechanisms ship in the image, both configured by env in the manifest:

| Mechanism | What it does | Knob |
| --- | --- | --- |
| `build-gate` | The heavy tools that actually exist in this image — **`npm`, `npx`, `yarn`, `corepack`, `make`, `gcc`, `g++`, `cargo`, `rustc`, `ffmpeg`** — are symlinked into `/usr/local/lib/pi-runner/gate-bin`, first on `PATH` (the Dockerfile loops over the wider list `npm npx yarn corepack pnpm node-gyp make gcc g++ cc go cargo rustc cmake ffmpeg` and **skips whatever is not installed**; since HYP-98 the image ships `make`/`gcc`/`g++`, and since HYP-332 it ships `cargo`/`rustc` from the dist-installed toolchain under `/usr/local/lib/rust`, so they resolve through the gate too; `cc` also resolves via gcc; Go/cmake/pnpm/node-gyp remain uninstalled). `ffmpeg` is gated on purpose (HYP-165): one runaway encode would OOM-kill every task on the pod, while the gate caps concurrent encodes at `PI_BUILD_SLOTS` and makes their process group killable by `memory-brake`. **`ffprobe` is deliberately NOT gated** — it is cheap and called per probe, so gating it would only queue probes behind builds; it stays at `/usr/bin/ffprobe`. **`rustfmt` and `clippy-driver` are deliberately NOT gated either** (HYP-332 D5): they are cheap and are spawned by `cargo fmt`/`cargo clippy` inside the cargo slot the parent call already holds, so gating them would only queue formatting behind builds; they stay at `/usr/local/lib/rust/bin`. A nested gated call (cargo → rustc, cargo → cc) inherits `PI_BUILD_GATE_HELD` and passes straight through, so one `cargo build` holds exactly one slot instead of deadlocking on itself. At most `PI_BUILD_SLOTS` of them run at once, enforced with `flock` slots. Extra builds wait, then exit 75 with a clear message after `PI_BUILD_WAIT_TIMEOUT`. | `PI_BUILD_SLOTS` (default 2), `PI_BUILD_WAIT_TIMEOUT` (900 s) |
| `memory-brake` | Samples the cgroup every 5 s against **working set** = `memory.current − inactive_file` (the metric k8s evicts on — *not* `memory.current`, which counts reclaimable page cache). If the working set stays above `PI_MEM_BRAKE_PCT` of `memory.max` for `PI_MEM_BRAKE_HOLD_SECS`, it TERM/KILLs the **process group** of the builds recorded by `build-gate` — never an agent session, never the daemon. Turns a whole-pod OOMKill into one killed build. | `PI_MEM_BRAKE_PCT` (85), `PI_MEM_BRAKE_METRIC` (`working_set`; `anon` or `current` for debugging), `PI_MEM_BRAKE_HOLD_SECS` (20) |

The gate re-prepends itself in `/etc/profile.d/zz-pi-runner-gate.sh` because
`/etc/profile` in this image overwrites `PATH`, which would otherwise let
`bash -lc 'npm install'` skip the gate. `zz-pi-runner-rust.sh` (HYP-332) then
**appends** `/usr/local/lib/rust/bin` to the same login-shell `PATH`: appended,
never prepended, so `gate-bin` keeps winning for `cargo`/`rustc` while the
ungated `rustfmt`/`clippy-driver` stay callable by name in a login shell.

### Slot records: why the N-th build survives a killed wrapper — and why it is reaped

`flock` alone is not enough to bound concurrency. The kernel releases a flock
when its holder dies, and the pi tool-watchdog does kill sessions (HYP-47 saw
`status=aborted`). A `setsid` build outlives that kill — by design, so the brake
can kill the whole tree — so the slot would be handed to the next build while
the orphan still ran: measured peak concurrency 2 with `PI_BUILD_SLOTS=1`
(HYP-49 MAJOR-1).

So each granted slot writes a durable record `slot.N.record`:

```
pid=<process-group leader>
starttime=<field 22 of /proc/<pid>/stat>
cmd=<tool>
since=<UTC>
detached=<0|1>
```

- the **build writes it itself** before `exec`ing the real tool, so a SIGKILL of
  the wrapper in the window between fork and record cannot produce an unrecorded
  build;
- the wrapper never deletes a record whose **process group is still alive**
  (`live` / `orphan-live`) — that build still holds the memory the slot bounds;
- a slot is granted only when its record's group is gone, or the pid was
  recycled (`pgid != pid`, or the starttime differs) — then it is logged as
  `action=reclaim state=recycled` and replaced;
- the brake kills `-PGID`, not `-PID`, so an orphan whose leader already exited
  is still killable, and it verifies `pgid == pid` **and** the recorded
  `starttime` first. A mismatch is logged `action=skip-reused-pid` and is never
  killed — a pid number can be reused by an unrelated process group.

**Orphan reaping (HYP-52).** Holding a slot forever against a build whose
wrapper was killed would deadlock the pod: one orphan that ignores `TERM` blocks
every later build for `PI_BUILD_WAIT_TIMEOUT` (900 s), and with 2 slots the pod
loses the ability to build until restart. So the record carries `detached`, and
the gate acts on it:

| Record | Means | Gate behaviour |
| --- | --- | --- |
| `detached=1` | the wrapper exited on its **normal** path (the build leader finished) and left a process group behind — `npm run dev`, a watcher, a test server | **never reaped.** The slot stays closed while those processes run; the brake is what ends them under memory pressure |
| `detached=0` | the wrapper died **abnormally** (SIGKILL from the tool watchdog, agent cancel). Nobody owns the group | **reaped**: `TERM -PGID` → wait `PI_BUILD_GATE_REAP_GRACE` (default 10 s) → rescan `/proc` by pgid → `KILL -PGID`. Logged `action=reap-orphan … signal=TERM\|KILL`, then `action=reap-done`. The slot is granted only after the group has no live process left. If it somehow survives the KILL, the gate keeps waiting and fails with 75 saying the orphan could not be reaped |

The distinction is what keeps the fix from killing legitimate long-lived
children: only a wrapper that was killed before it could mark the record leaves
a reapable orphan.

Honest limits — do not read this as "heavy parallel builds are impossible now":

- the gate only sees commands resolved through `PATH`. `node_modules/.bin/tsc`,
  an absolute `/usr/local/bin/npm`, or a script that imports a bundler directly
  bypasses it;
- it caps **concurrency**, not the size of a single build: one `docker build`-like
  step inside a task can still be large (memory-brake is the safety net);
- `PI_BUILD_SLOTS=0` disables it (no image rebuild) — use as a quick rollback of
  the gate alone if it starves legitimate work;
- a build that leaves children in its own process group keeps its slot until
  those children exit: they still hold memory. That covers a deliberately
  detached `npm run dev` (**never reaped**) *and* an orphan the gate could not
  kill (`action=reap-failed`); in both cases the brake ends the group under
  memory pressure, and `verify-runner` prints
  `records=`/`leader_alive=`/`detached=` plus `slot_held=`/`reaped=` so it is
  visible;
- a record written by an image older than this one (`slot.N.pid`, no starttime)
  is treated as occupied but **never killed** — it cannot be verified. Rebuild
  the image to get killable records;
- if `memory.stat` is unreadable (cgroup v1 host) the working set cannot be
  computed at all; the brake then logs `action=degraded
  reason=no-memory-stat using=current` and falls back to `memory.current`, which
  means that specific pod is back to page-cache-blind braking. Fix the cgroup
  mount rather than trusting the numbers;
- the brake kills the current builds when the pod is already near the ceiling;
  that is data loss for those tasks (they see a killed build), which is why it is
  a last resort below `memory.max` rather than the primary control.

Both are covered by `runners/pi/test-build-gate.sh`, which asserts the semaphore
actually caps peak concurrency (and runs as a build step in the image, so an
image whose gate does not cap cannot be published):

```bash
bash runners/pi/test-build-gate.sh   # 74 assertions: cap at 1/2/3 slots, pass-through, nested
                                    # PI_BUILD_GATE_HELD, timeout exit 75, exit-code propagation,
                                    # SIGKILL → reap → peak concurrency <= slots, TERM-then-KILL
                                    # escalation, detached records never reaped, leaderless group
                                    # kill, recycled-pid refusal, brake fires on working set
```

## 9. Rollback and stop thresholds

Roll back one line (restores the pre-change ceiling on the live workload; the
pods restart and running tasks are lost — prefer a quiet window). Substitute the
workload you found in §6 if it is not `statefulset/multica-agent`:

```bash
kubectl -n multica set env statefulset/multica-agent MULTICA_DAEMON_MAX_CONCURRENT_TASKS=20
```

Narrower variants, same shape:

```bash
# gate is queueing builds too aggressively (or a build tool misbehaves): keep concurrency, stop metering
kubectl -n multica set env statefulset/multica-agent PI_BUILD_SLOTS=0
# revert everything in git and reapply the recorded values
 git revert <sha-of-this-pr>   # then re-run §6 with the previous values
```

Measure with `verify-runner` (§6) on each runner. Stop and roll back on any of:

| Signal | Stop threshold | Why |
| --- | --- | --- |
| `oom_kill` / `oom_group_kill` in `memory.events` | **any** increment | `oom.group=1`: one kill wipes every task on the runner |
| **working set** (`memory.current − inactive_file`, sampled over ~10 s by `verify-runner`) | > 90% of `memory.max` (2.7 GiB) | the model says 8 heavy installs overshoot 3 GiB; working set is what cannot be reclaimed, so it is the real headroom |
| working set sustained | 80–90% for a full working day | no headroom left for one more task |
| **Hang** — tasks not finishing without any OOM | any task whose session duration passes the p90 of 993 s *and* pod working set > 75%, or `status=aborted` sessions appearing with no oom event | HYP-47: the real failure mode at 74% of the ceiling was slowdown/hang, not OOMKill. "No error in the log" is not evidence of health |
| CPU throttling (`throttled_usec / usage_usec`) | > 15% | CPU was already the earlier bottleneck (0.39% → 1.03% throttling from 5 → 20 tasks); throttling hurts p90 long before RAM does |
| `build-gate` slot wait p90 | > 900 s, or any `action=timeout` recurring | concurrency is above what the pod can actually serve; the queue is doing the limiting |
| `build-gate` `action=reap-orphan` / `action=reap-done` | recurring, or any `action=reap-failed` | orphaned build groups are being reaped because their wrapper was SIGKILLed. A few are the price of a watchdog kill; a steady stream means sessions are being killed often — find out why. `reap-failed` means a group survived TERM+KILL and its slot stays closed |
| `build-gate` `detached=` / `action=slot-held … reason=detached` | a long-lived child (`npm run dev`) holds a slot | legitimate and never reaped, but it does consume one of `PI_BUILD_SLOTS` until it exits; the brake ends it under memory pressure |
| `memory-brake` kills | ≥ 1 in a day | the pod reached the brake zone; the ceiling is too close |

`memory.peak` is **not** a threshold: it is the peak of `memory.current`,
which includes reclaimable page cache. On a healthy runner it sits well above
the working set (HYP-49 measured 85% peak against 15% working set at idle), so
treating it as pressure both hides real pressure and provokes false rollbacks.
`verify-runner` prints it as information only.

Do not treat "no OOMKill seen" as success: in HYP-47 no level of the load test
OOM-killed, while the harness session inside the pod hung and was cut by the
tool watchdog. The pass criterion is `verify-runner` = PASS for 24 h of normal
work plus one deliberate burst of 8 concurrent tasks.

## 10. Local checks

No docker and no root needed for the entrypoint behaviour test:

```bash
bash -n runners/pi/entrypoint.sh
bash runners/pi/tests/entrypoint_test.sh   # behaviour + preflight pi-agent + pi-models + classifier-extension cases, stubs only
bash runners/pi/tests/classifier_extension_test.sh  # classifier engine offline (inject fetch); add --require-pi to insist on the real-Pi load test
bash runners/pi/tests/media_toolchain_test.sh <image>              # ffmpeg gated / ffprobe not (needs docker)
bash runners/pi/tests/media_toolchain_test.sh <image> --expect-missing  # negative control, must fail on a bare base image
bash runners/pi/tests/rust_toolchain_test.sh <image>               # Rust: build/test/fmt/clippy + gdb, gated (needs docker)
bash runners/pi/tests/rust_toolchain_test.sh <image> --expect-missing    # negative control, must fail on a bare base image
bash runners/pi/tests/rust_dist_checksums.sh arm64                 # bảng sha trong Dockerfile vs tarball thật (no docker)
shellcheck runners/pi/entrypoint.sh runners/pi/tests/media_toolchain_test.sh runners/pi/tests/rust_toolchain_test.sh runners/pi/tests/rust_dist_checksums.sh runners/pi/tests/classifier_extension_test.sh
actionlint .github/workflows/build-pi-runner.yml
kubeconform -strict -summary deploy/k8s/pi-runner.yaml
kubeconform -strict -summary deploy/k8s/pi-runner-statefulset.yaml
bash deploy/k8s/tests/statefulset_manifest_test.sh  # hình dạng production + không mount vào ~/.pi/agent (thuần tĩnh + mutation)
bash deploy/k8s/tests/infisical_manifest_test.sh   # manifests Infisical, thuần tĩnh + mutation check
shellcheck deploy/k8s/tests/infisical_manifest_test.sh deploy/k8s/tests/statefulset_manifest_test.sh
# CRD của operator không có trong default schema store — cần catalog:
kubeconform -strict -summary \
  -schema-location default \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  deploy/k8s/infisical-runner-env.yaml
bash runners/pi/test-build-gate.sh    # gate + brake behaviour, no cluster needed
sh -n runners/pi/verify-runner.sh
```

The `image-contract` job also runs `media_toolchain_test.sh` against the image
it just built, plus the `--expect-missing` control against
`node:22-bookworm-slim` (the base image, which has no ffmpeg) — that control
only goes green when the tool assertions fail there, and it prints the measured
image size, the `ffmpeg -version` line and the `dpkg-query` Installed-Size of the
ffmpeg packages.

The same job runs `rust_toolchain_test.sh` on the image it just built, plus its
`--expect-missing` control against the base image: uid 1000 must build, test,
`fmt --check` and `clippy -D warnings` a real crate, get a `src/main.rs:` frame
from both `RUST_BACKTRACE=1` and `gdb -batch -ex run -ex bt`, and hold exactly
one gate slot for the whole `cargo build` with `PI_BUILD_SLOTS=1` (a nested
`rustc` asking for a second slot would exit 75 after the wait timeout). The
control only goes green when every Rust-dependent assertion fails on the base
image, so dropping the Rust block from the Dockerfile turns the real step red
instead of silently passing. Two more steps cover the parts the image cannot
show by itself: `cargo fetch` of a pinned `itoa` (crates.io egress really works
for uid 1000) and `rust_dist_checksums.sh arm64` (the per-arch sha256 table in
the Dockerfile matches the real tarballs — a wrong arm64 hash would otherwise
only surface in the multi-arch publish job).

The `entrypoint-contract` job in `build-pi-runner.yml` runs the same test on
every push to `main`, on a `v*` tag, and on `workflow_dispatch`, and it also runs
`deploy/k8s/tests/infisical_manifest_test.sh` — the `MULTICA_` guard is the only
thing standing between an Infisical key and a broken task token on every run, so
losing it must fail CI before an image is published. A push to a feature branch
does not start the workflow. The `build` job declares
`needs: entrypoint-contract`, so a change that silently re-introduces a
required startup dependency fails CI before any image is built or pushed,
release tags included.

If `kubeconform`/`actionlint` are unavailable, at minimum confirm the manifest
still parses (`kubectl apply --dry-run=client -f deploy/k8s/pi-runner.yaml`).

## 11. Pod start fails: `EACCES … mkdir '/home/agent/.pi/agent/trust.json.lock'`

Symptom (HYP-318/319) — the container starts, then **every** `pi` invocation
dies, discovery included, and the pod never becomes usable:

```text
pi model discovery: RPC probe failed; --list-models: exit status 1:
EACCES: permission denied, mkdir '/home/agent/.pi/agent/trust.json.lock'
    path: "/home/agent/.pi/agent/trust.json.lock", syscall: "mkdir", errno: -13, code: "EACCES"
  at acquireTrustLockSync
```

**What it means:** `pi` stores its trust store in `$HOME/.pi/agent` and takes a
lock by creating a *directory* `trust.json.lock` **inside** it. So uid 1000 needs
**write permission on the directory itself**, not just read. In a pod
`/home/agent/.pi` is a **subPath** of a PVC, and `fsGroup` only chowns the volume
*root* — never the contents of a subPath. If `.pi/agent` was created by **root**
with mode `0755`, the `mkdir` fails and this error is the only thing you see.

Two ways the volume ends up like that, and one `ls` separates them:

1. **(A) kubelet created it.** A ConfigMap file mount inside `.pi/agent`
   (`models.json`, `settings.json`) makes the kubelet create the missing parent
   directory as `root:root 0755`. Only the ordinal whose PVC did *not* already
   have `.pi/agent` gets hit — which is why 2 of 3 pods work.
2. **(B) the PVC still holds leftovers from an old image.** Before HYP-187
   (`4db8056`) pi-bolt was installed with `HOME=/home/agent` as root, so `.pi`
   itself is root-owned. That state lives on the PVC across image changes.

### Diagnose (read-only, on the failing pod)

```bash
kubectl -n multica exec multica-agent-<n> -- sh -c \
  'id; ls -ld $HOME/.pi $HOME/.pi/agent; stat -c "%U:%G %a %n" $HOME/.pi $HOME/.pi/agent; findmnt -T $HOME/.pi -o SOURCE,TARGET,FSTYPE,OPTIONS'
```

Or, from outside the pod, look at the volume instead:

```bash
kubectl -n multica get pods -o wide
kubectl -n multica get pvc -l app.kubernetes.io/name=multica-agent
```

How to read the output:

| Output | Variant | Meaning |
| --- | --- | --- |
| `.pi` = `root:root 0755`, **no** setgid, **no** group write | **(B)** | the PVC kept root leftovers from an old image; uid 1000 cannot even create `.pi/agent` |
| `.pi` = `root:agent 2775` **but** `.pi/agent` = `root:root 0755` | **(A)** | kubelet created `.pi/agent` to host the ConfigMap file mount |
| `.pi` = `root:agent 2775`, `.pi/agent` = `agent:agent 2755` | healthy | this is what a working pod looks like |

`findmnt` proves the path is a subPath of the PVC (`SOURCE` = the Longhorn
volume, `root=/pi`). The owner alone is not enough: a `dr-xr-xr-x` directory also
loses write even when the uid matches.

### Fix the pod once (you run this — it is not in the manifest)

**`mkdir -p $HOME/.pi/agent` does nothing here — do not use it.** If `.pi/agent`
already exists as `root:root 0755`, `mkdir -p` exits `0` and fixes nothing (the
entrypoint says the same in `runners/pi/entrypoint.sh`); the container then dies
again on the next start. That no-op was the original dead end in this runbook.

Work out which variant you have from the `ls` table above, then pick the branch
**below that matches your output**. The branch condition is about `.pi/agent`
being writable, **not** about who owns `.pi`:

- **(A) `.pi` is writable (e.g. `root:agent 2775`) but `.pi/agent` is not.**
  kubelet created `.pi/agent` to host the ConfigMap file mount. `rmdir` works
  **only if the directory is empty**; on a real failing pod it holds the
  `pi-models` mounts, so `rmdir` fails with `Directory not empty`. Check first:

  ```bash
  kubectl -n multica exec multica-agent-<n> -- sh -c \
    'ls -A $HOME/.pi/agent; rmdir $HOME/.pi/agent && echo REMOVED || echo NOT-EMPTY'
  ```

  `REMOVED` ⇒ the directory was empty; delete the pod and the **new** image will
  recreate it as uid 1000 (variant A is gone). This shortcut only works once the
  image from this repo is deployed — the old image still mounts `pi-models` into
  `.pi/agent`, so kubelet would recreate it as root again. `NOT-EMPTY` ⇒ you
  **must** use the one-off root job below: it is the only path that works for
  both variants.

- **(B) `.pi` itself is not writable (e.g. `root:root 0755`).** Nothing can be
  fixed from inside the running container; go straight to the one-off root job.

**One-off root job — the path that works for both variants.** It runs as root
once, on the volume, and is *not* part of the manifest (a root initContainer is
rejected, see §11 below). Never `chmod 777`:

```bash
# 1. read the claim name for the ordinal (pattern: <claimTemplate>-multica-agent-<n>)
kubectl -n multica get pvc | grep multica-agent-<n>

# 2. record the node that holds the volume — a ReadWriteOnce volume can only be
#    mounted on that one node, so the job must be pinned there
NODE=$(kubectl -n multica get pod multica-agent-<n> -o jsonpath='{.spec.nodeName}')

# 3. fix ownership of the subPath from a job pinned to that same node, alongside the pod
kubectl -n multica run pvc-owner-fix --rm -it --restart=Never \
  --image=busybox:1.36 \
  --overrides='{"spec":{"nodeName":"'"$NODE"'","containers":[{"name":"pvc-owner-fix","image":"busybox:1.36","command":["chown","-R","1000:1000","/mnt/pi"],
    "volumeMounts":[{"name":"data","mountPath":"/mnt"}],"securityContext":{"runAsUser":0}}],
    "volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"<claim-of-step-1>"}}]}}'
```

**Do not delete the pod to "free" the volume for this job.** These pods belong to the
StatefulSet (`replicas: 3`, `podManagementPolicy: Parallel`), so the controller
recreates one within seconds — the volume never becomes free — and the
replacement can land on a *different* node, because the manifest sets no
`nodeSelector`/affinity. A job pinned to the old node then stays `Pending`
until the volume lands back on that node, and nothing in this runbook would tell
you why. `ReadWriteOnce` restricts a volume to one **node**, not to one pod:
several pods on the *same* node may mount it at once, which is exactly what the
job needs while the pod keeps restarting.

This does not contradict the two places below/above where a pod **is** deleted
(the empty-directory variant (A) shortcut above, and the one-at-a-time rollout
at the end of this document): there you *want* the pod recreated and accept
losing the tasks on it. Neither of them makes the volume free for a job — the
point of those steps is the replacement pod, not the attachment.

If the job fails with `Multi-Attach error` or `volume is already used by
pod(s)`, or stays `Pending` with an attach failure, it landed on the wrong node.
Re-read the node in step 2 (the pod may have just been recreated elsewhere),
delete the stale pod (`kubectl -n multica delete pod pvc-owner-fix`), and run
step 3 again with the new value. Do not "fix" this by deleting pods of the
StatefulSet — see the warning below.

**Verify before you call it fixed — use the same probe the entrypoint uses.**
`chown -R` succeeding is not proof; prove the directory is writable by uid 1000
the same way the container does (a real `mkdir`, since `test -w` lies about
mode/ACL/read-only mounts). `kubectl exec` only works against a **Running**
container, and right after the chown the pod is normally still
`CrashLoopBackOff` on the old ownership — it restarts by itself once the
directory is writable, so wait for it first:

```bash
kubectl -n multica wait --for=condition=Ready pod/multica-agent-<n> --timeout=180s
kubectl -n multica exec multica-agent-<n> -- sh -c \
  'p=$HOME/.pi/agent/.write-check.$$; mkdir "$p" && echo WRITABLE && rmdir "$p" || echo STILL-READ-ONLY'
```

`exec` failing with `container is waiting to start` means the pod is simply not
Ready yet — wait longer, never read that as `STILL-READ-ONLY`. If the `wait`
times out, the restarted container did not see the new ownership: check
`kubectl -n multica describe pod multica-agent-<n>` (last restart reason) and
`kubectl -n multica logs multica-agent-<n> --previous --tail=20`, then delete
that one pod so the controller recreates it.

Only `WRITABLE` means the repair held. `STILL-READ-ONLY` ⇒ the job touched the
wrong path: re-read step 1, and confirm with
`findmnt -T $HOME/.pi` that `/mnt/pi` is the subPath actually mounted there.

**Warnings, in order of how much they cost you:**

- Deleting a pod (or `rollout restart`) **kills every task running on it**. On a
  pod that is already CrashLooping there is nothing to lose; on a healthy pod pick
  a quiet window. Never fix all three at once (CEO constraint on HYP-319).
- This is a **one-time repair of contaminated data**, not the permanent fix. If
  you only do this, the next pod that mounts the ConfigMap file into `.pi/agent`
  recreates variant (A).
- `chown -R` on a large workspaces tree is slow; scope it to the subPath
  (`/mnt/pi`), not `/mnt`.

### Permanent fix (in this repo, HYP-320)

Two changes, and both are needed:

1. **`deploy/k8s/pi-runner-statefulset.yaml`** — `pi-models` is mounted at
   `/run/pi-models` (`readOnly`, `optional: true`), and **nothing** is mounted
   inside `/home/agent/.pi/agent` any more. The only mounts under `$HOME` are
   three subPaths of the pod's own PVC.
2. **`runners/pi/entrypoint.sh`** — runs as uid 1000, creates `$HOME/.pi/agent`
   itself, copies the two model files in, and then **proves** it can write there
   by `mkdir`-ing a probe directory (it does not trust `test -w`). If that fails
   it stops immediately with a one-line diagnosis instead of letting Bun print a
   stack trace later:

```text
[entrypoint] FATAL: /home/agent/.pi/agent không ghi được bởi uid 1000 (owner=root mode=755) — pi sẽ chết với 'EACCES ... mkdir trust.json.lock'; sửa owner/mode của thư mục này ...
```

After upgrading the image, a healthy start logs these three lines (and nothing
about secrets):

```text
[entrypoint] dir_writable    = /home/agent/.pi/agent (owner=agent mode=755)
[entrypoint] dir_writable    = /home/agent/.multica (owner=agent mode=755)
[entrypoint] pi_models       = /run/pi-models (2 file(s) → /home/agent/.pi/agent)
```

`WARN: pi_models /run/pi-models không có — dùng model config sẵn trong image`
means the ConfigMap is missing or not mounted (§3e) — the pod still starts. Do
**not** read that WARN as success after a rollout: the `WRITABLE` check above
proves uid 1000 can write, but the model config is then whatever is already on
the PVC (the old `models.json`) or baked into the image, and it will **not** be
updated from the ConfigMap. Treat this WARN as "the `pi-models` mount is still
wrong" until it disappears.

### Before rolling out: check the two healthy pods read-only

The image now fails fast on **all three** writable directories under `$HOME`
(`.pi/agent`, `.multica`, `workspaces`), not only the one that broke in HYP-319 —
a root-owned `.multica` would have failed `multica login` just as obscurely. So
before rollout, confirm what the pods you are *not* fixing look like:

```bash
for n in 0 1 2; do
  kubectl -n multica exec multica-agent-$n -- sh -c \
    'echo "--- $(hostname)"; for d in $HOME/.pi/agent $HOME/.multica $HOME/workspaces; do stat -c "%U:%G %a %n" $d; done'
done
```

All three must be owned by uid `1000` (`agent:agent`) and writable. If one is
`root:root 0755`, the new image will refuse to start on that pod — fix the
ownership first (the one-off job above), because the old image only *looked*
healthy there.

**Roll out one ordinal at a time**, so the two healthy runners keep serving:

```bash
kubectl -n multica delete pod multica-agent-2   # wait Ready, then 1, then 0
kubectl -n multica get pods -w
```

`kubectl -n multica rollout restart statefulset/multica-agent` restarts all three
at once — correct for a fresh install, wrong while tasks are running.

### Rollback

```bash
git revert <sha-of-the-HYP-320-pr>
kubectl -n multica rollout undo statefulset/multica-agent
```

The revert alone changes nothing on the cluster (the manifests here are
reference-only); the `rollout undo` is what moves the live object back. Both pods
and tasks restart — quiet window again.
