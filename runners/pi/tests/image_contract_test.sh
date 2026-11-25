#!/usr/bin/env bash
# Nghiệm thu env file (HYP-108 AC3) trên IMAGE THẬT — chạy trong CI, không cần
# k8s. Trả lời đúng câu hỏi mà stub trên host không trả lời được: entrypoint
# trong image có source file mount ở /run/secrets/env/runner.env và biến đó có
# tới được env của process `multica daemon start` không.
#
# Cách làm: mount thật một file env (owner root:1000, mode 0440 — đúng thứ
# fsGroup 1000 trong k8s tạo ra) + một thư mục stub vào image, chạy entrypoint
# của image với `--entrypoint bash`, để stub `multica` ghi lại env của lần gọi
# `daemon start`.
#
# Ràng buộc: chỉ env giả (RUNNER_TEST_MARKER, RUNNER_UNDEFINED_XYZ); không creds
# thật, không `env`/`printenv`/`echo "$VAR"`, không phụ thuộc mạng. Test chỉ in
# ok/missing/-tail.
#
# Dùng: bash runners/pi/tests/image_contract_test.sh [image-tag]
set -euo pipefail

IMAGE="${1:-pi-runner:contract}"
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
ENTRYPOINT="$REPO_ROOT/runners/pi/entrypoint.sh"
MANIFEST="$REPO_ROOT/deploy/k8s/pi-runner.yaml"

# Đường dẫn trong container: phải trùng default của entrypoint + mount của
# manifest k8s, nếu không phép thử sẽ xanh-giả.
ENV_DST=/run/secrets/env/runner.env
STUB_DST=/opt/contract/bin
OUT_DST=/opt/contract/out

FAILS=0
ok()  { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }

# ── default path ↔ manifest (minor 2 của HYP-110) ────────────
# Không cần docker: đổi mountPath hoặc tên key trong Secret thì phải đỏ.
# Regex phải NEO hai đầu: `grep -F 'mountPath: /run/secrets/env'` khớp cả
# `/run/secrets/env2` ⇒ xanh-giả (CTO FAIL vòng 1).
if grep -qE '^[[:space:]]*mountPath: /run/secrets/env$' "$MANIFEST"; then
  ok "manifest mount đúng '/run/secrets/env' (neo cả dòng)"
else
  bad "manifest không có dòng mountPath: /run/secrets/env (test mount vào $ENV_DST sẽ lạc)"
fi
if grep -qE '^RUNNER_ENV_FILE="\$\{RUNNER_ENV_FILE:-/run/secrets/env/runner\.env\}"$' "$ENTRYPOINT"; then
  ok "entrypoint default RUNNER_ENV_FILE khớp mount /run/secrets/env/runner.env (neo cả dòng)"
else
  bad "entrypoint không còn default RUNNER_ENV_FILE=\${RUNNER_ENV_FILE:-$ENV_DST}"
fi

command -v docker >/dev/null 2>&1 || {
  echo "IMAGE-CONTRACT: FAIL (không có docker trên máy này — job phải chạy trên runner có Docker)" >&2
  exit 1
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "IMAGE-CONTRACT: FAIL (không thấy image $IMAGE — build 'docker build -t $IMAGE runners/pi' trước)" >&2
  exit 1
}

# Phép thử 0440 bên dưới chỉ có nghĩa nếu process chạy bằng user thường: root
# luôn đọc được file 0440, nên đổi `USER` trong Dockerfile sẽ làm test xanh-giả.
if docker run --rm --entrypoint sh "$IMAGE" -c 'test "$(id -u)" = 1000' >/dev/null 2>&1; then
  ok "image chạy uid 1000 (điều kiện để phép thử 0440 có nghĩa)"
else
  bad "image không chạy uid 1000 — phép thử quyền đọc 0440 không còn giá trị"
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/image-contract.XXXXXX")
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# ── stub PATH (chỉ argv + marker, không network) ────────────
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/multica" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
[ -n "${STUB_ARGV:-}" ] || { echo "stub multica: STUB_ARGV chưa set" >&2; exit 99; }
# Daemon thừa hưởng env container ⇒ đây là bằng chứng biến từ env file tới được
# process con. In TRƯỚC dòng argv để `tail -n 1` vẫn là lời gọi daemon.
if [ "${1:-}" = "daemon" ]; then
  printf 'daemon-env=%s\n' "${RUNNER_TEST_MARKER:-missing}" >> "$STUB_ARGV"
fi
{ printf 'multica'; printf ' %s' "$@"; printf '\n'; } >> "$STUB_ARGV"

for a in "$@"; do
  [ "$a" = "login" ] && exit 0
done

case "${1:-}" in
  version) echo "multica 0.0.0-stub" ;;
  workspace) printf '[]\n' ;;
  daemon) echo "stub: daemon up" ;;
esac
exit 0
STUB

for name in pi pi-bolt; do
  printf '#!/usr/bin/env bash\necho "Pi-Bolt 1.3.0 (stub)"\n' > "$STUB_BIN/$name"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_BIN/git"
chmod 0755 "$STUB_BIN"/*

new_case() { # new_case <tên>
  CASE_DIR="$TMP/$1"
  mkdir -p "$CASE_DIR/env" "$CASE_DIR/out"
  # Container chạy uid 1000 (USER agent của image); thư mục bind mount do user
  # CI tạo ⇒ phải world-writable thì stub mới ghi được argv.log.
  chmod 0777 "$CASE_DIR/out"
}

# mount_env_file <path> <key=value>... — tạo file đúng như Secret + fsGroup:
# owner root:1000, mode 0440, rồi mount read-only vào image. Chown phải làm
# trong container vì user CI không phải root.
mount_env_file() {
  local file=$1
  shift
  printf '%s\n' "$@" > "$file"
  docker run --rm --user 0:0 --entrypoint sh \
    --mount "type=bind,src=$file,dst=/mnt/runner.env" \
    "$IMAGE" -c 'chown 0:1000 /mnt/runner.env && chmod 0440 /mnt/runner.env' \
    >/dev/null 2>&1 \
    || bad "không tạo được file 0440 root:1000 ($file) — cần quyền root trong container"
}

# run_image <case_dir> <env_file|-> [docker args...]
run_image() {
  local dir=$1 envf=$2
  shift 2
  local -a args=(
    --rm
    -e "PATH=$STUB_DST:/usr/local/bin:/usr/bin:/bin"
    -e "STUB_ARGV=$OUT_DST/argv.log"
    --mount "type=bind,src=$STUB_BIN,dst=$STUB_DST,readonly"
    --mount "type=bind,src=$dir/out,dst=$OUT_DST"
  )
  if [ "$envf" != "-" ]; then
    args+=(--mount "type=bind,src=$envf,dst=$ENV_DST,readonly")
  fi
  local rc=0
  docker run "${args[@]}" "$@" \
    --entrypoint bash "$IMAGE" /usr/local/bin/entrypoint.sh \
    > "$dir/out/stdout.log" 2> "$dir/out/stderr.log" \
    || rc=$?
  return "$rc"
}

last_call() { tail -n 1 "$CASE_DIR/out/argv.log" 2>/dev/null || true; }

assert_exit0() { # assert_exit0 <rc> <mô tả>
  if [ "$1" -eq 0 ]; then
    ok "$2"
  else
    bad "$2 (entrypoint exit $1; stderr: $(tail -3 "$CASE_DIR/out/stderr.log" | tr '\n' ' '))"
  fi
}

assert_daemon_last() {
  local want="multica daemon start --foreground --no-auto-update" got
  got=$(last_call)
  if [ "$got" = "$want" ]; then
    ok "$1: lệnh cuối là daemon start --foreground --no-auto-update"
  else
    bad "$1: lệnh cuối sai ('$got')"
  fi
}

# ── 1. Có file: biến đi tới env của daemon start ────────────
new_case env-present
mount_env_file "$CASE_DIR/env/runner.env" 'RUNNER_TEST_MARKER=present'
rc=0
run_image "$CASE_DIR" "$CASE_DIR/env/runner.env" -e MULTICA_SERVER_URL=https://stub.invalid || rc=$?
assert_exit0 "$rc" "case1 có file: exit 0"
if grep -qxF 'daemon-env=present' "$CASE_DIR/out/argv.log" 2>/dev/null; then
  ok "case1 biến từ file mount tới được process daemon start (daemon-env=present)"
else
  bad "case1 daemon start không thấy biến từ file mount ($(grep '^daemon-env=' "$CASE_DIR/out/argv.log" 2>/dev/null | tr '\n' ' '))"
fi
assert_daemon_last "case1"
# Không override RUNNER_ENV_FILE ⇒ phép thử chứng minh default path trùng mount.
if grep -qF "env_file        = $ENV_DST (1 keys)" "$CASE_DIR/out/stdout.log"; then
  ok "case1 entrypoint source đúng default path $ENV_DST (1 key)"
else
  bad "case1 log không có 'env_file = $ENV_DST (1 keys)'"
fi

# ── 2. Không có file: WARN, vẫn start ──────────────────────
new_case env-missing
rc=0
run_image "$CASE_DIR" - \
  -e MULTICA_SERVER_URL=https://stub.invalid \
  -e RUNNER_ENV_FILE=/run/secrets/env/absent.env \
  || rc=$?
assert_exit0 "$rc" "case2 không có file: exit 0"
if grep -qF "starting daemon" "$CASE_DIR/out/stdout.log"; then
  ok "case2 không có file: vẫn tới daemon start"
else
  bad "case2 không có file: không tới daemon start"
fi
if grep -qF "WARN: env_file" "$CASE_DIR/out/stdout.log"; then
  ok "case2 log có WARN env_file"
else
  bad "case2 không log WARN env_file"
fi
if grep -qF "env_file        =" "$CASE_DIR/out/stdout.log"; then
  bad "case2 vẫn log env_file thành công dù file không tồn tại"
else
  ok "case2 không log env_file thành công"
fi

# ── 3. File nhắc biến chưa set: không chết vì set -u ───────
new_case env-undef
# shellcheck disable=SC2016  # ${...} phải literal: nội dung file, không phải shell hiện tại
mount_env_file "$CASE_DIR/env/runner.env" 'RUNNER_TEST_MARKER=${RUNNER_UNDEFINED_XYZ}-tail'
rc=0
run_image "$CASE_DIR" "$CASE_DIR/env/runner.env" -e MULTICA_SERVER_URL=https://stub.invalid || rc=$?
assert_exit0 "$rc" "case3 biến chưa set trong file: exit 0 (không chết vì set -u)"
if grep -qxF 'daemon-env=-tail' "$CASE_DIR/out/argv.log" 2>/dev/null; then
  ok "case3 daemon-env = '-tail'"
else
  bad "case3 daemon-env sai ('$(grep '^daemon-env=' "$CASE_DIR/out/argv.log" 2>/dev/null | tr '\n' ' ')')"
fi

# ── 4. MULTICA_SERVER_URL chỉ từ file ──────────────────────
new_case server-url-from-file
mount_env_file "$CASE_DIR/env/runner.env" 'MULTICA_SERVER_URL=https://stub.invalid'
rc=0
run_image "$CASE_DIR" "$CASE_DIR/env/runner.env" || rc=$?
assert_exit0 "$rc" "case4 MULTICA_SERVER_URL chỉ từ file: exit 0"
if grep -qF "starting daemon" "$CASE_DIR/out/stdout.log"; then
  ok "case4 MULTICA_SERVER_URL từ file đủ để start"
else
  bad "case4 MULTICA_SERVER_URL từ file không dùng được"
fi

echo
if [ "$FAILS" -ne 0 ]; then
  echo "IMAGE-CONTRACT: FAIL ($FAILS assertion(s) failed)" >&2
  exit 1
fi
echo "IMAGE-CONTRACT: PASS"
