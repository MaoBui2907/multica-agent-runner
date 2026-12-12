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
# HYP-456: image có 3 variant. `--variant <tên>` là TUỲ CHỌN nhưng CI luôn truyền
# để bắt được "build đúng target nhưng tag nhầm" — variant đọc từ image được đối
# chiếu với target mà job vừa build.
EXPECT_VARIANT=""
shift || true
while [ "$#" -gt 0 ]; do
  case "$1" in
    --variant) EXPECT_VARIANT="${2:?--variant cần giá trị}"; shift ;;
    *) echo "FAIL: tham số lạ: $1" >&2; exit 2 ;;
  esac
  shift
done
case "${EXPECT_VARIANT:-x}" in
  x|orchestrator|engineer|editor) ;;
  *) echo "FAIL: --variant phải là orchestrator|engineer|editor" >&2; exit 2 ;;
esac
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

# ── Classifier engine: quyền của thư mục bake (HYP-389) ──────
# `COPY --chmod=X <dir>/ <dst>/` áp X cho MỌI entry, kể cả thư mục đích. Với
# `--chmod=0644` thư mục mất bit `x` ⇒ uid 1000 không `stat`/`list`/traverse
# được, `$dir/*.ts` không khớp gì và extension KHÔNG BAO GIỜ được cài — trong
# khi mọi phép thử chạy bằng root vẫn xanh (root đọc được file 0000). Đây đúng
# là lỗi đã làm job `image-contract` đỏ trên CI lần đầu. Guard tĩnh: không cần
# docker, đỏ ngay khi ai đó quay lại `--chmod=0644` cho thư mục engine.
DOCKERFILE="$REPO_ROOT/runners/pi/Dockerfile"
if grep -qE '^COPY --chmod=0755 pi-extensions/[[:space:]]' "$DOCKERFILE"; then
  ok "Dockerfile: COPY thư mục pi-extensions/ dùng --chmod=0755 (thư mục phải traverse được)"
else
  bad "Dockerfile: COPY pi-extensions/ không dùng --chmod=0755 — mode 0644 cho THƯ MỤC làm uid 1000 không đọc được engine"
fi
# HYP-392/HYP-439: khối assert của image phải đòi CẢ BA extension. Một file thiếu =
# quay lại 6 run treo tới watchdog (bash-timeout-guard) hoặc mất cơ chế tiết kiệm
# token (context-mode) mà build vẫn xanh — đúng loại xanh-giả cần chặn.
for engine in router-classifier.ts bash-timeout-guard.ts context-mode.ts; do
  if grep -qF "ENGINE_DIR/$engine\")\" = 644" "$DOCKERFILE"; then
    ok "Dockerfile: assert mode 644 cho $engine (từng file, không phải 'có .ts nào đó')"
  else
    bad "Dockerfile: thiếu assert mode 644 cho $engine — file thiếu mode sai sẽ lọt vào image"
  fi
done
# Bit `x` của thư mục là thứ quyết định; `--chmod` trên một glob file thì không.
if grep -qE '^COPY .*-extensions/\*?\.ts' "$DOCKERFILE"; then
  bad "Dockerfile: COPY glob *.ts cho engine — dùng dạng thư mục + chmod tường minh để mode thư mục kiểm được"
else
  ok "Dockerfile: engine copy theo thư mục (mode kiểm được bằng một dòng)"
fi
if grep -qE 'setpriv --reuid=1000' "$DOCKERFILE"; then
  ok "Dockerfile: build-time assertion chạy bằng uid 1000 (không xanh-giả như root)"
else
  bad "Dockerfile: thiếu assertion bằng uid 1000 cho đường dẫn engine (root luôn đọc được ⇒ xanh-giả)"
fi
if grep -qE '^RUNNER_ENV_FILE="\$\{RUNNER_ENV_FILE:-/run/secrets/env/runner\.env\}"$' "$ENTRYPOINT"; then
  ok "entrypoint default RUNNER_ENV_FILE khớp mount /run/secrets/env/runner.env (neo cả dòng)"
else
  bad "entrypoint không còn default RUNNER_ENV_FILE=\${RUNNER_ENV_FILE:-$ENV_DST}"
fi

# ── Playwright + Chromium headless (HYP-426) ──────────────────
# Guard TĨNH, không cần docker: ba thứ dưới đây là thứ mà một image "trông giống
# có Playwright" vẫn thiếu, và cả ba chỉ lộ ra ở runtime trên cluster:
#   * pin không có / là `latest`  ⇒ không có gì để rollback, image trôi;
#   * browser nằm trong \$HOME    ⇒ bị PVC subPath che mất ở production;
#   * thiếu NODE_PATH             ⇒ agent vẫn phải `npm install` ở từng run, tức
#     issue không được giải quyết dù image có browser.
if grep -qE '^ARG PLAYWRIGHT_VERSION=[0-9]+\.[0-9]+\.[0-9]+$' "$DOCKERFILE"; then
  ok "Dockerfile: Playwright được pin bằng bản phát hành cụ thể (không latest)"
else
  bad "Dockerfile: thiếu 'ARG PLAYWRIGHT_VERSION=x.y.z' — không pin thì không rollback được và image trôi"
fi
if grep -qE '^ENV PLAYWRIGHT_BROWSERS_PATH=/usr/local/lib/pi-runner/playwright-browsers$' "$DOCKERFILE"; then
  ok "Dockerfile: browser nằm ngoài \$HOME (không bị PVC subPath che)"
else
  bad "Dockerfile: PLAYWRIGHT_BROWSERS_PATH không trỏ /usr/local/lib/pi-runner/playwright-browsers — browser trong \$HOME sẽ bị volume che ở production"
fi
if grep -qE '^ENV NODE_PATH=/usr/local/lib/node_modules$' "$DOCKERFILE"; then
  ok "Dockerfile: NODE_PATH trỏ global node_modules (require('playwright') không cần npm install)"
else
  bad "Dockerfile: thiếu NODE_PATH=/usr/local/lib/node_modules — agent vẫn phải cài playwright ở từng run"
fi
if grep -qF 'playwright install --with-deps --only-shell chromium' "$DOCKERFILE"; then
  ok "Dockerfile: 'playwright install --with-deps --only-shell chromium' (browser + shared lib, chỉ headless shell)"
else
  bad "Dockerfile: thiếu 'playwright install --with-deps --only-shell chromium' — image sẽ thiếu browser hoặc mang lại 414 MiB headed"
fi

# ── 3 variant: một Dockerfile, ba target (HYP-456) ───────────
# Guard TĨNH: quay lại image một-khối (mất target) thì `docker build --target`
# đỏ ở CI sau ~1 phút build; phải đỏ ngay ở đây.
for variant_name in orchestrator engineer editor; do
  if grep -qxF "FROM base AS $variant_name" "$DOCKERFILE"; then
    ok "Dockerfile: có target '$variant_name'"
  else
    bad "Dockerfile: thiếu target '$variant_name' (--target $variant_name sẽ fail)"
  fi
done
if grep -qF '"rust-src ' "$DOCKERFILE"; then
  bad "Dockerfile: vẫn cài rust-src (83 MiB đã chốt bỏ — HYP-456)"
else
  ok "Dockerfile: không cài rust-src"
fi
# editor: static ffmpeg, pin version + sha256 cả 2 arch (không 'latest').
for pin_line in 'ARG FFMPEG_VERSION=[0-9]' 'ARG FFMPEG_SHA256_AMD64=[0-9a-f]{64}' 'ARG FFMPEG_SHA256_ARM64=[0-9a-f]{64}'; do
  if grep -qE "^$pin_line" "$DOCKERFILE"; then
    ok "Dockerfile: có '$pin_line' (static ffmpeg pin được)"
  else
    bad "Dockerfile: thiếu '$pin_line' — static ffmpeg không rollback được"
  fi
done
# Base KHÔNG được cài apt ffmpeg (chuỗi GL/LLVM 137 MiB) — editor dùng static.
# Chỉ đọc DÒNG DANH SÁCH PACKAGE của lệnh apt trong base (dòng thụt lề, không phải
# comment): grep cả stage sẽ khớp chữ "ffmpeg" trong comment giải thích việc bỏ nó.
BASE_PKGS=$(sed -n '/^FROM node:22-bookworm-slim AS base$/,/^FROM base AS engineer$/p' "$DOCKERFILE" \
  | sed -n '/apt-get install/,/rm -rf \/var\/lib\/apt\/lists/p' \
  | grep -oE '^[[:space:]]+[A-Za-z0-9.+_-]+' | tr -d '[:space:]' | sort -u)
base_forbidden=""
for pkg in g++ make pkg-config python3-pip git-lfs gdb ffmpeg; do
  if grep -qxF "$pkg" <<<"$BASE_PKGS"; then base_forbidden="$base_forbidden $pkg"; fi
done
if [ -n "$BASE_PKGS" ] && [ -z "$base_forbidden" ]; then
  ok "Dockerfile: apt của base không cài g++/make/pkg-config/python3-pip/git-lfs/gdb/ffmpeg (không trả 100+ MiB cho CẢ 3 variant)"
else
  bad "Dockerfile: apt của base vẫn cài tool đã chốt cắt:$base_forbidden (packages: $(tr '\n' ' ' <<<"$BASE_PKGS"))"
fi
if grep -qxF 'COPY --chmod=0755 variant-guard            /usr/local/lib/pi-runner/variant-guard' "$DOCKERFILE"; then
  ok "Dockerfile: COPY variant-guard (gọi tool bị cấm ⇒ exit 127 kèm tên tool + variant)"
else
  bad "Dockerfile: không COPY variant-guard — tool bị cấm chỉ 'not found' trần"
fi

command -v docker >/dev/null 2>&1 || {
  echo "IMAGE-CONTRACT: FAIL (không có docker trên máy này — job phải chạy trên runner có Docker)" >&2
  exit 1
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "IMAGE-CONTRACT: FAIL (không thấy image $IMAGE — build 'docker build --target <variant> -t $IMAGE runners/pi' trước)" >&2
  exit 1
}

# ── Variant của image (HYP-456): đọc TỪ image, không đoán ────
# Nguồn sự thật là /usr/local/lib/pi-runner/variant.conf sinh lúc build. Image
# không có file này = image một-khối cũ ⇒ variant chưa tồn tại, không thể kiểm
# "có/không có tool" — nói thẳng thay vì bỏ qua.
IMAGE_VARIANT=$(docker run --rm --entrypoint sh "$IMAGE" \
  -c 'sed -n "s/^variant=//p" /usr/local/lib/pi-runner/variant.conf 2>/dev/null | head -n1' 2>/dev/null || true)
case "$IMAGE_VARIANT" in
  orchestrator|engineer|editor) ok "image là variant '$IMAGE_VARIANT'" ;;
  *) bad "image không khai variant (variant.conf thiếu hoặc rỗng) — image không build từ runners/pi/Dockerfile 3-target" ;;
esac
if [ -n "$EXPECT_VARIANT" ]; then
  if [ "$IMAGE_VARIANT" = "$EXPECT_VARIANT" ]; then
    ok "--variant $EXPECT_VARIANT khớp variant của image (không build nhầm target rồi tag)"
  else
    bad "--variant $EXPECT_VARIANT nhưng image là '$IMAGE_VARIANT' — job đã build/tag nhầm target"
  fi
fi

# Ma trận kỳ vọng, viết ĐỘC LẬP với variant.conf: nếu ai sửa conf để khớp một
# image sai thì các dòng dưới vẫn đỏ. Tool "bị cấm" phải resolve vào variant-guard
# và CHẾT với tên tool + tên variant (AC3+AC4: assert vắng mặt, không pass bằng
# cách bỏ qua im lặng).
case "$IMAGE_VARIANT" in
  orchestrator) want_present="git jq rsync python3 sqlite3 file pi multica"
                want_absent="cargo rustc playwright tts gdb ffmpeg make g++ pip3" ;;
  engineer)     want_present="git jq rsync python3 sqlite3 cargo rustc rustfmt clippy-driver playwright gdb make g++ pkg-config"
                want_absent="tts ffmpeg ffprobe" ;;
  # pip3 KHÔNG nằm trong want_absent của editor: python3-pip được cài cho TTS lúc
  # build (xem Dockerfile), nên nó là tool CÓ THẬT. Guard cho một tool thật chỉ bị
  # che ⇒ cảm giác an toàn giả (CI run 48733758974 đỏ đúng ở dòng này).
  editor)       want_present="git jq rsync python3 sqlite3 playwright tts ffmpeg ffprobe pip3"
                want_absent="cargo rustc rustfmt clippy-driver gdb make g++" ;;
  *)            want_present=""; want_absent="" ;;
esac
for t in $want_present; do
  if docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" -c "command -v '$t'" >/dev/null 2>&1; then
    ok "variant $IMAGE_VARIANT: có $t (uid 1000 resolve được)"
  else
    bad "variant $IMAGE_VARIANT: THIẾU $t — variant này phải có"
  fi
done
for t in $want_absent; do
  probe_out=$(docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" \
    -c "'$t' --version" 2>&1) && probe_rc=0 || probe_rc=$?
  probe_path=$(docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" \
    -c "command -v '$t' || true" 2>/dev/null)
  if [ "$probe_rc" -eq 0 ]; then
    bad "variant $IMAGE_VARIANT: $t CHẠY ĐƯỢC ($probe_path) — tool này đã chốt bỏ khỏi variant"
  elif [ "$probe_path" != "/usr/local/lib/pi-runner/variant-guard.d/$t" ]; then
    bad "variant $IMAGE_VARIANT: $t không resolve vào variant-guard (path='$probe_path') — lỗi sẽ im lặng hoặc guard bị che"
  elif ! grep -qF "'$t'" <<<"$probe_out" || ! grep -qF "RUNNER_VARIANT=$IMAGE_VARIANT" <<<"$probe_out"; then
    bad "variant $IMAGE_VARIANT: gọi $t không nêu tên tool + tên variant ('$probe_out')"
  else
    ok "variant $IMAGE_VARIANT: $t vắng mặt đúng cách (exit $probe_rc, message nêu tool + variant)"
  fi
done

# Phép thử 0440 bên dưới chỉ có nghĩa nếu process chạy bằng user thường: root
# luôn đọc được file 0440, nên đổi `USER` trong Dockerfile sẽ làm test xanh-giả.
if docker run --rm --entrypoint sh "$IMAGE" -c 'test "$(id -u)" = 1000' >/dev/null 2>&1; then
  ok "image chạy uid 1000 (điều kiện để phép thử 0440 có nghĩa)"
else
  bad "image không chạy uid 1000 — phép thử quyền đọc 0440 không còn giá trị"
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/image-contract.XXXXXX")
# Case6 bind-mounts a $HOME into the container, so entrypoint.sh (uid 1000 IN the
# container) writes files into $TMP. On a CI runner the test runs as a DIFFERENT
# uid, which cannot delete them: `rm: cannot remove '…/router-classifier.ts':
# Permission denied` failed the job AFTER every assertion had passed. Sweep with
# the image's root first (it can write into the bind mount), then fall back to the
# normal path so this works without docker too.
cleanup() {
  if command -v docker >/dev/null 2>&1 \
     && docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker run --rm --user 0:0 --entrypoint sh \
      --mount "type=bind,src=$TMP,dst=/sweep" \
      "$IMAGE" -c 'rm -rf /sweep/* /sweep/.[!.]*' >/dev/null 2>&1 || true
  fi
  chmod -R u+rwX "$TMP" 2>/dev/null || true
  rm -rf "$TMP" 2>/dev/null || true
}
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
    # HYP-456: PATH phải giữ 3 thư mục mà image thật có (gate-bin, rust/bin,
    # variant-guard.d). Thiếu chúng thì bước kiểm "tool bắt buộc của variant"
    # trong entrypoint đỏ oan — và tệ hơn: nó không còn là đường PATH thật của
    # pod, nên test sẽ xanh-giả về đúng thứ nó định nghiệm thu.
    -e "PATH=$STUB_DST:/usr/local/lib/pi-runner/gate-bin:/usr/local/lib/rust/bin:/usr/local/lib/pi-runner/variant-guard.d:/usr/local/bin:/usr/bin:/bin"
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
# AC4: RUNNER_VARIANT phải được IN RA trong log khởi động. Kiểm trên case1 (một
# lần start bình thường) chứ không chỉ đọc source: biến có trong file mà không
# được log thì người vận hành vẫn không biết pod chạy variant nào.
if [ -n "$IMAGE_VARIANT" ] && grep -qF "RUNNER_VARIANT=$IMAGE_VARIANT" "$CASE_DIR/out/stdout.log"; then
  ok "case1 log khởi động in RUNNER_VARIANT=$IMAGE_VARIANT (AC4)"
else
  bad "case1 log khởi động KHÔNG in RUNNER_VARIANT (cần 'RUNNER_VARIANT=<variant>')"
fi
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

# ── 5. Classifier engine (HYP-389) — file bake ngoài $HOME, copy được bằng uid 1000 ──
# Hai điều chỉ image thật mới trả lời được: (a) engine có trong image ở đường
# NGOÀI $HOME không (nếu ở trong $HOME thì PVC che mất), (b) entrypoint copy nó
# vào $HOME/.pi/agent/extensions được bằng uid 1000 không. Không cần mạng: chỉ
# cần ConfigMap giả cho classifiers.json.
if docker run --rm --user 1000:1000 --entrypoint sh "$IMAGE" \
     -c 'test -r /usr/local/lib/pi-runner/pi-extensions/router-classifier.ts' >/dev/null 2>&1; then
  ok "case5 engine classifier có trong image và uid 1000 đọc được"
else
  bad "case5 image không có /usr/local/lib/pi-runner/pi-extensions/router-classifier.ts đọc được bởi uid 1000"
fi
# Đây là bất biến hình dạng image: /home/agent/.pi là subPath của PVC, nên file
# bake ở đó KHÔNG bao giờ tới runtime — nó chỉ làm người đọc tin sai.
if docker run --rm --entrypoint sh "$IMAGE" -c 'test ! -e /home/agent/.pi' >/dev/null 2>&1; then
  ok "case5 image không bake gì vào \$HOME/.pi (file ở đó sẽ bị PVC che)"
else
  bad "case5 image có /home/agent/.pi — nội dung bake ở đó bị volume che, và đây là đúng lớp lỗi HYP-319"
fi

new_case classifier-models
mkdir -p "$CASE_DIR/models"
printf '%s\n' '{"providers":{"router-classifier":{"baseUrl":"https://router.invalid/v1","apiKey":"$ROUTER_API_KEY","models":[{"id":"openrouter/x/y","contextWindow":1000,"cost":{"input":1,"output":0}}]}}}' \
  > "$CASE_DIR/models/classifiers.json"
printf '%s\n' '{"defaultTools":["+codemode"]}' > "$CASE_DIR/models/settings.json"
chmod -R a+rX "$CASE_DIR/models"
# Mount ConfigMap giả vào ĐÚNG đường trung tính của production (/run/pi-models).
rc=0
run_image "$CASE_DIR" - \
  -e MULTICA_SERVER_URL=https://stub.invalid \
  -e PI_MODELS_DIR=/run/pi-models \
  --mount "type=bind,src=$CASE_DIR/models,dst=/run/pi-models,readonly" \
  || rc=$?
assert_exit0 "$rc" "case5 có classifier config: exit 0"
if grep -qF "pi_extensions   = /usr/local/lib/pi-runner/pi-extensions (3 file(s)" "$CASE_DIR/out/stdout.log"; then
  ok "case5 entrypoint copy 3 file extension vào \$HOME/.pi/agent/extensions"
else
  bad "case5 log pi_extensions sai ('$(grep -F 'pi_extensions' "$CASE_DIR/out/stdout.log" | tr '\n' ' ')') — phải là 3 file (classifier + trần bash + context-mode)"
fi
# Từng file một: log tổng "3 file(s)" vẫn xanh nếu hai lần copy là cùng một file.
for engine in router-classifier.ts bash-timeout-guard.ts context-mode.ts; do
  if grep -qF -- "$engine" <<<"$(grep -F 'pi_extension    =' "$CASE_DIR/out/stdout.log")"; then
    ok "case5 log liệt kê tên file đã cài: $engine"
  else
    bad "case5 log KHÔNG liệt kê $engine ('$(grep -F 'pi_extension' "$CASE_DIR/out/stdout.log" | tr '\n' ' ')') — log tổng không nói file nào tới \$HOME"
  fi
done
if docker run --rm --entrypoint sh "$IMAGE" -c "test -f /home/agent/.pi/agent/extensions/router-classifier.ts" >/dev/null 2>&1; then
  bad "case5 extension nằm trong \$HOME của container — phép thử copy vô nghĩa (image không được bake ở đó)"
fi
if docker run --rm --entrypoint sh "$IMAGE" -c "test -f /home/agent/.pi/agent/extensions/bash-timeout-guard.ts" >/dev/null 2>&1; then
  bad "case5 bash-timeout-guard.ts nằm trong \$HOME của container — phép thử copy vô nghĩa (image không được bake ở đó)"
fi
if grep -qF "pi_models       = /run/pi-models (2 file(s)" "$CASE_DIR/out/stdout.log"; then
  ok "case5 entrypoint copy classifiers.json + settings.json từ ConfigMap giả"
else
  bad "case5 log pi_models sai ('$(grep -F 'pi_models' "$CASE_DIR/out/stdout.log" | tr '\n' ' ')')"
fi
if grep -qF 'THIẾU "defaultTools"' "$CASE_DIR/out/stdout.log"; then
  bad "case5 WARN +codemode xuất hiện dù settings.json có +codemode"
else
  ok "case5 settings.json có +codemode: không WARN oan"
fi
if grep -qF 'classifier sẽ không hoạt động' "$CASE_DIR/out/stdout.log"; then
  bad "case5 cảnh báo 'thiếu engine' xuất hiện dù image có engine"
else
  ok "case5 có engine: không cảnh báo oan 'thiếu engine'"
fi

# ── 6. Thiếu ConfigMap ⇒ WARN pi_models, nhưng ENGINE vẫn được cài ──
# Hai nửa là độc lập (yêu cầu của plan: "extension load được khi classifiers.json
# thiếu"). Không ConfigMap ⇒ không có classifiers.json, nhưng engine đã bake
# trong image nên VẪN phải copy + KHÔNG được WARN về pi_extensions. Assertion cũ
# ở đây đòi `WARN: pi_extensions` — sai về hành vi (nó chỉ đúng khi image không
# có engine, tức đúng trạng thái của bug vòng 1), nên nó là assertion cuối cùng
# đỏ sau khi sửa mode.
new_case classifier-absent
# Bind-mount một $HOME của host vào container: bản copy chỉ tồn tại trong
# writable layer của container, mà `--rm` xoá nó ngay khi entrypoint thoát. Không
# mount thì assertion "engine thật sự nằm trong $HOME/.pi/agent/extensions"
# không quan sát được — chính là lỗi xanh-đỏ sai của assertion tôi viết lần đầu
# (nó test một đường dẫn trên HOST sau khi container đã chết). 0777 vì entrypoint
# chạy bằng uid 1000 trong container, không phải user của CI.
mkdir -p "$CASE_DIR/home"
chmod 0777 "$CASE_DIR/home"
rc=0
run_image "$CASE_DIR" - \
  -e MULTICA_SERVER_URL=https://stub.invalid \
  --mount "type=bind,src=$CASE_DIR/home,dst=/home/agent" \
  || rc=$?
assert_exit0 "$rc" "case6 không ConfigMap: exit 0"
if grep -qF "starting daemon" "$CASE_DIR/out/stdout.log"; then
  ok "case6 không ConfigMap: vẫn tới daemon start"
else
  bad "case6 không ConfigMap: không tới daemon start"
fi
if grep -qF 'WARN: pi_models' "$CASE_DIR/out/stdout.log"; then
  ok "case6 không ConfigMap: có WARN pi_models (đúng phần thiếu)"
else
  bad "case6 không ConfigMap: thiếu WARN pi_models"
fi
if grep -qF "pi_extensions   = /usr/local/lib/pi-runner/pi-extensions (3 file(s)" "$CASE_DIR/out/stdout.log"; then
  ok "case6 không ConfigMap: engine VẪN được cài (3 file) — hai nửa độc lập"
else
  bad "case6 không ConfigMap: engine không được cài ('$(grep -F 'pi_extensions' "$CASE_DIR/out/stdout.log" | tr '\n' ' ')')"
fi
if grep -qF 'WARN: pi_extensions' "$CASE_DIR/out/stdout.log"; then
  bad "case6 WARN pi_extensions xuất hiện dù image có engine (cảnh báo oan, làm nhiễu log vận hành)"
else
  ok "case6 không WARN pi_extensions (image có engine ⇒ không có gì để cảnh báo)"
fi
if [ -f "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts" ]; then
  ok "case6 engine thật sự nằm trong \$HOME/.pi/agent/extensions (quan sát trên host qua bind mount)"
else
  bad "case6 engine không có trong \$HOME/.pi/agent/extensions — Pi sẽ không load được extension"
fi
# HYP-392: cả HAI extension. Một cái tới $HOME là chưa đủ ⇒ phép thử riêng.
if [ -f "$CASE_DIR/home/.pi/agent/extensions/bash-timeout-guard.ts" ]; then
  ok "case6 trần thời gian bash cũng nằm trong \$HOME/.pi/agent/extensions (cả hai engine)"
else
  bad "case6 bash-timeout-guard.ts KHÔNG có trong \$HOME/.pi/agent/extensions — trần thời gian không có hiệu lực"
fi
if cmp -s "$REPO_ROOT/runners/pi/pi-extensions/bash-timeout-guard.ts" \
          "$CASE_DIR/home/.pi/agent/extensions/bash-timeout-guard.ts"; then
  ok "case6 bash-timeout-guard.ts copy nguyên byte (khớp runners/pi/pi-extensions/bash-timeout-guard.ts)"
else
  bad "case6 bash-timeout-guard.ts trong \$HOME khác bản trong repo (copy hỏng/rỗng)"
fi
# HYP-439: context-mode phải tới $HOME như mọi extension khác (cùng cơ chế copy).
if [ -f "$CASE_DIR/home/.pi/agent/extensions/context-mode.ts" ]; then
  ok "case6 context-mode.ts cũng nằm trong \$HOME/.pi/agent/extensions"
else
  bad "case6 context-mode.ts KHÔNG có trong \$HOME/.pi/agent/extensions — externalize output không hoạt động"
fi
if cmp -s "$REPO_ROOT/runners/pi/pi-extensions/context-mode.ts" \
          "$CASE_DIR/home/.pi/agent/extensions/context-mode.ts"; then
  ok "case6 context-mode.ts copy nguyên byte (khớp runners/pi/pi-extensions/context-mode.ts)"
else
  bad "case6 context-mode.ts trong \$HOME khác bản trong repo (copy hỏng/rỗng)"
fi
# Nội dung phải là engine thật, không phải file rỗng: chứng minh copy nguyên vẹn
# và nó khớp đúng file trong repo (một chiều, không phải "có file là xong").
if cmp -s "$REPO_ROOT/runners/pi/pi-extensions/router-classifier.ts" \
          "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts"; then
  ok "case6 engine copy nguyên byte (khớp runners/pi/pi-extensions/router-classifier.ts)"
else
  bad "case6 engine trong \$HOME khác bản trong repo (copy hỏng/rỗng)"
fi

echo
if [ "$FAILS" -ne 0 ]; then
  echo "IMAGE-CONTRACT: FAIL ($FAILS assertion(s) failed)" >&2
  exit 1
fi
echo "IMAGE-CONTRACT: PASS"
