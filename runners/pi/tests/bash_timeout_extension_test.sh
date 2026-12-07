#!/usr/bin/env bash
# Offline behaviour test for runners/pi/pi-extensions/bash-timeout-guard.ts (HYP-392).
#
# What this proves, and what it does NOT:
#
#  - It proves the *contract* of the guard, against a fake `pi` object that just
#    collects `tool_call` handlers and then calls them with hand-built events:
#    every shape of "the model did not pass a usable timeout" (absent, undefined,
#    null, 0, negative, NaN, Infinity, quoted string) becomes 1200; an explicit
#    usable timeout is left byte-for-byte (including 7200 > default); the
#    `command` string is never rewritten; other tools and malformed inputs are
#    never touched or thrown on.
#  - It does NOT prove that the mutation reaches the real bash tool. That half is
#    a documented guarantee of `docs/extensions.md` §tool_call ("Mutations to
#    `event.input` affect the actual tool execution") and a property of Pi, not of
#    this file. The last layer runs the real `pi` binary when one is on PATH and
#    proves the extension *loads* there — the runtime import of
#    `isToolCallEventType` is the one thing a stub cannot check. CI has no `pi`,
#    so that layer prints SKIP and exits 0; `--require-pi` makes it a failure.
#  - It is the ONLY test that goes red when the mechanism is removed, which is
#    deliberate: this file is the mechanism. Mutation check (AC1):
#      sed 's/mutable.timeout = DEFAULT_TIMEOUT_SECONDS;/\/\/ gutted/' \
#        runners/pi/pi-extensions/bash-timeout-guard.ts > /tmp/mutant.ts
#      BASH_TIMEOUT_EXTENSION=/tmp/mutant.ts bash runners/pi/tests/bash_timeout_extension_test.sh
#    must FAIL. A green run on a gutted handler means the assertions are fake.
#
# Usage:
#   bash runners/pi/tests/bash_timeout_extension_test.sh [--require-pi]
#   BASH_TIMEOUT_EXTENSION=/path/to/other.ts bash runners/pi/tests/bash_timeout_extension_test.sh
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
EXT=${BASH_TIMEOUT_EXTENSION:-$REPO_ROOT/runners/pi/pi-extensions/bash-timeout-guard.ts}
REQUIRE_PI=0
[ "${1:-}" = "--require-pi" ] && REQUIRE_PI=1

[ -f "$EXT" ] || { echo "FAIL: không thấy extension $EXT (gỡ file này ⇒ test phải đỏ)" >&2; exit 1; }

# ── Lớp 0: tĩnh — extension phải ĐỘC LẬP với classifier ─────────────────────
# Ràng buộc của CTO: "Extension phải độc lập với router-classifier.ts: không
# import, không đọc config chung." Đây là phép thử mặt chữ, rẻ, và nó đỏ đúng
# khi ai đó nối hai extension lại để "cho gọn".
# Chỉ quét CODE, không quét comment: chính file extension có nhiệm vụ giải thích
# "vì sao độc lập với router-classifier", nên comment nhắc tên nó là đúng, không
# phải vi phạm. Một import thật luôn nằm trên dòng code.
strip_comments() { # <file> — in ra các dòng code còn lại, kèm số dòng gốc
  awk '{
    raw = $0;
    line = $0;
    sub(/^[[:space:]]*\/\/.*/, "", line);
    sub(/^[[:space:]]*\*.*/, "", line);
    sub(/^[[:space:]]*\/\*.*/, "", line);
    sub(/(^|[^\\])\/\/.*/, "", line);
    if (line ~ /[^[:space:]]/) printf "%d:%s\n", NR, line;
  }' "$1"
}
st_fail=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  st_fail=$((st_fail + 1))
  printf 'FAIL  extension phụ thuộc classifier/config chung: %s\n' "$line" >&2
done < <(strip_comments "$EXT" | grep -E 'router-classifier|classifiers\.json|PI_CLASSIFIERS_FILE|PI_CLASSIFIER_' || true)
if [ "$st_fail" -eq 0 ]; then
  printf 'PASS  extension độc lập với router-classifier + config chung (không tham chiếu nào)\n'
fi
# Import tương đối là đường nối hai extension với nhau (một file .ts khác trong
# cùng thư mục, hoặc config trong repo). Chỉ package Pi được import.
rel_fail=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  rel_fail=$((rel_fail + 1))
  printf 'FAIL  extension import tương đối (nối vào file khác trong repo): %s\n' "$line" >&2
done < <(strip_comments "$EXT" | grep -E 'from[[:space:]]+"\.{1,2}/|require\([[:space:]]*"\.{1,2}/' || true)
if [ "$rel_fail" -eq 0 ]; then
  printf 'PASS  extension không import tương đối (chỉ phụ thuộc package Pi)\n'
fi
# Trần phải là 1200 đúng như CTO chốt. Assert hình dạng hằng số, để một lần
# "tăng tạm cho đỡ vướng" không lặng lẽ trôi khỏi quyết định.
if grep -qE '^const DEFAULT_TIMEOUT_SECONDS = 1200;' "$EXT"; then
  printf 'PASS  trần mặc định là 1200s (khớp quyết định của CTO)\n'
else
  printf 'FAIL  không thấy `const DEFAULT_TIMEOUT_SECONDS = 1200;` — trần khác quyết định của CTO\n' >&2
  st_fail=$((st_fail + 1))
fi
[ "$st_fail" -eq 0 ] && [ "$rel_fail" -eq 0 ] || { echo "RESULT: FAIL (static)" >&2; exit 1; }

# node ≥ 22 runs .ts directly (type stripping). Older 22.x needs the flag, and
# the base image tag `node:22-bookworm-slim` is a moving tag, so probe instead of
# assuming — a silent "SyntaxError: Unexpected token" here would look like a code
# bug rather than a toolchain difference.
command -v node >/dev/null 2>&1 || { echo "FAIL: node không có trên PATH" >&2; exit 1; }
NODE_FLAGS=""
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/bash-timeout-test.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
probe_dir="$TEST_ROOT/probe"
mkdir -p "$probe_dir"
printf 'const x: number = 1;\nconsole.log(x);\n' > "$probe_dir/probe.ts"
if ! node "$probe_dir/probe.ts" >/dev/null 2>&1; then
  if node --experimental-strip-types "$probe_dir/probe.ts" >/dev/null 2>&1; then
    NODE_FLAGS="--experimental-strip-types"
  else
    echo "FAIL: node $(node --version) không chạy được .ts (cần ≥22.6 với type stripping)" >&2
    exit 1
  fi
fi

# Extension import `@earendil-works/pi-coding-agent` — package đó chỉ tồn tại
# trong binary Pi, không có node_modules trong repo. Stub qua module resolver
# (`--import`), để phép thử chạy được offline mà không cần `npm install` và
# không phải thêm package.json vào repo.
cat > "$TEST_ROOT/stub-pi.mjs" <<'STUB'
// Chỉ hành vi mà extension dùng: `isToolCallEventType(name, event)`. Bản thật
// của Pi là `event.toolName === toolName` (đọc từ chính binary), nên stub này
// không phải là mô hình hoá gì thêm.
export function isToolCallEventType(toolName, event) {
  return event?.toolName === toolName;
}
STUB
cat > "$TEST_ROOT/resolver.mjs" <<'RESOLVER'
const STUB = new URL("./stub-pi.mjs", import.meta.url).href;
export async function resolve(specifier, context, next) {
  if (specifier === "@earendil-works/pi-coding-agent") return { url: STUB, shortCircuit: true };
  return next(specifier, context);
}
RESOLVER
cat > "$TEST_ROOT/register.mjs" <<'REGISTER'
import { register } from "node:module";
register("./resolver.mjs", import.meta.url);
REGISTER

cat > "$TEST_ROOT/driver.mjs" <<'DRIVER'
// Behaviour driver: fake `pi`, hand-built events, assert on `event.input`.
import { pathToFileURL } from "node:url";

const EXT = process.argv[2];

let fails = 0;
let passes = 0;
const ok = (m) => { passes++; console.log(`PASS  ${m}`); };
// FAIL lines go to the ORIGINAL console.error: the guard's log is intercepted
// below (it is part of what we assert on), and a FAIL line swallowed by that
// interceptor would hide the very evidence the mutation check needs.
const bad = (m) => { fails++; originalConsoleError(`FAIL  ${m}`); };

const DEFAULT = 1200;

// Console interception: `console.error` is captured from the start of the driver
// because the guard logs on the first fill, which happens when a handler runs —
// intercepting only around the factory call would miss exactly that line.
const logs = [];
const originalConsoleError = console.error;
console.error = (...args) => logs.push(args.map(String).join(" "));

/** Load the extension into a fake `pi`; return its tool_call handlers + logs. */
async function load() {
  const handlers = [];
  const registrations = [];
  const pi = { on: (name, fn) => { registrations.push(name); if (name === "tool_call") handlers.push(fn); } };
  let threw;
  try {
    const mod = await import(`${pathToFileURL(EXT).href}?case=${Math.random()}`);
    mod.default(pi);
  } catch (error) {
    threw = error;
  }
  return { handlers, registrations, threw };
}

const { handlers, registrations, threw } = await load();
if (!threw) ok("factory không throw");
else bad(`factory THROW (${threw}) — Pi sẽ in 'Failed to load extension' và mất cả cơ chế`);

if (registrations.length === 1 && registrations[0] === "tool_call") {
  ok("đăng ký đúng một hook `tool_call` (không đụng event khác)");
} else {
  bad(`đăng ký [${registrations.join(", ")}] — phải đúng ['tool_call']`);
}

if (handlers.length !== 1) {
  bad(`có ${handlers.length} handler tool_call — không kiểm được gì thêm`);
  console.log("");
  originalConsoleError(`RESULT: FAIL (${fails} assertion(s) failed, ${passes} passed)`);
  process.exit(1);
}

/** Run the handler on `input` and return the same object (mutated in place). */
async function run(event) {
  let err;
  try {
    await handlers[0](event);
  } catch (error) {
    err = error;
  }
  return err;
}

// ── 1. không có timeout ⇒ 1200 ─────────────────────────────────────────────
{
  const event = { toolName: "bash", input: { command: "ls -la" } };
  const err = await run(event);
  if (err) bad(`thiếu timeout: handler THROW (${err}) — Pi BLOCK tool`);
  else if (event.input.timeout === DEFAULT) ok("thiếu hẳn `timeout` ⇒ 1200");
  else bad(`thiếu timeout ⇒ ${JSON.stringify(event.input.timeout)}, phải là ${DEFAULT}`);
}

// ── 2. mọi hình dạng "không dùng được" ⇒ 1200 ──────────────────────────────
// Đây đúng là các giá trị mà chính Pi loại (`resolveTimeoutMs` throw với
// non-finite/<= 0), nên chúng không phải là "model đã đặt trần".
const unusable = [
  ["timeout: undefined", undefined],
  ["timeout: null", null],
  ["timeout: 0", 0],
  ["timeout: -5", -5],
  ["timeout: NaN", Number.NaN],
  ["timeout: Infinity", Number.POSITIVE_INFINITY],
  ["timeout: -Infinity", Number.NEGATIVE_INFINITY],
  ["timeout: \"1200\" (string)", "1200"],
  ["timeout: \"\" (string rỗng)", ""],
  ["timeout: true (bool)", true],
  ["timeout: {} (object)", {}],
  ["timeout: [] (array)", []],
];
for (const [label, value] of unusable) {
  const event = { toolName: "bash", input: { command: "make", timeout: value } };
  const err = await run(event);
  if (err) bad(`${label}: handler THROW (${err})`);
  else if (event.input.timeout === DEFAULT) ok(`${label} ⇒ 1200`);
  else bad(`${label} ⇒ ${JSON.stringify(event.input.timeout)}, phải là 1200`);
}
// `timeout` absent và `timeout: undefined` là hai hình dạng khác nhau trên dây
// (JSON không có key vs key null) — cả hai đều đã phủ ở trên; thêm ca "key có
// mặt nhưng giá trị là undefined" một cách tường minh để không ai gộp hai ca.
{
  const event = { toolName: "bash", input: { command: "make", timeout: undefined } };
  await run(event);
  if (Object.hasOwn(event.input, "timeout") && event.input.timeout === DEFAULT) {
    ok("key `timeout` có mặt với giá trị undefined ⇒ 1200 (không để nguyên undefined)");
  } else {
    bad(`key timeout=undefined ⇒ ${JSON.stringify(event.input.timeout)}`);
  }
}

// ── 3. timeout tường minh ⇒ GIỮ NGUYÊN (kể cả dài hơn mặc định) ───────────
for (const value of [30, 1, 1199, 1200, 1201, 7200, 0.5, 3600.25]) {
  const event = { toolName: "bash", input: { command: "cargo build --release", timeout: value } };
  const err = await run(event);
  if (err) bad(`timeout: ${value}: handler THROW (${err})`);
  else if (event.input.timeout === value) ok(`timeout: ${value} ⇒ giữ nguyên (không bị đè về ${DEFAULT})`);
  else bad(`timeout: ${value} bị đổi thành ${JSON.stringify(event.input.timeout)} — phải tôn trọng`);
}
// Byte-for-byte: giá trị rơi đúng xuống tool, không qua round-trip nào.
{
  const value = 7200;
  const event = { toolName: "bash", input: { command: "build", timeout: value } };
  await run(event);
  if (JSON.stringify(event.input) === JSON.stringify({ command: "build", timeout: value })) {
    ok("timeout dài hơn mặc định: input còn nguyên byte-for-byte (không thêm/bớt field)");
  } else {
    bad(`input bị sửa ngoài ý muốn: ${JSON.stringify(event.input)}`);
  }
}

// ── 4. `command` KHÔNG BAO GIỜ bị sửa (chứng minh không bọc `timeout N`) ──
// Bọc chuỗi sẽ vỡ đúng những hình dạng dưới đây: pipeline, heredoc, `&&`,
// biến `$?`, và một lệnh chỉ là `timeout` của chính người dùng.
const commands = [
  "ls -la | head -8",
  "bash -c 'echo x; sleep 600' | head -8",
  "cat <<'EOF'\nline 1\nline 2\nEOF",
  "make && echo done || echo failed",
  "cmd; echo \"exit=$?\"",
  "timeout 30 sleep 5",
  "grep -rn 'foo' src | cut -c1-80",
  "node server/src/index.js | cut -c1-220",
];
for (const command of commands) {
  const event = { toolName: "bash", input: { command } };
  await run(event);
  if (event.input.command === command) {
    ok(`command không bị sửa: ${JSON.stringify(command.slice(0, 40))}${command.length > 40 ? "…" : ""}`);
  } else {
    bad(`command bị sửa: ${JSON.stringify(command)} → ${JSON.stringify(event.input.command)}`);
  }
}
// Không có field lạ nào được thêm vào input (vd một wrapper `timeoutPrefix`).
{
  const event = { toolName: "bash", input: { command: "ls" } };
  await run(event);
  const keys = Object.keys(event.input).sort();
  if (JSON.stringify(keys) === JSON.stringify(["command", "timeout"])) {
    ok("input chỉ có {command, timeout} — không thêm field lạ");
  } else {
    bad(`input có field lạ: [${keys.join(", ")}]`);
  }
}

// ── 5. tool khác bash ⇒ KHÔNG đụng ────────────────────────────────────────
for (const [toolName, input] of [
  ["read", { path: "/etc/hosts", limit: 10 }],
  ["write", { path: "/tmp/x", content: "y" }],
  ["edit", { path: "/tmp/x", edits: [] }],
  ["grep", { pattern: "foo", path: "src" }],
  ["codemode", { code: "return 1" }],
  ["my_custom_tool", { timeout: undefined, anything: 1 }],
]) {
  const event = { toolName, input: JSON.parse(JSON.stringify(input)) };
  const before = JSON.stringify(event.input);
  const err = await run(event);
  if (err) bad(`${toolName}: handler THROW (${err})`);
  else if (JSON.stringify(event.input) === before) ok(`${toolName}: input không bị đụng`);
  else bad(`${toolName}: input bị sửa thành ${JSON.stringify(event.input)}`);
}

// ── 6. input dị dạng ⇒ KHÔNG throw (throw = Pi BLOCK tool) ────────────────
const malformed = [
  ["input: {} (thiếu command)", { toolName: "bash", input: {} }],
  ["input: null", { toolName: "bash", input: null }],
  ["input: undefined", { toolName: "bash", input: undefined }],
  ["input: \"string\"", { toolName: "bash", input: "ls -la" }],
  ["input: 42", { toolName: "bash", input: 42 }],
  ["input: [] (array)", { toolName: "bash", input: [] }],
  ["event: {} (không có toolName)", {}],
  ["event: null", null],
  ["event: undefined", undefined],
  ["event: \"bash\"", "bash"],
];
for (const [label, event] of malformed) {
  const err = await run(event);
  if (!err) ok(`${label}: không throw (tool không bị block)`);
  else bad(`${label}: handler THROW (${err}) — per docs, lỗi ở tool_call sẽ BLOCK tool`);
}
// `input: {}` vẫn là một bash call hợp lệ về hình dạng ⇒ phải được đặt trần.
{
  const event = { toolName: "bash", input: {} };
  await run(event);
  if (event.input.timeout === DEFAULT) ok("input rỗng vẫn được đặt trần 1200 (không throw, không bỏ qua)");
  else bad(`input rỗng ⇒ timeout=${JSON.stringify(event.input.timeout)}`);
}

// ── 7. idempotent: chạy hai lần không đổi gì ─────────────────────────────
{
  const event = { toolName: "bash", input: { command: "sleep 1", timeout: 30 } };
  await run(event);
  await run(event);
  if (event.input.timeout === 30) ok("gọi handler hai lần: timeout tường minh vẫn 30");
  else bad(`gọi hai lần ⇒ timeout=${JSON.stringify(event.input.timeout)}`);
}
{
  const event = { toolName: "bash", input: { command: "sleep 1" } };
  await run(event);
  const afterFirst = event.input.timeout;
  await run(event);
  if (afterFirst === DEFAULT && event.input.timeout === DEFAULT) {
    ok("gọi handler hai lần: trần đã điền không bị đổi (giá trị đã dùng được ⇒ giữ)");
  } else {
    bad(`gọi hai lần: ${JSON.stringify(afterFirst)} → ${JSON.stringify(event.input.timeout)}`);
  }
}

// ── 8. log: có dòng thấy được, nhưng KHÔNG log mỗi lần gọi ───────────────
{
  const fills = logs.filter((l) => l.includes("[bash-timeout-guard]"));
  if (fills.length > 0) ok(`có log vận hành cho biết guard đang chạy (${fills.length} dòng)`);
  else bad("không có dòng log nào — người vận hành không biết cơ chế có mặt");
  // Rất nhiều lần điền ở trên; nếu log mỗi lần thì log pod sẽ bị dội.
  if (fills.length <= 2) ok(`log không ồn ào (${fills.length} dòng cho hàng chục lần điền)`);
  else bad(`log mỗi lần điền (${fills.length} dòng) — sẽ dội log pod`);
  if (!logs.some((l) => l.includes("command"))) ok("log không chứa nội dung command (không rò dữ liệu)");
  else bad("log chứa nội dung command");
}

// log assertions run here, then the verdict
console.log("");
console.error = originalConsoleError;
if (fails > 0) {
  console.error(`RESULT: FAIL (${fails} assertion(s) failed, ${passes} passed)`);
  process.exit(1);
}
console.log(`RESULT: PASS (${passes} assertions)`);
DRIVER

echo "── logic extension (offline, fake pi) ──"
node $NODE_FLAGS --import "$TEST_ROOT/register.mjs" "$TEST_ROOT/driver.mjs" "$EXT" \
  || { echo "RESULT: FAIL (driver)" >&2; exit 1; }

# ── Lớp 2: extension có load được trong Pi THẬT không ──────────────────────
# Stub `isToolCallEventType` chứng minh logic, KHÔNG chứng minh được rằng
# `import { isToolCallEventType } from "@earendil-works/pi-coding-agent"` resolve
# được trong binary Pi (bản thân binary là một bundle, không có node_modules).
# Pi in `Error: Failed to load extension "…": <msg>` rồi vẫn exit 0, nên phải
# assert trên nội dung output chứ không phải exit code.
PI_BIN=$(command -v pi || true)
if [ -z "$PI_BIN" ]; then
  if [ "$REQUIRE_PI" -eq 1 ]; then
    echo "FAIL: --require-pi nhưng không có 'pi' trên PATH" >&2
    exit 1
  fi
  echo "SKIP  load test bằng pi thật: không có 'pi' trên PATH (CI runner không cài Pi; chạy local với --require-pi để bắt buộc)"
else
  echo "── load test bằng pi thật ($PI_BIN) ──"
  PI_HOME="$TEST_ROOT/pi-home"
  mkdir -p "$PI_HOME/.pi/agent/extensions"
  cp "$EXT" "$PI_HOME/.pi/agent/extensions/bash-timeout-guard.ts"
  out=$(env -i HOME="$PI_HOME" PATH="/usr/local/bin:/usr/bin:/bin" \
        timeout 120 "$PI_BIN" --list-models 2>&1 || true)
  if grep -qF 'Failed to load extension' <<<"$out"; then
    printf 'FAIL  load test: pi báo "Failed to load extension"\n' >&2
    grep -F 'Failed to load extension' <<<"$out" >&2
    exit 1
  fi
  printf 'PASS  load test: pi load extension không lỗi (runtime import isToolCallEventType resolve được)\n'
fi

echo "RESULT: PASS"
