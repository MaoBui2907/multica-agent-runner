#!/usr/bin/env bash
# Contract nghiệm thu HYP-332 trên IMAGE THẬT: agent (uid 1000) thật sự
# build/test/fmt/clippy được một project Rust, debug được bằng backtrace + gdb,
# và `cargo`/`rustc` đi qua heavy-work gate mà nested call KHÔNG chiếm slot thứ
# hai (nếu chiếm, với PI_BUILD_SLOTS=1 cả ba lệnh sẽ chết ở exit 75).
#
# Dùng:
#   bash runners/pi/tests/rust_toolchain_test.sh <image>                  # phải có đủ
#   bash runners/pi/tests/rust_toolchain_test.sh <image> --expect-missing # negative control
#
# --expect-missing dùng cho image KHÔNG có Rust (CI dùng node:22-bookworm-slim,
# base của pi-runner): trả 0 chỉ khi TẤT CẢ phép thử về Rust đều fail — chứng
# minh assertion không xanh-giả. Cần docker (chạy trong job image-contract).
set -euo pipefail

IMAGE=${1:?usage: $0 <image> [--expect-missing]}
MODE=${2:-present}
case "$MODE" in
  present|--expect-missing) ;;
  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac

# Đường dẫn trong image — trùng Dockerfile. Lệch một chữ là test xanh-giả.
GATE=/usr/local/lib/pi-runner/gate-bin
RUST_BIN=/usr/local/lib/rust/bin
RUST_VERSION=1.100.1

command -v docker >/dev/null 2>&1 || {
  echo "RUST-TOOLCHAIN: FAIL (không có docker trên máy này — phải chạy trong CI)" >&2
  exit 1
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "RUST-TOOLCHAIN: FAIL (không thấy image $IMAGE)" >&2
  exit 1
}

# Một container, mỗi fact một dòng key=value. --user 1000:1000 vì chạy bằng root
# thì phép thử vô nghĩa (root luôn "thấy" tool, và uid/gate là thứ đang kiểm).
# Script đi qua stdin (`sh -s`) để không phải nhồi cả project vào một chuỗi
# quoting; không dùng mạng, không creds, không ghi ra ngoài $HOME.
#
# PI_BUILD_SLOTS=1 + PI_BUILD_WAIT_TIMEOUT=60 được export cho TOÀN BỘ phần dựng
# project: nếu `cargo build` gọi `rustc` (hay `cargo clippy` gọi `clippy-driver`)
# mà nested call lại xin slot thứ hai thì lệnh đó treo 60 s rồi exit 75 — đúng
# thứ AC5 cần bắt.
probe=$(docker run --rm -i --user 1000:1000 -e HOME=/home/agent \
          --entrypoint sh "$IMAGE" -s <<'PROBE' 2>/dev/null
emit() { printf '%s=%s\n' "$1" "$2"; }
# `|| true` everywhere: image không có Rust thì mỗi dòng vẫn phải được in ra,
# nếu không negative control không đếm được "tất cả đều fail".
emit uid "$(id -u)"
emit rustc_path "$(command -v rustc 2>/dev/null || true)"
emit rustc_login "$(bash -lc 'command -v rustc' 2>/dev/null || true)"
emit rustc_shlogin "$(sh -lc 'command -v rustc' 2>/dev/null || true)"
emit cargo_path "$(command -v cargo 2>/dev/null || true)"
emit cargo_login "$(bash -lc 'command -v cargo' 2>/dev/null || true)"
emit cargo_shlogin "$(sh -lc 'command -v cargo' 2>/dev/null || true)"
emit rustfmt_path "$(command -v rustfmt 2>/dev/null || true)"
emit clippy_driver_path "$(command -v clippy-driver 2>/dev/null || true)"
emit rustc_version "$(rustc --version 2>/dev/null | awk '{print $2}')"
emit cargo_version "$(cargo --version 2>/dev/null | awk '{print $2}')"
emit gdb_path "$(command -v gdb 2>/dev/null || true)"
# Layout gate: rustfmt/clippy-driver không được nằm trong gate-bin (D5).
# Image không có gate-bin (base image) => "no-gate-bin", tức là không chứng
# minh được gì — cố tình KHÔNG tính là pass.
if [ -d /usr/local/lib/pi-runner/gate-bin ]; then
  if [ -e /usr/local/lib/pi-runner/gate-bin/rustfmt ] ||
     [ -e /usr/local/lib/pi-runner/gate-bin/clippy-driver ]; then
    emit gate_cheap_tools leaked
  else
    emit gate_cheap_tools ungated
  fi
else
  emit gate_cheap_tools no-gate-bin
fi

build_rc=missing; test_rc=missing; fmt_rc=missing; clippy_rc=missing
offline_rc=missing; bt_hits=missing; gdb_hits=missing
acquires=missing; timeouts=missing; leftover=missing; project_setup=missing

T=$HOME/tmp-rust-test
if mkdir -p "$T/src" 2>/dev/null; then
  project_setup=ok
  cat > "$T/Cargo.toml" <<'EOT'
[package]
name = "probe"
version = "0.1.0"
edition = "2021"
EOT
  # `boot` deliberately unformatted: `cargo fmt` must change it, then
  # `cargo fmt --check` must be clean — chạy check trên code đã đúng format sẵn
  # thì không chứng minh được rustfmt có tác dụng.
  cat > "$T/src/main.rs" <<'EOT'
fn add(a: i32, b: i32) -> i32 { a + b }

fn crash() -> ! { std::process::abort(); }

fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("panic") => panic!("probe panic"),
        Some("crash") => crash(),
        _ => println!("{}", add(2, 3)),
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn adds() { assert_eq!(super::add(2, 3), 5); }
}
EOT
  cd "$T" || project_setup=chdir-failed
  export PI_BUILD_SLOTS=1 PI_BUILD_WAIT_TIMEOUT=60 \
         PI_BUILD_GATE_LOG="$T/gate.log" PI_BUILD_SLOT_DIR="$T/slots"
  : > "$T/gate.log"
  cargo build -q >"$T/build.out" 2>&1; build_rc=$?
  acquires=$(grep -c 'action=acquire' "$T/gate.log" 2>/dev/null) || acquires=0
  cargo test -q >"$T/test.out" 2>&1; test_rc=$?
  cargo fmt -q >"$T/fmt.out" 2>&1 || true
  cargo fmt --check >"$T/fmtcheck.out" 2>&1; fmt_rc=$?
  cargo clippy -q -- -D warnings >"$T/clippy.out" 2>&1; clippy_rc=$?
  # Offline: project không dependency, nên build được khi cắt mạng hoàn toàn.
  cargo clean -q >/dev/null 2>&1 || true
  CARGO_NET_OFFLINE=1 cargo build -q --offline >"$T/offline.out" 2>&1; offline_rc=$?
  # Debug 1/2: backtrace của panic phải trỏ về dòng trong src/main.rs.
  bt_hits=$(RUST_BACKTRACE=1 cargo run -q -- panic 2>&1 | grep -c 'src/main.rs:') || bt_hits=0
  # Debug 2/2: binary crash dưới gdb, `bt` phải in frame có file:line của crate
  # user. Dùng `crash` (SIGABRT) chứ không dùng panic: panic unwind rồi exit
  # bình thường nên `-ex run -ex bt` chỉ in "No stack".
  # Chỉ đo khi binary tồn tại: trên image không có Rust thì "gdb không in frame"
  # không chứng minh gì, nên để `missing` (đỏ) thay vì 0.
  if [ -x ./target/debug/probe ]; then
    gdb_hits=$(gdb -batch -ex run -ex bt --args ./target/debug/probe crash 2>&1 | grep -c 'src/main.rs:') || gdb_hits=0
  fi
  timeouts=$(grep -c 'action=timeout' "$T/gate.log" 2>/dev/null) || timeouts=0
  rm -rf "$T" "$HOME/.cargo"
  if [ -e "$T" ]; then leftover=present; else leftover=none; fi
fi

emit project_setup "$project_setup"
emit gate_build_rc "$build_rc"
emit gate_build_acquires "$acquires"
emit gate_test_rc "$test_rc"
emit gate_fmt_rc "$fmt_rc"
emit gate_clippy_rc "$clippy_rc"
emit offline_build_rc "$offline_rc"
emit backtrace_hits "$bt_hits"
emit gdb_hits "$gdb_hits"
emit gate_timeouts "$timeouts"
emit leftover "$leftover"
PROBE
) || {
  echo "RUST-TOOLCHAIN: FAIL (docker run thất bại với $IMAGE)" >&2
  exit 1
}

field() { printf '%s\n' "$probe" | sed -n "s/^$1=//p"; }

# Bắt buộc ở cả hai mode: chạy root thì "không có Rust" không chứng minh gì.
UID_IN_IMAGE=$(field uid)
if [ "$UID_IN_IMAGE" != "1000" ]; then
  echo "FAIL  container chạy uid '$UID_IN_IMAGE', cần 1000 — phép thử dưới root là vô nghĩa" >&2
  echo "RUST-TOOLCHAIN: FAIL" >&2
  exit 1
fi
echo "PASS  container chạy uid 1000"

PASSES=0
FAILS=0
PASSED_DESC=""
# check <mô tả> <giá trị thật> <giá trị đúng> [core|aux]
#
# `core` = phép thử chỉ PASS được khi image THẬT SỰ có toolchain Rust. Chỉ
# những phép thử này mới được tính ở mode --expect-missing, vì control xanh có
# nghĩa là "mọi assertion phụ thuộc-Rust đều đỏ trên image không có Rust".
# `aux` = bất biến môi trường (uid/gate-bin layout/dọn rác) mà một image
# *không có Rust* vẫn thoả mãn — đếm chúng ở negative mode sẽ làm control đỏ
# một cách giả tạo (đúng lỗi cần tránh: control phải PASS khi bỏ block Rust).
check() { # check <mô tả> <giá trị thật> <giá trị đúng> [core|aux]
  local kind=${4:-core}
  if [ "$MODE" = "present" ] || [ "$kind" = "core" ]; then
    if [ "$2" = "$3" ]; then
      printf 'PASS  %s (%s)\n' "$1" "$2"
      PASSES=$((PASSES + 1))
      PASSED_DESC="$PASSED_DESC [$1]"
    else
      printf 'FAIL  %s (got %s, want %s)\n' "$1" "${2:-<empty>}" "$3" >&2
      FAILS=$((FAILS + 1))
    fi
  else
    printf 'SKIP  %s (%s — chỉ kiểm ở mode present)\n' "$1" "${2:-<empty>}"
  fi
}
check_ge() { # check_ge <mô tả> <số thật> <ngưỡng>
  case "$2" in ''|*[!0-9]*) ;;
    *) if [ "$2" -ge "$3" ]; then
         printf 'PASS  %s (%s)\n' "$1" "$2"
         PASSES=$((PASSES + 1)); PASSED_DESC="$PASSED_DESC [$1]"
         return 0
       fi ;;
  esac
  printf 'FAIL  %s (got %s, want >= %s)\n' "$1" "${2:-<empty>}" "$3" >&2
  FAILS=$((FAILS + 1))
}

check "rustc resolve qua gate"                    "$(field rustc_path)"     "$GATE/rustc"
check "rustc resolve qua gate trong bash -lc"      "$(field rustc_login)"    "$GATE/rustc"
check "rustc resolve qua gate trong sh -lc"        "$(field rustc_shlogin)"  "$GATE/rustc"
check "cargo resolve qua gate"                    "$(field cargo_path)"     "$GATE/cargo"
check "cargo resolve qua gate trong bash -lc"      "$(field cargo_login)"    "$GATE/cargo"
check "cargo resolve qua gate trong sh -lc"        "$(field cargo_shlogin)"  "$GATE/cargo"
check "rustc --version == $RUST_VERSION"           "$(field rustc_version)"  "$RUST_VERSION"
check "cargo --version == $RUST_VERSION"           "$(field cargo_version)"  "$RUST_VERSION"
check "rustfmt KHÔNG bị gate"             "$(field rustfmt_path)"           "$RUST_BIN/rustfmt"
check "clippy-driver KHÔNG bị gate"       "$(field clippy_driver_path)"     "$RUST_BIN/clippy-driver"
check "gate-bin không chứa rustfmt/clippy-driver" "$(field gate_cheap_tools)" "ungated" aux
check "gdb có trong image"                "$(field gdb_path)"               "/usr/bin/gdb" aux
check "project dựng được trong \$HOME (uid 1000)" "$(field project_setup)"  "ok" aux
check "cargo build (PI_BUILD_SLOTS=1)"            "$(field gate_build_rc)"  "0"
check "cargo build chỉ acquire đúng 1 slot"       "$(field gate_build_acquires)" "1"
check "cargo test"                                "$(field gate_test_rc)"   "0"
check "cargo fmt --check (sau cargo fmt)"         "$(field gate_fmt_rc)"    "0"
check "cargo clippy -- -D warnings"               "$(field gate_clippy_rc)" "0"
check "cargo build offline (CARGO_NET_OFFLINE=1)" "$(field offline_build_rc)" "0"
check "gate không timeout (không deadlock slot)"  "$(field gate_timeouts)"  "0" aux
check_ge "backtrace có frame src/main.rs:"        "$(field backtrace_hits)" 1
check_ge "gdb bt có frame src/main.rs:"           "$(field gdb_hits)"       1
check "không để rác \$HOME/tmp-rust-test"         "$(field leftover)"       "none" aux

echo
if [ "$MODE" = "present" ]; then
  if [ "$FAILS" -ne 0 ]; then
    echo "RUST-TOOLCHAIN: FAIL ($FAILS/$((PASSES + FAILS)) phép thử fail)" >&2
    exit 1
  fi
  echo "RUST-TOOLCHAIN: PASS ($PASSES phép thử)"
else
  # Control xanh = mọi phép thử trên đã fail. Có cái nào pass nghĩa là nó xanh-giả.
  if [ "$PASSES" -ne 0 ]; then
    echo "RUST-TOOLCHAIN: FAIL (negative control: $PASSES phép thử vẫn PASS trên image không có Rust — assertion xanh-giả:$PASSED_DESC)" >&2
    exit 1
  fi
  echo "RUST-TOOLCHAIN: PASS (negative control: cả $FAILS phép thử đều fail trên $IMAGE, đúng như mong đợi)"
fi
