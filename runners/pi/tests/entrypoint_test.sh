#!/usr/bin/env bash
# Kiểm hành vi của runners/pi/entrypoint.sh mà không cần docker, không cần root.
#
# Cách làm: copy entrypoint.sh vào temp, chỉ rewrite các hằng số đường dẫn
# (PAT_FILE, GH_TOKEN_FILE, WS_ROOT, RUNNER_ENV_FILE) sang temp, rồi chạy với
# một PATH toàn stub (`multica`, `pi`, `pi-bolt`, `git`). Stub `multica` ghi lại
# argv của từng lần gọi, nên test khẳng định được entrypoint đi tới `daemon
# start` và KHÔNG chọn workspace nào.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
# Cho phép chạy test với bản entrypoint khác (chứng minh "đỏ trước khi fix": chạy
# với `git show HEAD~1:runners/pi/entrypoint.sh`), mặc định là bản trong repo.
ENTRYPOINT=${ENTRYPOINT:-$REPO_ROOT/runners/pi/entrypoint.sh}

[ -f "$ENTRYPOINT" ] || { echo "FAIL: không thấy $ENTRYPOINT" >&2; exit 1; }

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/entrypoint-test.XXXXXX")
FAILS=0
cleanup() {
  # Case 10/11 tạo thư mục 0555: phải mở quyền trước khi xoá cây temp.
  chmod -R u+rwX "$TEST_ROOT" 2>/dev/null || true
  rm -rf "$TEST_ROOT" 2>/dev/null || true
}
trap cleanup EXIT

ok()   { printf 'PASS  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }

# rewrite_ok <dòng-kỳ-vọng> — khẳng định `sed` trong new_case ĐÃ rewrite hằng số.
# Nếu hằng bị đổi tên hay thụt lề thì `sed` không khớp, bản copy vẫn trỏ đường
# dẫn thật (/run/secrets/...): trên máy có secret thật (kể cả runner này) test sẽ
# PASS mà không kiểm gì, và tệ hơn là đọc PAT thật của host. Dừng ngay tại đây.
rewrite_ok() {
  if ! grep -qxF -- "$1" "$CASE_DIR/entrypoint.sh"; then
    bad "rewrite '$1' thất bại — bản copy vẫn trỏ đường dẫn thật của host, dừng test để không đọc secret thật"
    echo "RESULT: FAIL (entrypoint copy chưa được rewrite — không chạy case nào trên đường dẫn thật)" >&2
    exit 1
  fi
}

# ── stub PATH (chỉ argv, không network, không ghi ra ngoài temp) ──
STUB_BIN="$TEST_ROOT/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/multica" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
[ -n "${STUB_ARGV:-}" ] || { echo "stub multica: STUB_ARGV chưa set" >&2; exit 99; }
# Daemon thừa hưởng env của container: ghi lại marker từ env file (nếu có) để
# test khẳng định biến trong file thực sự đi tới process `daemon start`.
# Ghi TRƯỚC dòng argv để `tail -n 1` của các case cũ vẫn là lời gọi cuối.
if [ "${1:-}" = "daemon" ]; then
  printf 'daemon-env=%s\n' "${RUNNER_TEST_MARKER:-missing}" >> "$STUB_ARGV"
fi
{ printf 'multica'; printf ' %s' "$@"; printf '\n'; } >> "$STUB_ARGV"

for a in "$@"; do
  if [ "$a" = "login" ]; then
    if [ "${STUB_LOGIN_FAIL:-0}" = "1" ]; then
      echo "stub: login rejected" >&2
      exit 1
    fi
    exit 0
  fi
done

case "${1:-}" in
  version) echo "multica 0.0.0-stub" ;;
  auth)
    if [ "${STUB_AUTH_FAIL:-0}" = "1" ]; then
      echo "stub: not authenticated" >&2
      exit 1
    fi
    echo "logged in"
    ;;
  workspace)
    if [ "${STUB_WORKSPACE_FAIL:-0}" = "1" ]; then
      echo "stub: workspace list failed" >&2
      exit 1
    fi
    printf '[{"id":"ws-a"},{"id":"ws-b"}]\n'
    ;;
  daemon) echo "stub: daemon up" ;;
esac
exit 0
STUB

for name in pi pi-bolt; do
  cat > "$STUB_BIN/$name" <<'STUB'
#!/usr/bin/env bash
echo "Pi-Bolt 1.3.0 (stub)"
STUB
done

cat > "$STUB_BIN/git" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

chmod +x "$STUB_BIN"/*

# ── temp dir cho một case, với entrypoint đã trỏ về temp ──────
new_case() {
  CASE_DIR="$TEST_ROOT/$1"
  CASE_ARGV="$CASE_DIR/argv.log"
  # Mọi case đều trỏ env file về temp: nếu không, test sẽ đọc
  # /run/secrets/env/runner.env thật của host. Case nào cần file thì tự tạo.
  CASE_ENV_FILE="$CASE_DIR/runner.env"
  CASE_VARIANT_CONF="$CASE_DIR/variant.conf"
  mkdir -p "$CASE_DIR/home" "$CASE_DIR/ws"
  : > "$CASE_ARGV"
  # variant.conf mặc định (HYP-456): variant hợp lệ, không đòi tool nào, không cấm
  # tool nào — để các case cũ chỉ kiểm đúng thứ chúng định kiểm. Case nào cần
  # required/guarded thì tự ghi đè.
  # `required` phải có ít nhất tool luôn có trong PATH stub (pi/pi-bolt/multica/git):
  # variant.conf thật của image KHÔNG bao giờ để trống (entrypoint coi đó là image
  # hỏng), nên fixture mặc định cũng không được trống.
  printf '%s\n' 'variant=orchestrator' 'required=pi pi-bolt multica git' 'guarded=' > "$CASE_VARIANT_CONF"
  # Chỉ năm hằng số đường dẫn; phần logic giữ nguyên byte-for-byte.
  sed \
    -e "s|^PAT_FILE=.*|PAT_FILE=$CASE_DIR/multica-pat|" \
    -e "s|^GH_TOKEN_FILE=.*|GH_TOKEN_FILE=$CASE_DIR/github-token|" \
    -e "s|^WS_ROOT=.*|WS_ROOT=$CASE_DIR/ws|" \
    -e "s|^RUNNER_ENV_FILE=.*|RUNNER_ENV_FILE=$CASE_ENV_FILE|" \
    -e "s|^PI_MODELS_DIR=.*|PI_MODELS_DIR=$CASE_DIR/pi-models|" \
    -e "s|^PI_EXTENSIONS_SRC=.*|PI_EXTENSIONS_SRC=$CASE_DIR/image-pi-extensions|" \
    -e "s|^RUNNER_VARIANT_CONF=.*|RUNNER_VARIANT_CONF=$CASE_VARIANT_CONF|" \
    "$ENTRYPOINT" > "$CASE_DIR/entrypoint.sh"
  chmod +x "$CASE_DIR/entrypoint.sh"
  # Bắt buộc: năm hằng số đường dẫn phải thực sự trỏ vào temp trước khi chạy case.
  rewrite_ok "PAT_FILE=$CASE_DIR/multica-pat"
  rewrite_ok "GH_TOKEN_FILE=$CASE_DIR/github-token"
  rewrite_ok "WS_ROOT=$CASE_DIR/ws"
  rewrite_ok "RUNNER_ENV_FILE=$CASE_ENV_FILE"
  # HYP-456: variant.conf là ĐỌC, nhưng không rewrite được thì case chạy với file
  # của image thật (nếu có) ⇒ kết quả test phụ thuộc máy. Bắt buộc.
  rewrite_ok "RUNNER_VARIANT_CONF=$CASE_VARIANT_CONF"
  # PI_MODELS_DIR (HYP-320) là đường dẫn ĐỌC, không phải secret ⇒ rewrite mềm:
  # bản entrypoint trước HYP-320 không có hằng này, và khi đó các case models
  # phải FAIL (đúng mục đích "đỏ trước khi fix") chứ không nên giết cả file test.
  if grep -qxF "PI_MODELS_DIR=$CASE_DIR/pi-models" "$CASE_DIR/entrypoint.sh"; then
    ok "$1: rewrite 5 hằng số đường dẫn (PAT_FILE, GH_TOKEN_FILE, WS_ROOT, RUNNER_ENV_FILE, PI_MODELS_DIR) → temp"
  else
    printf 'NOTE  %s: entrypoint không có hằng PI_MODELS_DIR (bản trước HYP-320) — case models sẽ FAIL\n' "$1"
    ok "$1: rewrite 4 hằng số đường dẫn (PAT_FILE, GH_TOKEN_FILE, WS_ROOT, RUNNER_ENV_FILE) → temp"
  fi
  # PI_EXTENSIONS_SRC (HYP-389) cũng là đường dẫn ĐỌC ⇒ rewrite mềm, cùng lý do:
  # bản trước HYP-389 không có hằng này và case classifier phải FAIL, không giết
  # cả file test.
  if grep -qxF "PI_EXTENSIONS_SRC=$CASE_DIR/image-pi-extensions" "$CASE_DIR/entrypoint.sh"; then
    ok "$1: rewrite 6 hằng số đường dẫn (thêm PI_EXTENSIONS_SRC) → temp"
  else
    printf 'NOTE  %s: entrypoint không có hằng PI_EXTENSIONS_SRC (bản trước HYP-389) — case classifier sẽ FAIL\n' "$1"
  fi
}

# run_case [ENV=VAL ...] — chạy entrypoint trong env rỗng (env -i).
# stdout/stderr vào $CASE_DIR/out.log, $CASE_DIR/err.log; trả lại exit code của
# entrypoint mà không để `set -e` của test giết luôn test.
# Test phải chạy được trên máy có /usr/local/lib/pi-runner (vd runner thật): nếu
# không tắt, entrypoint start memory-brake thật trong background, nó ghi log vào
# $HOME/.pi-runner của case và giữ cây temp ⇒ cleanup rm fail. Trên CI thư mục đó
# không có nên brake không bao giờ start; tắt ở đây để hai môi trường chạy cùng
# một đường.
run_case() {
  local rc=0
  env -i \
    PATH="$STUB_BIN:/usr/local/bin:/usr/bin:/bin" \
    HOME="$CASE_DIR/home" \
    STUB_ARGV="$CASE_ARGV" \
    PI_MEM_BRAKE_DISABLE=1 \
    "$@" \
    bash "$CASE_DIR/entrypoint.sh" > "$CASE_DIR/out.log" 2> "$CASE_DIR/err.log" \
    || rc=$?
  return "$rc"
}

expect_fail_with() { # expect_fail_with <rc> <file> <substring> <mô tả>
  local rc=$1 file=$2 want=$3 desc=$4
  if [ "$rc" -eq 0 ]; then
    bad "$desc (entrypoint exit 0, phải fail)"
  elif grep -qF -- "$want" "$file"; then
    ok "$desc"
  else
    bad "$desc (không thấy '$want' trong $(basename "$file"))"
  fi
}

# ── Case 1: thiếu MULTICA_SERVER_URL → fail rõ ràng ──────────
new_case missing-server-url
rc=0
run_case || rc=$?
expect_fail_with "$rc" "$CASE_DIR/err.log" "MULTICA_SERVER_URL is required" \
  "case1 thiếu MULTICA_SERVER_URL: exit != 0 + message đúng"

# ── Case 2: chỉ MULTICA_SERVER_URL + PAT → đi tới daemon ─────
new_case minimal-env
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ]; then
  ok "case2 chỉ server URL + PAT: exit 0"
else
  bad "case2 chỉ server URL + PAT: exit $rc (log: $(tail -3 "$CASE_DIR/err.log" | tr '\n' ' '))"
fi
if grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case2 log có 'starting daemon'"
else
  bad "case2 log không có 'starting daemon'"
fi
if [ -s "$CASE_ARGV" ]; then
  ok "case2 stub multica có được gọi ($(wc -l < "$CASE_ARGV" | tr -d ' ') lần)"
else
  bad "case2 stub multica không được gọi lần nào"
fi
if grep -q "workspace switch" "$CASE_ARGV"; then
  bad "case2 argv có 'workspace switch' (không được chọn workspace)"
else
  ok "case2 argv không có 'workspace switch'"
fi
last_call=$(tail -n 1 "$CASE_ARGV")
if [ "$last_call" = "multica daemon start --foreground --no-auto-update" ]; then
  ok "case2 lệnh cuối là daemon start --foreground --no-auto-update"
else
  bad "case2 lệnh cuối sai: '$last_call'"
fi
# Dòng log quan sát workspace phải best-effort, không làm chết container.
if command -v jq >/dev/null 2>&1; then
  if grep -qF "workspaces      = 2 (PAT-scoped)" "$CASE_DIR/out.log"; then
    ok "case2 log số workspace từ PAT (2)"
  else
    bad "case2 không log đúng số workspace (thiếu 'workspaces      = 2 (PAT-scoped)')"
  fi
else
  if grep -qF "(PAT-scoped)" "$CASE_DIR/out.log"; then
    ok "case2 log dòng workspace (không có jq trên host → count 'unknown' chấp nhận)"
  else
    bad "case2 không log dòng workspace"
  fi
fi

if grep -qF "WARN: pi_models" "$CASE_DIR/out.log"; then
  ok "case2 không có /run/pi-models: WARN rồi đi tiếp (không chết)"
else
  bad "case2 thiếu WARN pi_models khi không có thư mục model"
fi

# ── Case 3: login fail → fail rõ ràng ───────────────────────
new_case login-fails
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid STUB_LOGIN_FAIL=1 || rc=$?
expect_fail_with "$rc" "$CASE_DIR/err.log" "multica login failed" \
  "case3 login fail: exit != 0 + 'multica login failed'"
if grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  bad "case3 vẫn đi tới daemon dù login fail"
else
  ok "case3 không đi tới daemon khi login fail"
fi

# ── Case 4: không PAT + auth status fail → fail rõ ràng ─────
new_case auth-fails
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid STUB_AUTH_FAIL=1 || rc=$?
expect_fail_with "$rc" "$CASE_DIR/err.log" "auth failed" \
  "case4 auth status fail: exit != 0 + 'auth failed'"

# ── Case 5: workspace list fail vẫn phải sống (best-effort) ─
new_case workspace-list-fails
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid STUB_WORKSPACE_FAIL=1 || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case5 workspace list fail: daemon vẫn start (log count best-effort)"
else
  bad "case5 workspace list fail làm chết container (exit $rc)"
fi

# ── Case 6: có env file → biến đi tới process `daemon start` ─
new_case env-file-present
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
printf 'RUNNER_TEST_MARKER=present\n# comment\n\n' > "$CASE_ENV_FILE"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ]; then
  ok "case6 có env file: exit 0"
else
  bad "case6 có env file: exit $rc (log: $(tail -3 "$CASE_DIR/err.log" | tr '\n' ' '))"
fi
if grep -qF "env_file        = $CASE_ENV_FILE (1 keys)" "$CASE_DIR/out.log"; then
  ok "case6 log env_file có đường dẫn + đúng số key (1, bỏ comment/dòng trống)"
else
  bad "case6 log không có 'env_file = ... (1 keys)'"
fi
# Đây là hành vi thật cần kiểm: biến từ file có mặt trong env của daemon.
if grep -qxF 'daemon-env=present' "$CASE_ARGV"; then
  ok "case6 biến từ env file đi tới process daemon start (daemon-env=present)"
else
  bad "case6 daemon start không thấy biến từ env file ($(grep '^daemon-env=' "$CASE_ARGV" | tr '\n' ' '))"
fi
last_call=$(tail -n 1 "$CASE_ARGV")
if [ "$last_call" = "multica daemon start --foreground --no-auto-update" ]; then
  ok "case6 lệnh cuối vẫn là daemon start"
else
  bad "case6 lệnh cuối sai: '$last_call'"
fi

# ── Case 7: không có env file → WARN, vẫn start ────────
new_case env-file-missing
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
sed -i "s|^RUNNER_ENV_FILE=.*|RUNNER_ENV_FILE=$CASE_DIR/absent/runner.env|" "$CASE_DIR/entrypoint.sh"
grep -qxF "RUNNER_ENV_FILE=$CASE_DIR/absent/runner.env" "$CASE_DIR/entrypoint.sh" \
  || bad "case7 rewrite RUNNER_ENV_FILE sang path không tồn tại thất bại"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case7 không có env file: vẫn 'starting daemon', exit 0"
else
  bad "case7 không có env file làm chết container (exit $rc)"
fi
if grep -qF "WARN: env_file" "$CASE_DIR/out.log"; then
  ok "case7 log có WARN env_file"
else
  bad "case7 không log WARN env_file"
fi
if grep -qF "env_file        =" "$CASE_DIR/out.log"; then
  bad "case7 vẫn log env_file thành công dù file không tồn tại"
else
  ok "case7 không log env_file thành công"
fi

# ── Case 8: file nhắc biến chưa set → không chết vì set -u ───
new_case env-file-undef
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
# shellcheck disable=SC2016  # ${...} phải literal: đây là nội dung file, không phải shell hiện tại
printf 'RUNNER_TEST_MARKER=${RUNNER_UNDEFINED_VALUE_XYZ}-tail\n' > "$CASE_ENV_FILE"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ]; then
  ok "case8 biến chưa set trong env file: exit 0 (không chết vì set -u)"
else
  bad "case8 biến chưa set trong env file làm chết container (exit $rc)"
fi
if grep -qxF 'daemon-env=-tail' "$CASE_ARGV"; then
  ok "case8 daemon-env = '-tail' (biến chưa set được coi là rỗng)"
else
  bad "case8 daemon-env sai: '$(grep '^daemon-env=' "$CASE_ARGV" | tr '\n' ' ')'"
fi

# ── Case 9: MULTICA_SERVER_URL do env file cung cấp ─────
new_case server-url-from-file
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
printf 'MULTICA_SERVER_URL=https://stub.invalid\n' > "$CASE_ENV_FILE"
rc=0
run_case || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case9 MULTICA_SERVER_URL từ env file: start được (block env file đứng trước check)"
else
  bad "case9 MULTICA_SERVER_URL từ env file không dùng được (exit $rc)"
fi

# ── Case 10: $HOME/.pi/agent tồn tại nhưng KHÔNG ghi được → FATAL + chẩn đoán ──
# Đây là đúng trạng thái đã làm node thứ 3 của HYP-319 chết: pi (uid 1000) cần
# mkdir `trust.json.lock` BÊN TRONG `$HOME/.pi/agent`; thư mục do root tạo
# (root:root 0755) ⇒ EACCES. Test chạy bằng user thường nên mô phỏng bằng 0555
# do chính nó sở hữu — cùng một điều kiện kernel: không có quyền ghi.
# Trên code trước HYP-320, case này PHẢI FAIL: entrypoint đi tiếp tới `daemon
# start`, tức container "start được" rồi pi nổ ở tầng Bun.
new_case pi-agent-not-writable
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/home/.pi/agent"
chmod 0555 "$CASE_DIR/home/.pi/agent"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
chmod 0755 "$CASE_DIR/home/.pi/agent" 2>/dev/null || true
# stdout KHÔNG được có "starting daemon": lỗi phải nổ trước daemon.
if grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  bad "case10 .pi/agent không ghi được mà entrypoint vẫn đi tới daemon (pi sẽ nổ EACCES trust.json.lock sau đó)"
else
  ok "case10 .pi/agent không ghi được: không đi tới daemon"
fi
if [ "$rc" -ne 0 ]; then
  ok "case10 .pi/agent không ghi được: exit $rc (!= 0)"
else
  bad "case10 .pi/agent không ghi được: exit 0, container start rồi pi chết sau đó"
fi
if grep -q 'FATAL' "$CASE_DIR/err.log"; then
  ok "case10 có dòng FATAL trên stderr"
else
  bad "case10 không có dòng FATAL (stderr: $(tr '\n' ' ' < "$CASE_DIR/err.log" | tail -c 300))"
fi
# Thông điệp phải nói ĐÚNG path — không chỉ "permission denied" chung chung.
if grep -qF "$CASE_DIR/home/.pi/agent" "$CASE_DIR/err.log"; then
  ok "case10 thông điệp FATAL nêu đúng đường dẫn \$HOME/.pi/agent"
else
  bad "case10 thông điệp FATAL không nêu đường dẫn \$HOME/.pi/agent"
fi
# + owner/mode, để không phải round-trip hỏi user `ls -ld`.
if grep -qE 'owner=[^ ]+ mode=[^ )]+' "$CASE_DIR/err.log"; then
  ok "case10 thông điệp FATAL có owner/mode ($(grep -oE 'owner=[^ ]+ mode=[^ )]+' "$CASE_DIR/err.log" | head -1))"
else
  bad "case10 thông điệp FATAL thiếu owner/mode"
fi
if grep -qF "ls -ld $CASE_DIR/home/.pi/agent" "$CASE_DIR/out.log"; then
  ok "case10 log chẩn đoán có 'ls -ld \$HOME/.pi/agent' (owner/mode thật)"
else
  bad "case10 log chẩn đoán thiếu ls -ld \$HOME/.pi/agent"
fi
if grep -qF "uid $(id -u)" "$CASE_DIR/err.log"; then
  ok "case10 thông điệp FATAL nêu uid đang chạy"
else
  bad "case10 thông điệp FATAL không nêu uid"
fi
if [ -s "$CASE_ARGV" ] && grep -q 'daemon start' "$CASE_ARGV"; then
  bad "case10 stub multica nhận 'daemon start' dù preflight fail"
else
  ok "case10 stub multica không nhận 'daemon start'"
fi

# ── Case 11: $HOME/.pi có nhưng KHÔNG ghi được, .pi/agent chưa có → FATAL ──
# Nhánh còn lại của preflight: chính `mkdir -p $HOME/.pi/agent` fail (kubelet
# chưa từng tạo .pi/agent, nhưng .pi thuộc root ⇒ uid 1000 không tạo được).
new_case pi-dir-not-writable
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/home/.pi"
chmod 0555 "$CASE_DIR/home/.pi"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
chmod 0755 "$CASE_DIR/home/.pi" 2>/dev/null || true
if [ "$rc" -ne 0 ] && grep -q 'FATAL' "$CASE_DIR/err.log" && ! grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case11 .pi không ghi được: exit != 0 + FATAL + không tới daemon"
else
  bad "case11 .pi không ghi được: exit $rc, FATAL=$(grep -c FATAL "$CASE_DIR/err.log" || true), daemon=$(grep -c 'starting daemon' "$CASE_DIR/out.log" || true)"
fi
if grep -qE 'owner=[^ ]+ mode=[^ )]+' "$CASE_DIR/err.log"; then
  ok "case11 thông điệp FATAL có owner/mode của thư mục cha"
else
  bad "case11 thông điệp FATAL thiếu owner/mode"
fi

# ── Case 12 (âm bản của 10): writable ⇒ đi tới daemon bình thường ──
# Không có case này thì "preflight fail-fast" có thể đạt bằng cách die luôn.
new_case pi-agent-writable
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/home/.pi/agent"
chmod 0755 "$CASE_DIR/home/.pi/agent"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case12 .pi/agent writable: exit 0 + 'starting daemon'"
else
  bad "case12 .pi/agent writable: exit $rc (err: $(tr '\n' ' ' < "$CASE_DIR/err.log" | tail -c 200))"
fi
for d in "$CASE_DIR/home/.pi/agent" "$CASE_DIR/home/.multica" "$CASE_DIR/ws"; do
  if grep -qF "dir_writable    = $d" "$CASE_DIR/out.log"; then
    ok "case12 log dir_writable cho ${d#"$CASE_DIR/"}"
  else
    bad "case12 log thiếu 'dir_writable    = $d'"
  fi
done
# Thư mục thử phải được dọn: không để rác lại trong $HOME/.pi/agent.
# HYP-335: here-string thay `ls | grep -q`. Dưới `set -o pipefail`, `grep -q` thoát
# ngay khi khớp ⇒ `ls` nhận SIGPIPE (141) ⇒ pipeline non-zero ⇒ test báo "còn sót
# .write-probe" trong khi thực ra KHÔNG còn. Đo: 0/9600 trên thư mục nhỏ như case
# này, nhưng 21% (2055/19200) khi thư mục có ~3000 entry ⇒ cùng một lớp lỗi.
if grep -q 'write-probe' <<<"$(ls -a "$CASE_DIR/home/.pi/agent")"; then
  bad "case12 còn sót thư mục .write-probe trong \$HOME/.pi/agent"
else
  ok "case12 không để lại thư mục thử trong \$HOME/.pi/agent"
fi

# ── Case 12b: $HOME/.multica không ghi được → cùng preflight, cùng FATAL ──
# Cùng một lỗi subPath ownership: daemon ghi credential/cache ở đây, nên phải
# fail-fast giống .pi/agent chứ không để `multica login` chết khó hiểu sau đó.
new_case multica-dir-not-writable
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/home/.multica"
chmod 0555 "$CASE_DIR/home/.multica"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
chmod 0755 "$CASE_DIR/home/.multica" 2>/dev/null || true
if [ "$rc" -ne 0 ] \
   && grep -qF "$CASE_DIR/home/.multica không ghi được bởi uid" "$CASE_DIR/err.log" \
   && ! grep -qF "dir_writable    = $CASE_DIR/home/.multica" "$CASE_DIR/out.log"; then
  ok "case12b .multica không ghi được: exit != 0 + FATAL nêu đúng thư mục + uid"
else
  bad "case12b .multica không ghi được: exit $rc (err: $(tr '\n' ' ' < "$CASE_DIR/err.log" | tail -c 200))"
fi

# ── Case 13: ConfigMap pi-models → copy vào $HOME/.pi/agent bằng uid 1000 ──
# Đây là fix cho biến thể (A) của HYP-319: kubelet KHÔNG còn phải tạo
# $HOME/.pi/agent bằng root để đặt file mount; file được copy từ đường dẫn trung
# tính (/run/pi-models) vào thư mục do uid 1000 sở hữu, và phải GHI ĐƯỢC
# (ConfigMap 0444 readOnly, bản copy thì không).
new_case pi-models-copy
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/pi-models"
printf '{"providers":{"stub":true}}\n' > "$CASE_DIR/pi-models/models.json"
printf '{"theme":"stub"}\n' > "$CASE_DIR/pi-models/settings.json"
# 0444 + root-owned là hình dạng thật của file mount từ ConfigMap; test chạy
# bằng uid 1000 nên chỉ cần đọc được (fsGroup 1000 trong production).
chmod 0444 "$CASE_DIR/pi-models/models.json" "$CASE_DIR/pi-models/settings.json"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case13 có pi-models: vẫn đi tới daemon (exit 0)"
else
  bad "case13 có pi-models: exit $rc"
fi
if grep -qF "pi_models       = $CASE_DIR/pi-models (2 file(s)" "$CASE_DIR/out.log"; then
  ok "case13 log pi_models nêu đúng 2 file đã copy"
else
  bad "case13 log pi_models sai (got: $(grep -F 'pi_models' "$CASE_DIR/out.log" | tr '\n' ' '))"
fi
for f in models.json settings.json; do
  if cmp -s "$CASE_DIR/pi-models/$f" "$CASE_DIR/home/.pi/agent/$f"; then
    ok "case13 $f copy đúng nội dung vào \$HOME/.pi/agent"
  else
    bad "case13 $f không được copy vào \$HOME/.pi/agent"
  fi
  if [ -w "$CASE_DIR/home/.pi/agent/$f" ]; then
    ok "case13 $f trong \$HOME/.pi/agent ghi được bởi uid 1000"
  else
    bad "case13 $f trong \$HOME/.pi/agent vẫn read-only"
  fi
done
# Đảo lại: ConfigMap rỗng/không có file ⇒ WARN, không chết (tương thích ngược).
new_case pi-models-empty
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/pi-models"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case13b pi-models rỗng: vẫn start (không die)"
else
  bad "case13b pi-models rỗng làm chết container (exit $rc)"
fi

# ── Case 14: rác `.write-probe.<pid>` còn sót ⇒ WARN + thử tên khác, KHÔNG FATAL ──
# `mkdir` fail vì TÊN ĐÃ TỒN TẠI không phải lỗi quyền. PID bị tái sử dụng (entrypoint
# là con của tini) nên một lần start bị kill giữa mkdir và rmdir để lại đúng tên đó;
# nếu preflight FATAL vì nó, thông điệp tự mâu thuẫn (owner=agent mode=755 mà bảo
# "không ghi được") và đẩy user đi chown một thư mục vốn đã đúng.
# Mô phỏng chính xác: chèn vào bản copy (chạy cùng PID) một lần tạo rác TRƯỚC khi
# tới preflight, y như lần chạy trước để lại.
new_case probe-leftover
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
sed -i '2i mkdir -p "$HOME/.pi/agent" "$HOME/.pi/agent/.write-probe.$$" 2>/dev/null || true' \
  "$CASE_DIR/entrypoint.sh"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case14 còn rác .write-probe.<pid>: vẫn start được (exit 0)"
else
  bad "case14 rác .write-probe.<pid> làm FATAL oan (exit $rc, err: $(grep -F 'FATAL' "$CASE_DIR/err.log" | head -1))"
fi
if grep -qF 'FATAL' "$CASE_DIR/err.log"; then
  bad "case14 có dòng FATAL dù thư mục ghi được (rác bị coi là lỗi quyền)"
else
  ok "case14 thư mục ghi được: không FATAL"
fi
if grep -qF 'đã tồn tại' "$CASE_DIR/out.log"; then
  ok "case14 log WARN nêu rác còn sót (không im lặng bỏ qua)"
else
  bad "case14 không log WARN về .write-probe còn sót"
fi
# HYP-335: cùng lớp SIGPIPE như trên — `find` bị đóng pipe khi grep -q khớp.
if grep -q . <<<"$(find "$CASE_DIR/home/.pi/agent" -maxdepth 1 -name '.write-probe*')"; then
  bad "case14 còn sót thư mục .write-probe trong \$HOME/.pi/agent sau khi start"
else
  ok "case14 không để lại .write-probe trong \$HOME/.pi/agent"
fi

# ── Case 15 (HYP-389, HYP-392): extension bake trong image → $HOME/.pi/agent/extensions ──
# Pi chỉ tự load extension từ ~/.pi/agent/extensions/*.ts. Image KHÔNG được chứa
# sẵn file ở đó (/home/agent/.pi là subPath của PVC nên bị che), nên entrypoint
# phải copy từ đường bake ngoài $HOME — và phải copy được bằng uid 1000.
# Từ HYP-392 thư mục có HAI extension (classifier engine + trần thời gian bash),
# nên case này dựng đúng hình dạng 2 file của image thật.
new_case classifier-extension-copy
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/image-pi-extensions"
printf 'export default function () {}\n' > "$CASE_DIR/image-pi-extensions/router-classifier.ts"
printf 'export default function () {}\n' > "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts"
# Hình dạng THẬT của image sau HYP-389: thư mục `0755`, file `0644`. Đặt mode
# TƯỜNG MINH, không phó mặc `mkdir -p` (mode phụ thuộc umask của máy chạy test).
# Trước đây case này để thư mục 0755 do `mkdir -p` và chỉ chmod FILE, nên nó dựng
# đúng hình dạng TÌNH CỜ chứ không phải có chủ ý — và bản thân nó không chứng
# minh được rằng bit `x` của thư mục là thứ quyết định. Cặp case15 (0755 ⇒ copy
# được) ↔ case15g (0644 ⇒ không copy được) mới là phép thử của tính chất đó.
chmod 0755 "$CASE_DIR/image-pi-extensions"
chmod 0644 "$CASE_DIR/image-pi-extensions/router-classifier.ts" "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts"
# Tiền đề: uid hiện tại phải traverse được thư mục — nếu không, case này không
# còn là "hình dạng đúng" và phần PASS bên dưới sẽ vô nghĩa.
if [ "$(stat -c '%a' "$CASE_DIR/image-pi-extensions")" = 755 ] \
   && [ -f "$CASE_DIR/image-pi-extensions/router-classifier.ts" ] \
   && [ -f "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts" ]; then
  ok "case15 tiền đề: thư mục nguồn 0755 + 2 file 0644 = hình dạng thật của image"
else
  bad "case15 tiền đề sai: mode thư mục nguồn không phải 0755 hoặc không stat được file"
fi
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15 có engine trong image: vẫn đi tới daemon (exit 0)"
else
  bad "case15 có engine trong image: exit $rc (err: $(tr '\n' ' ' < "$CASE_DIR/err.log" | tail -c 200))"
fi
# Không có classifiers.json là trạng thái bình thường: engine vẫn phải được cài,
# vì extension tự bỏ qua khi thiếu config (đã kiểm ở classifier_extension_test.sh).
if cmp -s "$CASE_DIR/image-pi-extensions/router-classifier.ts" "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts"; then
  ok "case15 engine được copy vào \$HOME/.pi/agent/extensions (kể cả khi KHÔNG có classifiers.json)"
else
  bad "case15 engine KHÔNG được copy vào \$HOME/.pi/agent/extensions — extension sẽ không load"
fi
# HYP-392: extension THỨ HAI phải tới nơi cùng lúc. Một vòng lặp chỉ copy file
# đầu tiên (hoặc `basename` sai) vẫn xanh ở assertion trên.
if cmp -s "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts" "$CASE_DIR/home/.pi/agent/extensions/bash-timeout-guard.ts"; then
  ok "case15 extension thứ hai (bash-timeout-guard.ts) cũng được copy nguyên byte"
else
  bad "case15 bash-timeout-guard.ts KHÔNG được copy vào \$HOME/.pi/agent/extensions — mất trần thời gian bash"
fi
if grep -qF "pi_extension    = " "$CASE_DIR/out.log" \
   && grep -qF "router-classifier.ts" <<<"$(grep -F 'pi_extension    =' "$CASE_DIR/out.log")" \
   && grep -qF "bash-timeout-guard.ts" <<<"$(grep -F 'pi_extension    =' "$CASE_DIR/out.log")"; then
  ok "case15 log liệt kê tên CẢ HAI file đã cài (không chỉ con số tổng)"
else
  bad "case15 log pi_extension không liệt kê đủ hai file ('$(grep -F 'pi_extension' "$CASE_DIR/out.log" | tr '\n' ' ')')"
fi
if [ -w "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts" ]; then
  ok "case15 bản copy trong \$HOME ghi được bởi uid 1000"
else
  bad "case15 bản copy trong \$HOME vẫn read-only"
fi
if grep -qF "pi_extensions   = $CASE_DIR/image-pi-extensions (2 file(s)" "$CASE_DIR/out.log"; then
  ok "case15 log pi_extensions nêu đúng 2 file đã copy"
else
  bad "case15 log pi_extensions sai (got: $(grep -F 'pi_extensions' "$CASE_DIR/out.log" | tr '\n' ' '))"
fi

# ── Case 15b: classifiers.json cạnh models/settings → copy + WARN khi thiếu +codemode ──
new_case classifier-config-copy
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/pi-models" "$CASE_DIR/image-pi-extensions"
printf '{"providers":{"router-classifier":{"baseUrl":"https://router.invalid/v1"}}}\n' \
  > "$CASE_DIR/pi-models/classifiers.json"
printf '{"theme":"stub"}\n' > "$CASE_DIR/pi-models/settings.json"
printf 'export default function () {}\n' > "$CASE_DIR/image-pi-extensions/router-classifier.ts"
chmod 0444 "$CASE_DIR/pi-models/classifiers.json" "$CASE_DIR/pi-models/settings.json"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15b có classifiers.json: vẫn đi tới daemon (exit 0)"
else
  bad "case15b có classifiers.json: exit $rc"
fi
if cmp -s "$CASE_DIR/pi-models/classifiers.json" "$CASE_DIR/home/.pi/agent/classifiers.json"; then
  ok "case15b classifiers.json được copy vào \$HOME/.pi/agent"
else
  bad "case15b classifiers.json KHÔNG được copy vào \$HOME/.pi/agent"
fi
if [ -w "$CASE_DIR/home/.pi/agent/classifiers.json" ]; then
  ok "case15b bản copy classifiers.json ghi được bởi uid 1000"
else
  bad "case15b bản copy classifiers.json vẫn read-only"
fi
# Codemode là đường duy nhất agent gọi tới classifier: thiếu nó phải thấy WARN rõ,
# nếu không tính năng sẽ "im lặng không tồn tại" sau khi deploy.
if grep -qF 'THIẾU "defaultTools": ["+codemode"]' "$CASE_DIR/out.log"; then
  ok "case15b settings.json thiếu +codemode: có WARN nêu đúng dòng cần thêm"
else
  bad "case15b settings.json thiếu +codemode nhưng không WARN"
fi

# ── Case 15c: JSON hỏng vẫn copy nguyên byte (extension tự WARN, không phải entrypoint) ──
# Entrypoint không được bắt đầu parse JSON: nó không phải chỗ chịu trách nhiệm về
# schema, và một file hỏng phải tới được extension (nơi có WARN chẩn đoán).
new_case classifier-config-broken
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/pi-models"
printf '{"providers": {' > "$CASE_DIR/pi-models/classifiers.json"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15c classifiers.json JSON hỏng: container vẫn start (exit 0)"
else
  bad "case15c classifiers.json JSON hỏng làm chết container (exit $rc)"
fi
if cmp -s "$CASE_DIR/pi-models/classifiers.json" "$CASE_DIR/home/.pi/agent/classifiers.json"; then
  ok "case15c file hỏng được copy nguyên byte (extension WARN, không phải entrypoint)"
else
  bad "case15c entrypoint không copy file hỏng (hoặc sửa nội dung)"
fi

# ── Case 15d: thiếu engine + thiếu config → WARN rồi vẫn start ──
new_case classifier-absent
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
# CASE_DIR/image-pi-extensions không tồn tại; không có $CASE_DIR/pi-models.
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15d không engine, không config: vẫn start (contract 'chỉ cần server URL + PAT' giữ nguyên)"
else
  bad "case15d không engine, không config làm chết container (exit $rc)"
fi
if grep -qF 'WARN: pi_extensions' "$CASE_DIR/out.log"; then
  ok "case15d log có WARN pi_extensions (không im lặng)"
else
  bad "case15d không log WARN pi_extensions"
fi
if [ -e "$CASE_DIR/home/.pi/agent/classifiers.json" ]; then
  bad "case15d tạo classifiers.json dù không có nguồn"
else
  ok "case15d không tạo classifiers.json khi không có nguồn"
fi

# ── Case 15e: có classifiers.json nhưng KHÔNG cài được engine → WARN to ──
new_case classifier-config-without-engine
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/pi-models"
printf '{"providers":{}}\n' > "$CASE_DIR/pi-models/classifiers.json"
printf '{"defaultTools":["+codemode"]}\n' > "$CASE_DIR/pi-models/settings.json"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15e có config thiếu engine: vẫn start (exit 0)"
else
  bad "case15e có config thiếu engine làm chết container (exit $rc)"
fi
if grep -qF 'classifier sẽ không hoạt động' "$CASE_DIR/out.log"; then
  ok "case15e cảnh báo classifiers.json sẽ không hoạt động khi thiếu engine"
else
  bad "case15e im lặng khi có config mà không có engine"
fi
if grep -qF 'THIẾU "defaultTools"' "$CASE_DIR/out.log"; then
  bad "case15e WARN +codemode xuất hiện dù settings.json đã có +codemode"
else
  ok "case15e settings.json có +codemode: không WARN oan"
fi

# ── Case 15f: nguồn extension rỗng → 0 file, không bịa, vẫn start ──
new_case classifier-source-empty
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/image-pi-extensions"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15f nguồn extension rỗng: vẫn start (exit 0)"
else
  bad "case15f nguồn extension rỗng làm chết container (exit $rc)"
fi
if grep -qF "pi_extensions   = $CASE_DIR/image-pi-extensions (0 file(s)" "$CASE_DIR/out.log"; then
  ok "case15f log nêu 0 file (không bịa)"
else
  bad "case15f log pi_extensions sai khi nguồn rỗng"
fi

# ── Case 15f2 (HYP-392): một file copy được, một file lỗi → KHÔNG chết container ──
# Bối cảnh: từ HYP-392 thư mục nguồn có 2 extension. Nếu `cp` của file thứ hai
# hỏng (file không đọc được, đĩa đầy, PVC chuyển read-only giữa vòng lặp) thì
# file thứ nhất vẫn phải được cài, container vẫn phải start, và log phải nói rõ
# file NÀO hỏng — im lặng bỏ qua là mất một cơ chế mà không ai biết.
#
# Cách ép lỗi đúng MỘT file: file nguồn thứ hai mode 0000 ⇒ `cp` fail EACCES,
# trong khi `[ -f "$f" ]` vẫn đúng (stat chỉ cần quyền trên thư mục). Chạy bằng
# root thì CAP_DAC_OVERRIDE làm phép thử vô nghĩa, nên case tự nói ra.
new_case classifier-extension-partial
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/image-pi-extensions"
printf 'export default function () {}\n' > "$CASE_DIR/image-pi-extensions/router-classifier.ts"
printf 'export default function () {}\n' > "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts"
chmod 0755 "$CASE_DIR/image-pi-extensions"
chmod 0644 "$CASE_DIR/image-pi-extensions/router-classifier.ts"
chmod 0000 "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts"
# Tiền đề: thư mục vẫn liệt kê được (nếu không thì entrypoint bỏ qua cả hai file
# và case này kiểm nhầm nhánh), và file kia THẬT SỰ không đọc được.
if [ ! -r "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts" ] \
   && [ -f "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts" ]; then
  ok "case15f2 tiền đề: một file đọc được, một file nguồn 0000 (đúng hình dạng 'một file lỗi')"
else
  printf 'NOTE  case15f2 chạy bằng uid %s ⇒ file 0000 vẫn đọc được (root/CAP_DAC_OVERRIDE); chỉ kiểm nhánh không-die\n' "$(id -u)"
fi
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15f2 một extension copy lỗi: vẫn start (exit 0) — không die vì một extension"
else
  bad "case15f2 một extension copy lỗi làm chết container (exit $rc)"
fi
if [ -f "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts" ]; then
  ok "case15f2 file copy được KHÔNG bị bỏ vì file kia lỗi (vòng lặp không dừng)"
else
  bad "case15f2 file copy được bị mất khi file khác lỗi — một extension hỏng kéo theo cả cái tốt"
fi
if [ -r "$CASE_DIR/image-pi-extensions/bash-timeout-guard.ts" ]; then
  # Nhánh root: file 0000 vẫn copy được ⇒ hai file, và điều đó cũng phải đúng log.
  if grep -qF "pi_extensions   = $CASE_DIR/image-pi-extensions (2 file(s)" "$CASE_DIR/out.log"; then
    ok "case15f2 (root) cả 2 file copy được ⇒ log nêu 2 file"
  else
    bad "case15f2 (root) log pi_extensions sai ('$(grep -F 'pi_extensions' "$CASE_DIR/out.log" | tr '\n' ' ')')"
  fi
else
  if grep -qF "pi_extensions   = $CASE_DIR/image-pi-extensions (1 file(s)" "$CASE_DIR/out.log"; then
    ok "case15f2 log đếm đúng 1 file cài được (không bịa 2)"
  else
    bad "case15f2 log pi_extensions sai ('$(grep -F 'pi_extensions' "$CASE_DIR/out.log" | tr '\n' ' ')')"
  fi
  if grep -qF 'WARN: không copy được' "$CASE_DIR/out.log" \
     && grep -qF 'bash-timeout-guard.ts' <<<"$(grep -F 'không copy được' "$CASE_DIR/out.log")"; then
    ok "case15f2 WARN nêu ĐÚNG TÊN file hỏng"
  else
    bad "case15f2 không WARN đúng file hỏng ('$(grep -F 'không copy được' "$CASE_DIR/out.log" | tr '\n' ' ')')"
  fi
fi
# Từ HYP-392 mọi WARN của block 0d phải nói về "extension", không phải classifier:
# câu WARN sai địa chỉ làm người vận hành đi tìm lỗi ở chỗ không có lỗi.
if grep -qF 'classifier sẽ không có engine' "$CASE_DIR/out.log"; then
  bad "case15f2 WARN của block 0d vẫn nói 'classifier sẽ không có engine' — sai địa chỉ từ HYP-392"
else
  ok "case15f2 WARN của block 0d không nói về classifier (đúng địa chỉ: extension)"
fi

# ── Case 15g: nguồn engine 0644 (mất bit x) → KHÔNG copy được, phải nói đúng nguyên nhân ──
# Đây là đúng hình dạng lỗi đã làm job `image-contract` đỏ ở vòng đầu:
# `COPY --chmod=0644 pi-extensions/` áp 0644 cho cả THƯ MỤC đích ⇒ mất bit `x`
# (search). Glob `*.ts` VẪN khớp tên (còn bit `r` để list), nhưng `[ -f "$f" ]`
# trên từng entry trả false vì stat con cần quyền đi qua thư mục ⇒ engine không
# bao giờ được cài. Container vẫn start (đúng contract), nhưng nếu chỉ log
# "0 file(s)" thì người đọc tưởng "chưa cấu hình" trong khi thực ra image sai
# mode. Case này khẳng định entrypoint chỉ tên đúng nguyên nhân đó.
#
# CẶP ĐỐI CHỨNG với case15 (ngay đầu block): cùng một engine, cùng một file,
# chỉ khác mode của THƯ MỤC. case15 (0755) ⇒ `1 file(s)` + copy được;
# case15g (0644) ⇒ `0 file(s)` + KHÔNG copy được. Đó là phép thử duy nhất chứng
# minh "bit `x` của thư mục là thứ quyết định" — thứ mà ba lớp test cũ đều bỏ
# sót vì case15 chỉ chmod FILE và để `mkdir -p` tự chọn mode thư mục.
new_case classifier-source-not-traversable
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
mkdir -p "$CASE_DIR/image-pi-extensions"
printf '// engine\nexport default () => {};\n' > "$CASE_DIR/image-pi-extensions/router-classifier.ts"
chmod 0644 "$CASE_DIR/image-pi-extensions/router-classifier.ts"
# ĐÚNG mode mà `COPY --chmod=0644` sinh ra cho thư mục đích.
chmod 0644 "$CASE_DIR/image-pi-extensions"
# Tiền đề của case: chạy bằng uid 1000 thì thư mục này thật sự không dùng được.
# Nếu chạy bằng root (CAP_DAC_OVERRIDE) thì case sẽ vô nghĩa ⇒ nói rõ ra.
if [ -f "$CASE_DIR/image-pi-extensions/router-classifier.ts" ] \
   && [ "$(id -u)" != "0" ]; then
  bad "case15g tiền đề sai: uid $(id -u) vẫn stat được file trong thư mục 0644"
elif [ "$(id -u)" = "0" ]; then
  printf 'NOTE  case15g chạy bằng root ⇒ không mô phỏng được thiếu bit x; chỉ kiểm nhánh log\n'
fi
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case15g nguồn engine không traverse được: vẫn start (exit 0)"
else
  bad "case15g nguồn engine không traverse được làm chết container (exit $rc)"
fi
if grep -qF 'không traverse được' "$CASE_DIR/out.log"; then
  ok "case15g log nêu đúng nguyên nhân (thiếu bit x của thư mục), không chỉ '0 file(s)'"
else
  bad "case15g im lặng/không rõ nguyên nhân khi thư mục nguồn thiếu bit x (log: $(grep -F 'pi_extensions' "$CASE_DIR/out.log" | tr '\n' ' '))"
fi
if [ "$(id -u)" != "0" ]; then
  if [ -e "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts" ]; then
    bad "case15g vẫn copy được engine từ thư mục 0644 (phép thử vô nghĩa)"
  else
    ok "case15g không copy được engine từ thư mục 0644 (stat con EACCES) — đối chứng với case15"
  fi
  # Đối chứng ngược lại trong CÙNG một máy/id: đổi đúng một bit (x của thư mục)
  # là engine copy được. Nếu đoạn này cũng fail thì kết luận "0644 hỏng" ở trên
  # không chứng minh được gì (có thể hỏng vì lý do khác).
  chmod 0755 "$CASE_DIR/image-pi-extensions"
  new_case classifier-source-now-traversable
  printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
  mkdir -p "$CASE_DIR/image-pi-extensions"
  printf '// engine\nexport default () => {};\n' > "$CASE_DIR/image-pi-extensions/router-classifier.ts"
  chmod 0755 "$CASE_DIR/image-pi-extensions"
  chmod 0644 "$CASE_DIR/image-pi-extensions/router-classifier.ts"
  rc=0
  run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
  if [ "$rc" -eq 0 ] \
     && [ -f "$CASE_DIR/home/.pi/agent/extensions/router-classifier.ts" ]; then
    ok "case15g đối chứng: cùng file, thư mục 0755 ⇒ copy được (chỉ đổi bit x)"
  else
    bad "case15g đối chứng thất bại: thư mục 0755 mà vẫn không copy được (exit $rc)"
  fi
fi
chmod 0755 "$CASE_DIR/image-pi-extensions" 2>/dev/null || true

# ── Case 15h: chốt bất biến của DOCKERFILE, không chỉ của entrypoint ──
# Ba lớp test cũ đều xanh trong khi image hỏng, vì mỗi lớp nhìn một chỗ khác:
# entrypoint_test chỉ thấy mode của thư mục do CHÍNH NÓ dựng (qua PI_EXTENSIONS_SRC),
# classifier_extension_test chỉ kiểm logic engine, còn assertion trong Dockerfile
# chạy bằng root. Không lớp nào canh câu "Dockerfile phải tạo thư mục 0755".
# Case này đọc thẳng Dockerfile — không cần docker, không cần image — nên lỗi
# 0644 quay lại là đỏ ngay ở đây, kể cả trên máy không build được image.
DK="$REPO_ROOT/runners/pi/Dockerfile"
if grep -qE '^COPY --chmod=0755 pi-extensions/' "$DK"; then
  ok "case15h Dockerfile: thư mục engine COPY bằng --chmod=0755 (traverse được bởi uid 1000)"
else
  bad "case15h Dockerfile: thư mục engine KHÔNG dùng --chmod=0755 — 0644 làm mất bit x ⇒ engine không bao giờ được cài"
fi
# `.ts` không cần +x, và KHÔNG được để 0755 cho tất cả: phải có bước hạ quyền file.
# `-e` bắt buộc: pattern bắt đầu bằng `-`, không có nó grep hiểu là option và
# trả "không khớp" ⇒ guard đỏ oan (đã bị đúng một lần khi viết case này).
if grep -qE -e "-name '\*\.ts' -exec chmod 0644" "$DK"; then
  ok "case15h Dockerfile: file .ts được hạ về 0644 (không cấp +x cho code)"
else
  bad "case15h Dockerfile: thiếu bước chmod 0644 cho *.ts sau khi COPY 0755"
fi
# Assertion trong Dockerfile phải chạy bằng uid 1000: root bỏ qua kiểm tra quyền.
# GIỚI HẠN nói rõ: đây là guard TĨNH trên mặt chữ — nó bắt việc XOÁ khối
# `setpriv`, nhưng không bắt được một mutation tinh vi kiểu `true setpriv …`
# (chuỗi vẫn còn). Thứ bắt được đúng loại đó là lần chạy thật trong
# `image_contract_test.sh` (case5/case6 trên image, bằng uid 1000). Nêu ra để
# không ai đọc guard này thành "đã chứng minh assertion chạy đúng identity".
if grep -qE 'setpriv --reuid=1000' "$DK"; then
  ok "case15h Dockerfile: assertion engine chạy bằng uid 1000 (root sẽ xanh-giả)"
else
  bad "case15h Dockerfile: assertion engine chạy bằng root ⇒ xanh-giả với thư mục 0644"
fi


# ── Case 16 (HYP-456): variant khai tool bắt buộc mà image thiếu → FATAL ──
# Đây là lỗi mà "gặp vấn đề thì sửa sau" KHÔNG được phép im lặng: agent chạy
# trên image thiếu tool sẽ trả lời sai thay vì báo lỗi. Message phải có TÊN TOOL
# và TÊN VARIANT để người vận hành biết sửa gì.
new_case variant-required-missing
printf '%s\n' 'variant=orchestrator' 'required=pi cargo' 'guarded=' > "$CASE_VARIANT_CONF"
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ]; then
  bad "case16 thiếu tool bắt buộc: entrypoint exit 0 (phải chết ngay)"
elif grep -qF 'thiếu tool bắt buộc: cargo' "$CASE_DIR/err.log" \
   && grep -qF 'RUNNER_VARIANT=orchestrator' "$CASE_DIR/err.log"; then
  ok "case16 thiếu tool bắt buộc: FATAL nêu tên tool (cargo) + tên variant (orchestrator)"
else
  bad "case16 thiếu tool bắt buộc: message thiếu tên tool/variant ('$(tail -3 "$CASE_DIR/err.log" | tr '\n' ' ')')"
fi
if grep -q 'daemon start' "$CASE_ARGV"; then
  bad "case16 vẫn start daemon dù image thiếu tool bắt buộc"
else
  ok "case16 không start daemon khi image thiếu tool bắt buộc"
fi
if grep -qF 'RUNNER_VARIANT=orchestrator' "$CASE_DIR/out.log"; then
  ok "case16 RUNNER_VARIANT vẫn được in ra trong log khởi động (trước khi chết)"
else
  bad "case16 log khởi động không in RUNNER_VARIANT"
fi

# ── Case 17: đủ tool bắt buộc → start bình thường (kiểm không từ chối oan) ──
new_case variant-required-present
printf '%s\n' 'variant=engineer' 'required=pi pi-bolt multica git' 'guarded=' > "$CASE_VARIANT_CONF"
printf 'dummy-pat-not-a-secret\n' > "$CASE_DIR/multica-pat"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -eq 0 ] && grep -qF "starting daemon" "$CASE_DIR/out.log"; then
  ok "case17 đủ tool bắt buộc: exit 0 + tới daemon start (check không từ chối oan)"
else
  bad "case17 đủ tool bắt buộc: exit $rc (err: $(tail -2 "$CASE_DIR/err.log" | tr '\n' ' '))"
fi

# ── Case 18: RUNNER_VARIANT lệch image (pin nhầm digest) → FATAL ──────────
# Đây là hệ quả thật của việc deploy pin digest: tag đúng, digest sai ⇒ pod chạy
# image của variant khác. Phải dừng, không được "cứ chạy rồi xem".
new_case variant-mismatch
printf '%s\n' 'variant=editor' 'required=' 'guarded=' > "$CASE_VARIANT_CONF"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid RUNNER_VARIANT=orchestrator || rc=$?
if [ "$rc" -ne 0 ] && grep -qF "image này là variant 'editor'" "$CASE_DIR/err.log"; then
  ok "case18 RUNNER_VARIANT lệch image: FATAL nêu cả hai variant"
else
  bad "case18 RUNNER_VARIANT lệch image: exit $rc, không thấy 'image này là variant' (err: $(tail -2 "$CASE_DIR/err.log" | tr '\n' ' '))"
fi

# ── Case 19: tên variant lạ trong variant.conf → FATAL ────────────────
new_case variant-unknown
printf '%s\n' 'variant=god-mode' 'required=' 'guarded=' > "$CASE_VARIANT_CONF"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -ne 0 ] && grep -qF "không hợp lệ" "$CASE_DIR/err.log"; then
  ok "case19 variant lạ: FATAL (không đoán variant)"
else
  bad "case19 variant lạ: exit $rc, không thấy 'không hợp lệ'"
fi

# ── Case 20: không có variant.conf → FATAL, không đoán ────────────────
new_case variant-conf-missing
rm -f "$CASE_VARIANT_CONF"
rc=0
run_case MULTICA_SERVER_URL=https://stub.invalid || rc=$?
if [ "$rc" -ne 0 ] && grep -qF "không đọc được $CASE_VARIANT_CONF" "$CASE_DIR/err.log"; then
  ok "case20 thiếu variant.conf: FATAL (image không phải build từ Dockerfile variant)"
else
  bad "case20 thiếu variant.conf: exit $rc, không thấy 'không đọc được'"
fi

# ── Case 21 (AC4): gọi tool BỊ CẤM ⇒ exit 127 + tên tool + tên variant ────
# Guard là symlink `<tool>` → variant-guard, đứng sau gate-bin/rust-bin trên
# PATH. Đây là phép thử THẬT của cơ chế: chạy đúng file sắp được COPY vào image.
new_case variant-guard
GUARD_DIR="$CASE_DIR/guard"
mkdir -p "$GUARD_DIR"
cp "$REPO_ROOT/runners/pi/variant-guard" "$GUARD_DIR/variant-guard"
chmod +x "$GUARD_DIR/variant-guard"
printf '%s\n' 'variant=orchestrator' 'required=' 'guarded=cargo playwright tts' > "$CASE_VARIANT_CONF"
for guarded_tool in cargo playwright tts; do
  ln -sfn "$GUARD_DIR/variant-guard" "$GUARD_DIR/$guarded_tool"
  guard_rc=0
  guard_err=$(RUNNER_VARIANT_CONF="$CASE_VARIANT_CONF" "$GUARD_DIR/$guarded_tool" --version 2>&1 >/dev/null) || guard_rc=$?
  if [ "$guard_rc" -ne 0 ] \
     && grep -qF "'$guarded_tool'" <<<"$guard_err" \
     && grep -qF 'RUNNER_VARIANT=orchestrator' <<<"$guard_err"; then
    ok "case21 orchestrator gọi $guarded_tool: exit $guard_rc + nêu tên tool + tên variant"
  else
    bad "case21 orchestrator gọi $guarded_tool: exit $guard_rc, message thiếu tên tool/variant ('$guard_err')"
  fi
done
# Exit 127 chứ không phải 0/1: cùng mã với "command not found", để script gọi nó
# vẫn phân biệt được "tool không tồn tại" với "tool chạy và lỗi".
guard_rc=0
RUNNER_VARIANT_CONF="$CASE_VARIANT_CONF" "$GUARD_DIR/cargo" >/dev/null 2>&1 || guard_rc=$?
if [ "$guard_rc" -eq 127 ]; then
  ok "case21 guard exit 127 (đúng mã 'command not found', không phải 1)"
else
  bad "case21 guard exit $guard_rc, cần 127"
fi

# ── Case 22: Dockerfile thật sự có 3 target + khối cắt tool (guard TĨNH) ──
# Không cần docker: một Dockerfile bị sửa thành image một-khối (mất target) thì
# `docker build --target engineer` đỏ ngay ở CI, sau ~1 phút build — nhưng phải
# đỏ ngay ở đây, trước khi build.
DK="$REPO_ROOT/runners/pi/Dockerfile"
for variant_name in orchestrator engineer editor; do
  if grep -qxF "FROM base AS $variant_name" "$DK"; then
    ok "case22 Dockerfile có target '$variant_name' (FROM base AS $variant_name)"
  else
    bad "case22 Dockerfile thiếu target '$variant_name'"
  fi
done
if grep -qF -- '--only-shell chromium' "$DK"; then
  ok "case22 Dockerfile cài Chromium headless shell (--only-shell), không phải headed"
else
  bad "case22 Dockerfile không dùng --only-shell ⇒ 414 MiB headed chromium quay lại"
fi
if grep -qF '"rust-src ' "$DK"; then
  bad "case22 Dockerfile vẫn cài rust-src (83 MiB đã chốt bỏ ở HYP-456)"
else
  ok "case22 Dockerfile không cài rust-src"
fi
if grep -qE '^COPY --chmod=0755 variant-guard' "$DK"; then
  ok "case22 Dockerfile COPY variant-guard vào image (fail-closed khi gọi tool bị cấm)"
else
  bad "case22 Dockerfile không COPY variant-guard ⇒ tool bị cấm chỉ 'not found' trần"
fi
# Base KHÔNG được cài lại khối đã cắt: một dòng apt sót lại là 100+ MiB quay lại
# cho cả 3 variant (mỗi stage kế thừa base).
BASE_APT=$(sed -n '/^FROM node:22-bookworm-slim AS base$/,/^FROM base AS engineer$/p' "$DK" | grep -A3 'apt-get install' | tr -d '\\')
if grep -qE '(^|[[:space:]])(g\+\+|make|pkg-config|python3-pip|git-lfs|gdb|ffmpeg)([[:space:]]|$)' <<<"$BASE_APT"; then
  bad "case22 apt của base vẫn cài tool đã chốt cắt (g++/make/pkg-config/python3-pip/git-lfs/gdb/ffmpeg) — sẽ có mặt ở CẢ 3 variant"
else
  ok "case22 apt của base không còn tool đã cắt khỏi orchestrator"
fi

# ── Case 23: entrypoint kiểm variant TRƯỚC khi làm gì khác ──────────
# Nếu khối variant bị di chuyển xuống dưới, container sẽ login multica / tạo thư
# mục trên PVC rồi mới chết vì thiếu tool ⇒ đúng thứ "ồn ào nhưng muộn" cần tránh.
variant_line=$(grep -n '^RUNNER_VARIANT_CONF=' "$REPO_ROOT/runners/pi/entrypoint.sh" | cut -d: -f1 | head -n1)
section_0a=$(grep -n '^# ── 0a. Env file' "$REPO_ROOT/runners/pi/entrypoint.sh" | cut -d: -f1 | head -n1)
if [ -n "$variant_line" ] && [ -n "$section_0a" ] && [ "$variant_line" -lt "$section_0a" ]; then
  ok "case23 entrypoint kiểm variant trước khi đọc env file / login multica"
else
  bad "case23 khối variant không nằm trước §0a (variant_line=$variant_line, 0a=$section_0a)"
fi

echo
if [ "$FAILS" -ne 0 ]; then
  echo "RESULT: FAIL ($FAILS assertion(s) failed)" >&2
  exit 1
fi
echo "RESULT: PASS (9 behaviour/env-file cases + 4 preflight directory cases + 1 probe-collision case + 2 pi-models cases + 9 classifier-extension cases + 8 variant cases)"
