#!/usr/bin/env bash
# Contract HYP-426 trên IMAGE THẬT: một run sạch (uid 1000, KHÔNG MẠNG) phải dùng
# được Playwright + Chromium headless mà không cài gói nào.
#
# Vì sao đúng những phép thử này:
#   * `--network none` — nếu image thiếu browser, Playwright sẽ cố TẢI ở lần launch
#     đầu; không mạng thì nó fail ⇒ phép thử không thể xanh nhờ egress.
#   * `--user 1000:1000` — root luôn "thấy" mọi thứ, nên chạy root là xanh-giả.
#   * launch THẬT + `page.screenshot()` — chỉ "chromium tồn tại trong thư mục" là
#     không đủ: thiếu shared lib/font thì binary vẫn nằm đó mà không chạy được.
#   * `--disable-dev-shm-usage` — pod production có /dev/shm mặc định 64 MiB (xem
#     deploy/k8s/README.md §3f); đây là bộ args mà tài liệu bắt agent dùng, nên
#     phép thử phải dùng ĐÚNG bộ args đó, không phải một bộ "dễ chịu" hơn.
#
# Dùng:
#   bash runners/pi/tests/playwright_toolchain_test.sh <image>                  # phải đủ
#   bash runners/pi/tests/playwright_toolchain_test.sh <image> --expect-missing # negative control
#
# --expect-missing chạy trên base image (node:22-bookworm-slim, không có
# Playwright): trả 0 chỉ khi MỌI phép thử phụ thuộc Playwright đều fail.
#
# Lưu ý về negative control: phép thử "không có cache browser trong $HOME" bị
# LOẠI khỏi bộ đếm của control, vì trên một image không có Playwright thì nó đúng
# một cách tầm thường (không có gì để mà cache) — đưa vào sẽ làm control đỏ oan
# hoặc tệ hơn là che mất một assertion xanh-giả. Nó chỉ được kiểm ở mode `present`.
set -euo pipefail

IMAGE=${1:?usage: $0 <image> [--expect-missing]}
MODE=${2:-present}
case "$MODE" in
  present|--expect-missing) ;;
  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
DOCKERFILE="$REPO_ROOT/runners/pi/Dockerfile"
EXPECTED_BROWSERS_PATH=/usr/local/lib/pi-runner/playwright-browsers

# ── 0. Pin đọc TỪ Dockerfile (nguồn duy nhất), không hardcode ở đây ──────────
PIN=$(sed -n 's/^ARG PLAYWRIGHT_VERSION=\([^[:space:]]*\).*$/\1/p' "$DOCKERFILE" | head -n 1)
if [ -z "$PIN" ]; then
  echo "PLAYWRIGHT-TOOLCHAIN: FAIL (Dockerfile không có 'ARG PLAYWRIGHT_VERSION=' — không có pin thì không có gì để nghiệm thu)" >&2
  exit 1
fi
case "$PIN" in
  *latest*|*next*|*beta*|*rc*|"")
    echo "PLAYWRIGHT-TOOLCHAIN: FAIL (pin '$PIN' không phải bản phát hành ổn định)" >&2
    exit 1 ;;
esac
echo "INFO  pin từ Dockerfile: playwright@$PIN"

# ── 1. Guard tĩnh (không cần docker) ────────────────────────────────────────
# Hai bộ đếm tách nhau, vì negative control chỉ được phép nói về IMAGE:
# guard tĩnh đọc Dockerfile nên luôn xanh trên base image — đưa chúng vào chung
# một bộ đếm sẽ làm control đỏ oan (và che mất assertion xanh-giả thật).
STATIC_FAILS=0
FAILS=0
PASSES=0
PASSED_DESC=""
static_ok()  { printf 'PASS  %s\n' "$*"; }
static_bad() { printf 'FAIL  %s\n' "$*" >&2; STATIC_FAILS=$((STATIC_FAILS + 1)); }
check() { # check <mô tả> <giá trị thật> <giá trị đúng>
  if [ "$2" = "$3" ]; then
    printf 'PASS  %s (%s)\n' "$1" "$2"
    PASSES=$((PASSES + 1))
    PASSED_DESC="$PASSED_DESC [$1]"
  else
    printf 'FAIL  %s (got %s, want %s)\n' "$1" "${2:-<empty>}" "$3" >&2
    FAILS=$((FAILS + 1))
  fi
}

if grep -qE '^ENV PLAYWRIGHT_BROWSERS_PATH=/usr/local/lib/pi-runner/playwright-browsers$' "$DOCKERFILE"; then
  static_ok "Dockerfile: PLAYWRIGHT_BROWSERS_PATH nằm ngoài \$HOME (PVC subPath sẽ che mất nếu ở trong)"
else
  static_bad "Dockerfile: thiếu 'ENV PLAYWRIGHT_BROWSERS_PATH=$EXPECTED_BROWSERS_PATH' — browser bake trong \$HOME sẽ bị volume che ở production"
fi
if grep -qE '^ENV NODE_PATH=/usr/local/lib/node_modules$' "$DOCKERFILE"; then
  static_ok "Dockerfile: NODE_PATH trỏ global node_modules (require('playwright') chạy từ mọi workspace)"
else
  static_bad "Dockerfile: thiếu 'ENV NODE_PATH=/usr/local/lib/node_modules' — agent vẫn phải npm install ở từng run"
fi
# Playwright CLI KHÔNG được bị gate nuốt: gate chỉ dành cho build nặng
# (npm/npx/cargo/ffmpeg…), còn một lần launch browser là thao tác của agent.
# HYP-456: runner chỉ chạy headless nên image chỉ được cài headless shell
# (`--only-shell`) — bản headed nặng thêm ~414 MiB và không ai dùng.
if grep -qF -- '--only-shell chromium' "$DOCKERFILE"; then
  static_ok "Dockerfile: cài chromium bằng --only-shell (không tải bản headed)"
else
  static_bad "Dockerfile: thiếu '--only-shell' ⇒ 414 MiB headed chromium quay lại image"
fi
if grep -qE 'gate-bin/playwright' "$DOCKERFILE"; then
  static_bad "Dockerfile: có gate-bin/playwright — browser launch không phải heavy build, gate sẽ làm agent xếp hàng sau npm install"
else
  static_ok "Dockerfile: playwright không bị đưa vào heavy-work gate"
fi

# ── 2. Probe trên image thật ───────────────────────────────────────────────
command -v docker >/dev/null 2>&1 || {
  echo "PLAYWRIGHT-TOOLCHAIN: FAIL (không có docker trên máy này — phải chạy trong CI)" >&2
  exit 1
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "PLAYWRIGHT-TOOLCHAIN: FAIL (không thấy image $IMAGE)" >&2
  exit 1
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/pw-toolchain.XXXXXX")
cleanup() { rm -rf "$TMP" 2>/dev/null || true; }
trap cleanup EXIT

# Script probe đi qua STDIN (`docker run -i … sh -s`), KHÔNG bind mount.
#
# Vì sao: run CI đầu (48314994918) đỏ ở đúng bước này. `mktemp -d` tạo thư mục 0700
# thuộc user của CI (uid 1001 trên runner GitHub); bind mount giữ nguyên mode/owner
# đó nên uid 1000 TRONG container không traverse được `/probe`, `sh /probe/probe.sh`
# chết ngay, và vì stderr của docker bị nuốt nên log chỉ có "docker run thất bại".
# Truyền qua stdin thì cả lớp lỗi quyền đó biến mất và không có file nào của host
# lọt vào container.
#
# `timeout 120` TRONG container: một Chromium headless hỏng không được treo job CI
# (và không được treo run của người chạy test). Probe chỉ GOM FACT, không quyết
# định PASS/FAIL — việc đó thuộc script này.
PROBE=$(cat <<'PROBE_SH'
set -u
printf 'uid=%s\n' "$(id -u)"
printf 'browsers_path_env=%s\n' "${PLAYWRIGHT_BROWSERS_PATH:-}"
printf 'node_path_env=%s\n' "${NODE_PATH:-}"
if command -v playwright >/dev/null 2>&1; then
  printf 'cli_path=%s\n' "$(command -v playwright)"
else
  printf 'cli_path=\n'
fi
if command -v playwright >/dev/null 2>&1 && playwright --version >/dev/null 2>&1; then
  printf 'cli_rc=0\n'
  printf 'cli_version=%s\n' "$(playwright --version 2>/dev/null | head -n 1)"
else
  printf 'cli_rc=1\n'
  printf 'cli_version=\n'
fi
if [ -d "${PLAYWRIGHT_BROWSERS_PATH:-/nonexistent}" ]; then
  printf 'browsers_dir=1\n'
else
  printf 'browsers_dir=0\n'
fi
# HYP-456: `chromium.executablePath()` trả đường dẫn build HEADED, thứ cố ý không
# còn trong image. Fact đúng là headless shell:
# `set -u` ở đây: variant KHÔNG có Playwright thì biến này chưa được set, dùng
# "$PLAYWRIGHT_BROWSERS_PATH" trực tiếp sẽ giết probe (=> "docker run thất bại",
# đúng lỗi CI run 48732100919 ở step control trên orchestrator).
PWB="${PLAYWRIGHT_BROWSERS_PATH:-/nonexistent}"
printf 'headless_shell_dirs=%s\n' "$(find "$PWB" -maxdepth 1 -name 'chromium_headless_shell-*' -type d 2>/dev/null | wc -l)"
printf 'headed_dirs=%s\n' "$(find "$PWB" -maxdepth 1 -name 'chromium-[0-9]*' -type d 2>/dev/null | wc -l)"
headless_exec=no
if [ -n "$(find "$PWB" -maxdepth 3 -type f \( -name 'chrome-headless-shell' -o -name 'headless_shell' \) -perm -u+x -print -quit 2>/dev/null)" ]; then
  headless_exec=yes
fi
printf 'headless_shell_exec=%s\n' "$headless_exec"
if [ -e "$HOME/.cache/ms-playwright" ]; then
  printf 'home_cache=1\n'
else
  printf 'home_cache=0\n'
fi
cat > /tmp/pw-probe.js <<'JS'
// In mỗi fact một dòng key=value; KHÔNG bao giờ throw ra ngoài (probe phải luôn
// trả về đủ dòng để script ngoài phân biệt được "thiếu gì").
const out = (k, v) => console.log(`${k}=${v}`);
const firstLine = (e) => String((e && e.message) || e).split('\n')[0].slice(0, 160);

(async () => {
  let pw;
  try {
    pw = require('playwright');
  } catch (e) {
    out('require_rc', '1');
    out('require_err', firstLine(e));
    return;
  }
  out('require_rc', '0');
  try {
    out('pkg_version', require('playwright/package.json').version);
  } catch (e) {
    out('pkg_version', '');
  }
  // KHÔNG dùng chromium.executablePath(): nó trả build headed (HYP-456 bỏ).
  // Bằng chứng thật là launch bên dưới — nó resolve đúng headless shell.
  let browser;
  try {
    browser = await pw.chromium.launch({
      headless: true,
      args: ['--disable-dev-shm-usage', '--no-sandbox'],
    });
  } catch (e) {
    out('launch_rc', '1');
    out('launch_err', firstLine(e));
    return;
  }
  out('launch_rc', '0');
  try {
    const page = await browser.newPage();
    await page.setContent('<title>hyp426</title><h1>ok</h1>');
    out('title', await page.title());
    const buf = await page.screenshot();
    out('shot_bytes', String(buf.length));
  } catch (e) {
    out('page_err', firstLine(e));
  } finally {
    await browser.close().catch(() => {});
  }
})();
JS
if command -v node >/dev/null 2>&1; then
  timeout 120 node /tmp/pw-probe.js 2>/tmp/pw-probe.err || true
else
  printf 'require_rc=1\n'
  printf 'require_err=node missing\n'
fi
PROBE_SH
)

# Một container, mỗi fact một dòng. `--network none` là điều kiện AC1: không cài
# gì thêm, không tải gì thêm. stderr của docker KHÔNG được nuốt — lần đầu step này
# đỏ mà log không có lý do, và phải mất thêm một run CI mới biết vì sao.
probe_err="$TMP/docker.err"
probe=$(printf '%s\n' "$PROBE" | docker run --rm -i --user 1000:1000 --network none \
  -e HOME=/home/agent \
  --entrypoint sh "$IMAGE" -s 2>"$probe_err") || {
  echo "PLAYWRIGHT-TOOLCHAIN: FAIL (docker run thất bại với $IMAGE)" >&2
  echo "  stderr: $(tail -n 5 "$probe_err" 2>/dev/null | tr '\n' ' ')" >&2
  exit 1
}
if [ -s "$probe_err" ]; then
  echo "INFO  stderr của container (không quyết định PASS/FAIL): $(tail -n 3 "$probe_err" | tr '\n' ' ')"
fi

field() { printf '%s\n' "$probe" | sed -n "s/^$1=//p"; }

UID_IN_IMAGE=$(field uid)
if [ "$UID_IN_IMAGE" != "1000" ]; then
  echo "FAIL  container chạy uid '$UID_IN_IMAGE', cần 1000 — phép thử dưới root là vô nghĩa" >&2
  echo "PLAYWRIGHT-TOOLCHAIN: FAIL" >&2
  exit 1
fi
echo "PASS  container chạy uid 1000"

# ── 3. Phép thử phụ thuộc Playwright (đếm cho CẢ HAI mode) ──────────────────
check "playwright CLI ở /usr/local/bin (không qua gate)" "$(field cli_path)"   "/usr/local/bin/playwright"
check "playwright --version exit 0"                    "$(field cli_rc)"      "0"
check "CLI in đúng pin"                                "$(field cli_version)" "Version $PIN"
check "PLAYWRIGHT_BROWSERS_PATH đúng và ngoài \$HOME"   "$(field browsers_path_env)" "$EXPECTED_BROWSERS_PATH"
check "thư mục browser tồn tại trong image"            "$(field browsers_dir)" "1"
check "require('playwright') được từ thư mục bất kỳ"   "$(field require_rc)"  "0"
check "package version = pin"                          "$(field pkg_version)" "$PIN"
check "headless shell có trong image (thay headed)"    "$(field headless_shell_dirs)" "1"
check "headless shell binary chạy được (+x)"           "$(field headless_shell_exec)" "yes"
check "launch chromium headless (không mạng)"          "$(field launch_rc)"   "0"
check "page.title() trả đúng nội dung"                 "$(field title)"       "hyp426"

shot=$(field shot_bytes)
case "$shot" in
  ''|*[!0-9]*) shot=0 ;;
esac
if [ "$shot" -gt 0 ]; then
  printf 'PASS  screenshot trả về %s byte (>0)\n' "$shot"
  PASSES=$((PASSES + 1))
  PASSED_DESC="$PASSED_DESC [screenshot > 0 byte]"
else
  printf 'FAIL  screenshot rỗng hoặc không có (got %s, page_err=%s)\n' \
    "${shot:-<empty>}" "$(field page_err)" >&2
  FAILS=$((FAILS + 1))
fi

# ── 4. Phép thử chỉ có nghĩa ở mode `present` ──────────────────────────────
if [ "$MODE" = "present" ]; then
  check "không có browser cache ngầm trong \$HOME" "$(field home_cache)" "0"
  # Chỉ ở mode present: trên image KHÔNG có Playwright thì "headed_dirs = 0" đúng
  # một cách tầm thường ⇒ đưa vào bộ đếm của control sẽ làm control đỏ oan (đúng
  # lỗi đã gặp ở CI run 48732100919). Ở đây nó mới là bằng chứng `--only-shell`
  # thật sự bỏ build headed.
  check "KHÔNG có build chromium HEADED (--only-shell)" "$(field headed_dirs)" "0"
  check "NODE_PATH trỏ global node_modules"        "$(field node_path_env)" "/usr/local/lib/node_modules"
fi

echo
if [ "$MODE" = "present" ]; then
  FAILS=$((FAILS + STATIC_FAILS))
  if [ "$FAILS" -ne 0 ]; then
    echo "PLAYWRIGHT-TOOLCHAIN: FAIL ($FAILS/$((PASSES + FAILS)) phép thử fail)" >&2
    exit 1
  fi
  echo "PLAYWRIGHT-TOOLCHAIN: PASS ($PASSES phép thử)"
else
  if [ "$PASSES" -ne 0 ]; then
    echo "PLAYWRIGHT-TOOLCHAIN: FAIL (negative control: $PASSES phép thử vẫn PASS trên image không có Playwright — assertion xanh-giả:$PASSED_DESC)" >&2
    exit 1
  fi
  echo "PLAYWRIGHT-TOOLCHAIN: PASS (negative control: cả $FAILS phép thử đều fail trên $IMAGE, đúng như mong đợi)"
fi
