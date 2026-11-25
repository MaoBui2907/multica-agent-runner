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
ENTRYPOINT="$REPO_ROOT/runners/pi/entrypoint.sh"

[ -f "$ENTRYPOINT" ] || { echo "FAIL: không thấy $ENTRYPOINT" >&2; exit 1; }

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/entrypoint-test.XXXXXX")
FAILS=0
cleanup() { rm -rf "$TEST_ROOT"; }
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
  mkdir -p "$CASE_DIR/home" "$CASE_DIR/ws"
  : > "$CASE_ARGV"
  # Chỉ bốn hằng số đường dẫn; phần logic giữ nguyên byte-for-byte.
  sed \
    -e "s|^PAT_FILE=.*|PAT_FILE=$CASE_DIR/multica-pat|" \
    -e "s|^GH_TOKEN_FILE=.*|GH_TOKEN_FILE=$CASE_DIR/github-token|" \
    -e "s|^WS_ROOT=.*|WS_ROOT=$CASE_DIR/ws|" \
    -e "s|^RUNNER_ENV_FILE=.*|RUNNER_ENV_FILE=$CASE_ENV_FILE|" \
    "$ENTRYPOINT" > "$CASE_DIR/entrypoint.sh"
  chmod +x "$CASE_DIR/entrypoint.sh"
  # Bắt buộc: bốn hằng số đường dẫn phải thực sự trỏ vào temp trước khi chạy case.
  rewrite_ok "PAT_FILE=$CASE_DIR/multica-pat"
  rewrite_ok "GH_TOKEN_FILE=$CASE_DIR/github-token"
  rewrite_ok "WS_ROOT=$CASE_DIR/ws"
  rewrite_ok "RUNNER_ENV_FILE=$CASE_ENV_FILE"
  ok "$1: rewrite 4 hằng số đường dẫn (PAT_FILE, GH_TOKEN_FILE, WS_ROOT, RUNNER_ENV_FILE) → temp"
}

# run_case [ENV=VAL ...] — chạy entrypoint trong env rỗng (env -i).
# stdout/stderr vào $CASE_DIR/out.log, $CASE_DIR/err.log; trả lại exit code của
# entrypoint mà không để `set -e` của test giết luôn test.
run_case() {
  local rc=0
  env -i \
    PATH="$STUB_BIN:/usr/local/bin:/usr/bin:/bin" \
    HOME="$CASE_DIR/home" \
    STUB_ARGV="$CASE_ARGV" \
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

echo
if [ "$FAILS" -ne 0 ]; then
  echo "RESULT: FAIL ($FAILS assertion(s) failed)" >&2
  exit 1
fi
echo "RESULT: PASS (4 cases + 1 best-effort case + 4 env-file cases)"
