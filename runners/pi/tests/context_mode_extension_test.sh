#!/usr/bin/env bash
# Behaviour test for runners/pi/pi-extensions/context-mode.ts (HYP-439).
#
# What this proves, and what it does NOT:
#
#  - It proves the CONTRACT of the extension against a fake `pi` object that
#    only collects `on(...)` registrations and `registerTool(...)` definitions,
#    then drives them with hand-built events:
#      AC1 default ON / disabled ⇒ không handler, không tool, KHÔNG file DB;
#      AC2 output > ngưỡng ⇒ tóm tắt + handle, ctx_fetch trả raw byte-identical;
#      AC3 lệnh khớp exclude ⇒ kết quả không đổi một byte;
#      AC4 `read` không bao giờ bị đổi;
#      AC5 không có handler `tool_call` nào (không gì bị block);
#      AC6 data dir không ghi được ⇒ đúng 1 dòng WARN, không retry loop;
#      AC7 ctx_search đúng dòng, ctx_fetch range sai ⇒ lỗi rõ, không crash;
#      AC9 DB 0600 trong thư mục 0700, không log nội dung output;
#      D1/D2 (QA HYP-439): size cap được kiểm sau MỖI insert (DB không bao giờ
#      vượt `CONTEXT_MODE_MAX_DB_MB`), entry vừa ghi không bị evict oan, entry
#      lớn hơn cả cap thì không được lưu, và TTL dọn được entry quá hạn.
#  - It does NOT prove that the `tool_result` patch reaches the real transcript:
#    that half is a documented guarantee of `docs/extensions.md` §tool_result
#    ("Handlers can return partial patches … omitted fields keep their current
#    values") and a property of Pi, not of this file. The last layer runs the
#    real `pi` binary (when one is on PATH) and proves the extension LOADS there,
#    that `node:sqlite` + FTS5 work inside that binary, and that the DB file is
#    created 0600. CI has no `pi`, so that layer prints SKIP and exits 0;
#    `--require-pi` turns the skip into a failure.
#  - Mutation check (AC10) — mỗi lệnh dưới đây phải làm test này ĐỎ:
#      # AC1: tắt không còn tắt
#      sed 's/return !(value === "false" || value === "0" || value === "off");/return true;/' \
#        runners/pi/pi-extensions/context-mode.ts > /tmp/cm-mutant-ac1.ts
#      # AC2: không externalize nữa
#      sed 's/if (raw.byteLength <= minBytes) return;/return;/' \
#        runners/pi/pi-extensions/context-mode.ts > /tmp/cm-mutant-ac2.ts
#      # AC3: bỏ miễn trừ lệnh cần byte chính xác
#      sed 's/if (excludeRegex.test(command)) return; \/\/ byte-exact output (AC3)/;/' \
#        runners/pi/pi-extensions/context-mode.ts > /tmp/cm-mutant-ac3.ts
#      CONTEXT_MODE_EXTENSION=/tmp/cm-mutant-ac1.ts bash runners/pi/tests/context_mode_extension_test.sh
#      # D1 (QA HYP-439): bỏ lần kiểm cap sau insert ⇒ DB mọc vô hạn trong session
#      sed 's/if (!prune(handle, dbPath, id)) {/if (false) {/' \
#        runners/pi/pi-extensions/context-mode.ts > /tmp/cm-mutant-cap.ts
#      # D2: tắt dọn TTL
#      sed 's/handle.prepare("DELETE FROM blobs WHERE created_at < ?").run(cutoff);//' \
#        runners/pi/pi-extensions/context-mode.ts > /tmp/cm-mutant-ttl.ts
#      CONTEXT_MODE_EXTENSION=/tmp/cm-mutant-cap.ts bash runners/pi/tests/context_mode_extension_test.sh
#
# Usage:
#   bash runners/pi/tests/context_mode_extension_test.sh [--require-pi]
#   CONTEXT_MODE_EXTENSION=/path/to/other.ts bash runners/pi/tests/context_mode_extension_test.sh
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
EXT=${CONTEXT_MODE_EXTENSION:-$REPO_ROOT/runners/pi/pi-extensions/context-mode.ts}
REQUIRE_PI=0
[ "${1:-}" = "--require-pi" ] && REQUIRE_PI=1

[ -f "$EXT" ] || { echo "FAIL: không thấy extension $EXT (gỡ file này ⇒ test phải đỏ)" >&2; exit 1; }

# ── Lớp 0: tĩnh — không block tool, không mạng, không đụng `read` ──────────
strip_comments() { # <file> — in ra các dòng code còn lại, kèm số dòng gốc
  awk '{
    line = $0;
    sub(/^[[:space:]]*\/\/.*/, "", line);
    sub(/^[[:space:]]*\*.*/, "", line);
    sub(/^[[:space:]]*\/\*.*/, "", line);
    sub(/(^|[^\\])\/\/.*/, "", line);
    if (line ~ /[^[:space:]]/) printf "%d:%s\n", NR, line;
  }' "$1"
}
# Code đã strip comment, đọc MỘT lần. Ở đây dùng here-string chứ không pipe vào
# `grep -q`: dưới `set -o pipefail`, `grep -q` thoát sớm ⇒ awk nhận SIGPIPE (141)
# ⇒ cả pipeline non-zero ⇒ assert "có khớp" thành FAIL oan (HYP-335 việc 2).
EXT_CODE=$(strip_comments "$EXT")
static_fail=0
static_check() { # <mô tả> <pattern>
  local desc=$1 pattern=$2 hits
  hits=$(grep -nE -- "$pattern" <<<"$EXT_CODE" || true)
  if [ -n "$hits" ]; then
    printf 'FAIL  %s:\n%s\n' "$desc" "$hits" >&2
    static_fail=$((static_fail + 1))
  else
    printf 'PASS  %s\n' "$desc"
  fi
}
# AC5: không handler tool_call ⇒ không gì có thể bị block.
static_check "không đăng ký handler tool_call (không tool call nào bị block)" 'pi\.on\("tool_call"'
static_check "không trả về block:true ở bất kỳ đâu" 'block:[[:space:]]*true'
# Không network / telemetry: DB local là toàn bộ cơ chế.
# `ctx_fetch(` là tên tool, không phải lời gọi mạng ⇒ loại trừ bằng "không đứng
# sau `_`".
static_check "không gọi mạng (fetch/http/https/ws)" '(^|[^_[:alnum:]])fetch\(|https?://|WebSocket|XMLHttpRequest'
# AC4: `read` không nằm trong tập tool bị externalize.
if grep -qE -- 'EXTERNALIZED_TOOLS = new Set\(\["bash", "grep"\]\)' <<<"$EXT_CODE"; then
  printf 'PASS  chỉ externalize bash + grep (read không bao giờ bị đổi)\n'
else
  printf 'FAIL  EXTERNALIZED_TOOLS không còn đúng {"bash","grep"} — read có thể bị đổi\n' >&2
  static_fail=$((static_fail + 1))
fi
# AC1: default ON, chỉ false/0/off mới tắt.
if grep -qE -- 'value === "false" \|\| value === "0" \|\| value === "off"' <<<"$EXT_CODE"; then
  printf 'PASS  chỉ false/0/off (case-insensitive) mới tắt — default ON\n'
else
  printf 'FAIL  không thấy điều kiện tắt false/0/off — default ON có thể đã đổi\n' >&2
  static_fail=$((static_fail + 1))
fi
[ "$static_fail" -eq 0 ] || { echo "RESULT: FAIL (static)" >&2; exit 1; }

# node ≥ 22.6 chạy được .ts (type stripping); node:sqlite không cần flag từ 22.13.
# Probe thay vì giả định: base image là tag động `node:22-bookworm-slim`.
command -v node >/dev/null 2>&1 || { echo "FAIL: node không có trên PATH" >&2; exit 1; }
NODE_FLAGS=""
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/context-mode-test.XXXXXX")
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
printf 'const s = await import("node:sqlite");\nif (typeof s.DatabaseSync !== "function") process.exit(1);\n' > "$probe_dir/sqlite.mjs"
if ! node $NODE_FLAGS "$probe_dir/sqlite.mjs" >/dev/null 2>&1; then
  if node $NODE_FLAGS --experimental-sqlite "$probe_dir/sqlite.mjs" >/dev/null 2>&1; then
    NODE_FLAGS="$NODE_FLAGS --experimental-sqlite"
  else
    echo "FAIL: node $(node --version) không có node:sqlite — extension không thể chạy (không SKIP: CI phải chứng minh)" >&2
    exit 1
  fi
fi

# Extension import `typebox` (schema của tool) — package đó chỉ tồn tại trong
# binary Pi. Stub qua module resolver để test chạy offline, không `npm install`,
# không thêm package.json vào repo.
cat > "$TEST_ROOT/stub-typebox.mjs" <<'STUB'
// Chỉ đúng bề mặt mà extension dùng: Type.Object/String/Number/Optional.
// Driver không validate tham số (nó gọi thẳng `execute`), nên stub chỉ cần
// không ném lỗi và trả về hình dạng JSON-schema quen thuộc.
export const Type = {
  Object: (properties, options = {}) => ({ type: "object", properties, ...options }),
  String: (options = {}) => ({ type: "string", ...options }),
  Number: (options = {}) => ({ type: "number", ...options }),
  Optional: (schema) => ({ ...schema, optional: true }),
};
STUB
cat > "$TEST_ROOT/stub-pi.mjs" <<'STUB'
export function isToolCallEventType(toolName, event) {
  return event?.toolName === toolName;
}
STUB
cat > "$TEST_ROOT/resolver.mjs" <<'RESOLVER'
const TYPEBOX = new URL("./stub-typebox.mjs", import.meta.url).href;
const PI = new URL("./stub-pi.mjs", import.meta.url).href;
export async function resolve(specifier, context, next) {
  if (specifier === "typebox") return { url: TYPEBOX, shortCircuit: true };
  if (specifier === "@earendil-works/pi-coding-agent") return { url: PI, shortCircuit: true };
  return next(specifier, context);
}
RESOLVER
cat > "$TEST_ROOT/register.mjs" <<'REGISTER'
import { register } from "node:module";
register("./resolver.mjs", import.meta.url);
REGISTER

cat > "$TEST_ROOT/driver.mjs" <<'DRIVER'
// Behaviour driver: fake `pi`, hand-built events, assert trên patch + tool.
import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const EXT = process.argv[2];
const mod = await import(pathToFileURL(EXT).href);
const factory = mod.default;

let fails = 0;
let passes = 0;
const ok = (m) => { passes++; console.log(`PASS  ${m}`); };
// FAIL đi ra console.error GỐC: log của extension bị chặn bên dưới (chính là
// thứ ta assert), một dòng FAIL bị nuốt sẽ che mất bằng chứng mutation check.
const originalConsoleError = console.error;
const bad = (m) => { fails++; originalConsoleError(`FAIL  ${m}`); };

const logs = [];
console.error = (...args) => logs.push(args.map(String).join(" "));

const ROOT = mkdtempSync(join(tmpdir(), "cm-driver-"));

/** Gọi factory với env tạm; trả về registrations + tools + lỗi (nếu có). */
function loadSession(env = {}) {
  const saved = { ...process.env };
  for (const key of Object.keys(process.env)) {
    if (key.startsWith("CONTEXT_MODE_")) delete process.env[key];
  }
  for (const [key, value] of Object.entries(env)) {
    if (value !== undefined) process.env[key] = String(value);
  }
  const registrations = [];
  const tools = new Map();
  const pi = {
    on: (name, fn) => registrations.push({ name, fn }),
    registerTool: (def) => tools.set(def.name, def),
  };
  let threw;
  try {
    factory(pi);
  } catch (error) {
    threw = error;
  }
  for (const key of Object.keys(process.env)) delete process.env[key];
  Object.assign(process.env, saved);
  const names = registrations.map((r) => r.name);
  return {
    threw,
    names,
    tools,
    toolResult: registrations.find((r) => r.name === "tool_result")?.fn,
    shutdown: registrations.find((r) => r.name === "session_shutdown")?.fn,
  };
}

async function callTool(session, name, params) {
  const def = session.tools.get(name);
  if (!def) return { missing: true };
  let result;
  let error;
  try {
    result = await def.execute("call-1", params, undefined, undefined, { cwd: ROOT });
  } catch (e) {
    error = e;
  }
  return { result, error };
}

function textOf(result) {
  const content = result?.content;
  if (!Array.isArray(content)) return "";
  return content.map((b) => (b?.type === "text" ? b.text : "")).join("\n");
}

const sha = (s) => createHash("sha256").update(Buffer.from(s, "utf8")).digest("hex");

function bigText(lines = 3000) {
  const out = [];
  for (let i = 1; i <= lines; i++) {
    if (i === 500) out.push(`line ${i} MARKER-ALPHA-42 padding padding padding`);
    else if (i === lines) out.push(`line ${i} TAIL-MARKER-OMEGA padding padding padding`);
    else out.push(`line ${i} ${"x".repeat(40)}`);
  }
  return out.join("\n");
}

// ── AC1: default ON ────────────────────────────────────────────────────────
{
  const dataDir = join(ROOT, "ac1-on");
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: dataDir });
  if (session.threw) bad(`AC1 default: factory THROW (${session.threw})`);
  else ok("AC1 default (không set env): factory không throw");
  if (session.names.includes("tool_result") && session.names.includes("session_shutdown")) {
    ok(`AC1 default: đăng ký tool_result + session_shutdown (${session.names.join(", ")})`);
  } else {
    bad(`AC1 default: registrations = [${session.names.join(", ")}] — thiếu tool_result/session_shutdown`);
  }
  if (session.tools.has("ctx_search") && session.tools.has("ctx_fetch")) {
    ok("AC1 default: đăng ký đủ 2 tool tra cứu (ctx_search, ctx_fetch)");
  } else {
    bad(`AC1 default: tool = [${[...session.tools.keys()].join(", ")}] — thiếu ctx_search/ctx_fetch`);
  }
  if (logs.some((l) => l.includes("context_mode = enabled"))) ok("AC1 default: log có 'context_mode = enabled'");
  else bad("AC1 default: không có log 'context_mode = enabled'");
  if (!existsSync(join(dataDir, "context-mode.sqlite"))) {
    ok("AC1 default: chưa có file DB trước khi có output lớn (mở DB lazily)");
  } else {
    bad("AC1 default: file DB bị tạo ngay lúc load");
  }
}

// ── AC1: tắt bằng env ⇒ không handler, không tool, KHÔNG file DB ───────────
for (const value of ["false", "FALSE", "False", "0", "off", "OFF", " false "]) {
  const dataDir = join(ROOT, `ac1-off-${value.trim().toLowerCase()}`);
  const before = logs.length;
  const session = loadSession({ CONTEXT_MODE_ENABLED: value, CONTEXT_MODE_DATA_DIR: dataDir });
  const produced = logs.slice(before);
  if (session.threw) bad(`AC1 off(${value}): factory THROW (${session.threw})`);
  if (session.names.length === 0) ok(`AC1 off(${JSON.stringify(value)}): không đăng ký handler nào`);
  else bad(`AC1 off(${JSON.stringify(value)}): vẫn đăng ký [${session.names.join(", ")}]`);
  if (session.tools.size === 0) ok(`AC1 off(${JSON.stringify(value)}): không đăng ký tool nào`);
  else bad(`AC1 off(${JSON.stringify(value)}): vẫn đăng ký tool [${[...session.tools.keys()].join(", ")}]`);
  if (produced.some((l) => l.includes("context_mode = disabled"))) {
    ok(`AC1 off(${JSON.stringify(value)}): log có 'context_mode = disabled'`);
  } else {
    bad(`AC1 off(${JSON.stringify(value)}): thiếu log 'context_mode = disabled' (log=${JSON.stringify(produced)})`);
  }
  if (!existsSync(dataDir)) ok(`AC1 off(${JSON.stringify(value)}): KHÔNG tạo thư mục/DB`);
  else bad(`AC1 off(${JSON.stringify(value)}): đã tạo ${dataDir} — DB/file không được tồn tại`);
}
// Giá trị "bật" phải vẫn bật (default ON, chỉ false/0/off mới tắt).
for (const value of ["true", "1", "on", "yes", ""]) {
  const session = loadSession({ CONTEXT_MODE_ENABLED: value, CONTEXT_MODE_DATA_DIR: join(ROOT, `ac1-on-${value || "empty"}`) });
  if (session.names.includes("tool_result")) ok(`AC1 on(${JSON.stringify(value)}): vẫn bật`);
  else bad(`AC1 on(${JSON.stringify(value)}): bị tắt oan`);
}

// ── AC2: bash > ngưỡng ⇒ tóm tắt + handle; ctx_fetch byte-identical ────────
let storedText = "";
let storedHandle = "";
{
  const dataDir = join(ROOT, "ac2");
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: dataDir });
  storedText = bigText(3000);
  const event = { toolName: "bash", input: { command: "npm test" }, content: [{ type: "text", text: storedText }] };
  const before = JSON.stringify(event.content);
  let patch;
  let error;
  try {
    patch = await session.toolResult(event);
  } catch (e) {
    error = e;
  }
  if (error) bad(`AC2: handler THROW (${error})`);
  const summary = patch?.content?.[0]?.text ?? "";
  if (!summary) {
    bad("AC2: handler không trả patch content nào cho output > ngưỡng");
  } else {
    ok("AC2: output > 16384 byte ⇒ context nhận bản tóm tắt");
    if (JSON.stringify(event.content) === before) ok("AC2: event gốc không bị mutate (patch trả về, không sửa tại chỗ)");
    else bad("AC2: event.content bị mutate tại chỗ");
    const match = summary.match(/handle: (ctx-[a-z0-9-]+)/);
    if (match) {
      storedHandle = match[1];
      ok(`AC2: tóm tắt có handle (${storedHandle})`);
    } else {
      bad("AC2: tóm tắt không có dòng 'handle: ctx-…'");
    }
    if (summary.includes("lines: 3000") && summary.includes("bytes: ")) ok("AC2: tóm tắt nêu số dòng + số byte");
    else bad("AC2: tóm tắt thiếu số dòng/số byte");
    if (summary.includes("line 1 ") && summary.includes("TAIL-MARKER-OMEGA")) ok("AC2: tóm tắt có ~40 dòng đầu + ~20 dòng cuối");
    else bad("AC2: tóm tắt thiếu đầu/cuối");
    if (summary.length < storedText.length / 4) ok(`AC2: tóm tắt nhỏ hơn nhiều so với raw (${summary.length} vs ${storedText.length})`);
    else bad(`AC2: tóm tắt (${summary.length}) không nhỏ hơn raw (${storedText.length}) đáng kể`);
    if (summary.includes("ctx_fetch") && summary.includes("ctx_search")) ok("AC2: tóm tắt nêu cách gọi tool tra cứu");
    else bad("AC2: tóm tắt không nêu cách tra cứu");
  }

  // ctx_fetch toàn bộ ⇒ byte-identical
  const full = await callTool(session, "ctx_fetch", { handle: storedHandle });
  if (full.error) bad(`AC2: ctx_fetch THROW (${full.error})`);
  const fetched = textOf(full.result);
  if (fetched === storedText && sha(fetched) === sha(storedText)) {
    ok(`AC2: ctx_fetch trả raw byte-identical (sha256 ${sha(fetched).slice(0, 16)}…)`);
  } else {
    bad(`AC2: ctx_fetch KHÔNG byte-identical (dài ${fetched.length} vs ${storedText.length})`);
  }

  // AC9: DB 0600 trong thư mục 0700, không log nội dung output
  const dbPath = join(dataDir, "context-mode.sqlite");
  if (existsSync(dbPath)) {
    const fileMode = statSync(dbPath).mode & 0o777;
    const dirMode = statSync(dataDir).mode & 0o777;
    if (fileMode === 0o600) ok("AC9: file DB mode 600");
    else bad(`AC9: file DB mode ${fileMode.toString(8)} — phải là 600`);
    if (dirMode === 0o700) ok("AC9: thư mục data mode 700");
    else bad(`AC9: thư mục data mode ${dirMode.toString(8)} — phải là 700`);
  } else {
    bad("AC9: không thấy file DB sau khi externalize");
  }
  if (!logs.some((l) => l.includes("MARKER-ALPHA-42") || l.includes("TAIL-MARKER-OMEGA"))) {
    ok("AC9: log không chứa nội dung output");
  } else {
    bad("AC9: log chứa nội dung output");
  }

  // AC7: ctx_search đúng dòng + snippet
  const search = await callTool(session, "ctx_search", { handle: storedHandle, query: "MARKER-ALPHA-42" });
  if (search.error) bad(`AC7: ctx_search THROW (${search.error})`);
  const searchText = textOf(search.result);
  if (searchText.includes("L500") && searchText.includes("MARKER-ALPHA-42")) {
    ok("AC7: ctx_search trả đúng số dòng (L500) + snippet khớp query");
  } else {
    bad(`AC7: ctx_search sai (${JSON.stringify(searchText.slice(0, 160))})`);
  }
  const miss = await callTool(session, "ctx_search", { handle: storedHandle, query: "khong-ton-tai-zzz" });
  if (miss.error) bad(`AC7: ctx_search (không khớp) THROW (${miss.error})`);
  if (textOf(miss.result).includes("Không có dòng nào khớp")) ok("AC7: ctx_search không khớp ⇒ thông báo rõ, không crash");
  else bad(`AC7: ctx_search không khớp trả về ${JSON.stringify(textOf(miss.result).slice(0, 120))}`);

  // AC7: ctx_fetch range sai ⇒ lỗi rõ, không crash
  for (const params of [
    { handle: storedHandle, startLine: 0, endLine: 10 },
    { handle: storedHandle, startLine: 10, endLine: 5 },
    { handle: storedHandle, startLine: 1, endLine: 999999 },
    { handle: storedHandle, startLine: 1.5, endLine: 2 },
    { handle: storedHandle, startLine: Number.NaN, endLine: 2 },
  ]) {
    const res = await callTool(session, "ctx_fetch", params);
    if (res.error) bad(`AC7: ctx_fetch(${JSON.stringify(params)}) THROW (${res.error})`);
    else if (res.result?.isError === true && textOf(res.result).startsWith("LỖI")) {
      ok(`AC7: ctx_fetch(${JSON.stringify(params)}) ⇒ lỗi rõ, không crash`);
    } else {
      bad(`AC7: ctx_fetch(${JSON.stringify(params)}) không báo lỗi rõ (${JSON.stringify(textOf(res.result).slice(0, 120))})`);
    }
  }
  const unknown = await callTool(session, "ctx_fetch", { handle: "ctx-khong-ton-tai" });
  if (unknown.error) bad(`AC7: ctx_fetch handle lạ THROW (${unknown.error})`);
  else if (unknown.result?.isError === true) ok("AC7: ctx_fetch handle không tồn tại ⇒ lỗi rõ");
  else bad("AC7: ctx_fetch handle không tồn tại không báo lỗi");

  // ctx_fetch theo khoảng dòng đúng nội dung
  const partial = await callTool(session, "ctx_fetch", { handle: storedHandle, startLine: 500, endLine: 500 });
  const expectedLine = storedText.split("\n")[499];
  if (textOf(partial.result) === expectedLine) ok("AC7: ctx_fetch khoảng 500–500 trả đúng dòng 500");
  else bad(`AC7: ctx_fetch khoảng 500–500 sai (${JSON.stringify(textOf(partial.result).slice(0, 80))})`);

  // shutdown: 1 dòng stats
  const beforeShutdown = logs.length;
  session.shutdown?.({ reason: "quit" });
  const tail = logs.slice(beforeShutdown);
  if (tail.some((l) => l.includes("context_mode stats = externalized=1") && l.includes("bytes_in=") && l.includes("bytes_out="))) {
    ok("Quan sát: session_shutdown in 1 dòng 'context_mode stats = …'");
  } else {
    bad(`Quan sát: thiếu dòng stats (${JSON.stringify(tail)})`);
  }
}

// ── AC3: lệnh khớp exclude ⇒ không đổi một byte ────────────────────────────
{
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: join(ROOT, "ac3") });
  const text = bigText(2000);
  for (const command of [
    "multica issue get 01a25 --output json",
    "git diff",
    "git show HEAD~1",
    "echo x && git diff --stat",
    "\"$MULTICA_CLI_PATH\" issue comment list X --output json",
  ]) {
    const event = { toolName: "bash", input: { command }, content: [{ type: "text", text }] };
    const before = JSON.stringify(event.content);
    let patch;
    let error;
    try {
      patch = await session.toolResult(event);
    } catch (e) {
      error = e;
    }
    if (error) bad(`AC3 (${command}): handler THROW (${error})`);
    else if (patch === undefined && JSON.stringify(event.content) === before) {
      ok(`AC3: '${command}' ⇒ kết quả không đổi một byte`);
    } else {
      bad(`AC3: '${command}' bị externalize — gate review cần byte chính xác`);
    }
  }
  // Lệnh KHÔNG khớp exclude thì vẫn bị externalize (đúng ý đồ).
  const event = { toolName: "bash", input: { command: "npm run build" }, content: [{ type: "text", text }] };
  const patch = await session.toolResult(event);
  if (patch?.content?.[0]?.text?.includes("handle: ctx-")) ok("AC3: lệnh không khớp exclude vẫn được externalize");
  else bad("AC3: lệnh không khớp exclude lại KHÔNG được externalize");
  // `grep` không có command text ⇒ không áp exclude, vẫn externalize.
  const grepEvent = { toolName: "grep", input: { pattern: "foo", path: "src" }, content: [{ type: "text", text }] };
  const grepPatch = await session.toolResult(grepEvent);
  if (grepPatch?.content?.[0]?.text?.includes("handle: ctx-")) ok("AC3: tool grep > ngưỡng vẫn được externalize");
  else bad("AC3: tool grep > ngưỡng không được externalize");
}

// ── AC4: read (và tool khác) không bao giờ bị đổi ──────────────────────────
{
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: join(ROOT, "ac4") });
  const text = bigText(2000);
  for (const toolName of ["read", "write", "edit", "codemode", "ctx_fetch", "my_custom_tool"]) {
    const event = { toolName, input: { path: "/etc/hosts" }, content: [{ type: "text", text }] };
    const before = JSON.stringify(event.content);
    let patch;
    let error;
    try {
      patch = await session.toolResult(event);
    } catch (e) {
      error = e;
    }
    if (error) bad(`AC4 ${toolName}: handler THROW (${error})`);
    else if (patch === undefined && JSON.stringify(event.content) === before) {
      ok(`AC4: ${toolName} ⇒ kết quả không bị đổi`);
    } else {
      bad(`AC4: ${toolName} bị externalize — chỉ bash/grep mới được phép`);
    }
  }
}

// ── Ngưỡng + hình dạng content lạ ──────────────────────────────────────────
{
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: join(ROOT, "threshold") });
  const exact = "a".repeat(16384);
  const over = "a".repeat(16385);
  const e1 = { toolName: "bash", input: { command: "yes" }, content: [{ type: "text", text: exact }] };
  const p1 = await session.toolResult(e1);
  if (p1 === undefined) ok("Ngưỡng: đúng 16384 byte ⇒ không externalize");
  else bad("Ngưỡng: 16384 byte lại bị externalize");
  const e2 = { toolName: "bash", input: { command: "yes" }, content: [{ type: "text", text: over }] };
  const p2 = await session.toolResult(e2);
  if (p2?.content?.[0]?.text?.includes("handle: ctx-")) ok("Ngưỡng: 16385 byte ⇒ externalize");
  else bad("Ngưỡng: 16385 byte không được externalize");

  const image = { toolName: "bash", input: { command: "x" }, content: [{ type: "image", data: "AAAA" }] };
  const beforeImage = JSON.stringify(image.content);
  const p3 = await session.toolResult(image);
  if (p3 === undefined && JSON.stringify(image.content) === beforeImage) ok("Content có block ảnh ⇒ để nguyên (không đoán)");
  else bad("Content có block ảnh bị đổi");

  for (const [label, event] of [
    ["content: null", { toolName: "bash", input: { command: "x" }, content: null }],
    ["content: 42", { toolName: "bash", input: { command: "x" }, content: 42 }],
    ["event: {}", {}],
    ["event: null", null],
  ]) {
    let error;
    try {
      await session.toolResult(event);
    } catch (e) {
      error = e;
    }
    if (!error) ok(`${label}: không throw`);
    else bad(`${label}: handler THROW (${error})`);
  }

  // Ngưỡng theo env
  const custom = loadSession({ CONTEXT_MODE_DATA_DIR: join(ROOT, "minbytes"), CONTEXT_MODE_MIN_BYTES: "100" });
  const small = { toolName: "bash", input: { command: "x" }, content: [{ type: "text", text: "b".repeat(200) }] };
  const p4 = await custom.toolResult(small);
  if (p4?.content?.[0]?.text?.includes("handle: ctx-")) ok("CONTEXT_MODE_MIN_BYTES=100 ⇒ 200 byte được externalize");
  else bad("CONTEXT_MODE_MIN_BYTES=100 không có hiệu lực");
}

// ── AC6: data dir không ghi được ⇒ đúng 1 dòng WARN, không retry loop ──────
{
  const blocker = join(ROOT, "not-a-dir");
  writeFileSync(blocker, "file");
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: join(blocker, "sub") });
  const text = bigText(2000);
  const before = logs.length;
  let warns = 0;
  for (let i = 0; i < 3; i++) {
    const event = { toolName: "bash", input: { command: `run ${i}` }, content: [{ type: "text", text }] };
    const original = JSON.stringify(event.content);
    let patch;
    let error;
    try {
      patch = await session.toolResult(event);
    } catch (e) {
      error = e;
    }
    if (error) bad(`AC6: handler THROW ở lần ${i + 1} (${error}) — run phải chạy bình thường`);
    if (patch !== undefined) bad(`AC6: lần ${i + 1} vẫn trả patch dù DB không mở được`);
    if (JSON.stringify(event.content) !== original) bad(`AC6: lần ${i + 1} đổi content dù DB không mở được`);
  }
  warns = logs.slice(before).filter((l) => l.includes("WARN")).length;
  if (warns === 1) ok("AC6: đúng 1 dòng WARN cho 3 lần thử (không retry loop)");
  else bad(`AC6: có ${warns} dòng WARN — phải đúng 1`);
  if (!logs.slice(before).some((l) => l.includes("tắt context-mode"))) bad("AC6: WARN không nói rõ là đã tắt");

  const tool = await callTool(session, "ctx_fetch", { handle: "ctx-x" });
  if (tool.error) bad(`AC6: ctx_fetch THROW sau khi tắt (${tool.error})`);
  else if (tool.result?.isError === true) ok("AC6: ctx_fetch sau khi tắt ⇒ lỗi rõ, không crash");
  else bad("AC6: ctx_fetch sau khi tắt không báo lỗi rõ");
}

// ── Cấu hình exclude sai regex ⇒ fail-closed (không externalize multica) ───
{
  const before = logs.length;
  const session = loadSession({
    CONTEXT_MODE_DATA_DIR: join(ROOT, "badregex"),
    CONTEXT_MODE_EXCLUDE_COMMANDS: "multica|(",
  });
  const produced = logs.slice(before);
  if (session.names.length === 0 && produced.some((l) => l.includes("WARN"))) {
    ok("Exclude regex không hợp lệ ⇒ tắt hẳn + 1 dòng WARN (fail-closed)");
  } else {
    bad(`Exclude regex không hợp lệ: registrations=[${session.names.join(", ")}] log=${JSON.stringify(produced)}`);
  }
}

// ── D1/D2 (QA HYP-439): size cap sau MỖI insert + TTL ─────────────────────
{
  const capMb = 2;
  const capBytes = capMb * 1024 * 1024;
  const dataDir = join(ROOT, "cap");
  const session = loadSession({
    CONTEXT_MODE_DATA_DIR: dataDir,
    CONTEXT_MODE_MAX_DB_MB: String(capMb),
    CONTEXT_MODE_MIN_BYTES: "1000",
  });
  const dbPath = join(dataDir, "context-mode.sqlite");
  const handles = [];
  const sizes = [];
  for (let i = 0; i < 6; i++) {
    const text = bigText(3000);
    const event = { toolName: "bash", input: { command: `cap-run ${i}` }, content: [{ type: "text", text }] };
    let error;
    let patch;
    try {
      patch = await session.toolResult(event);
    } catch (e) {
      error = e;
    }
    if (error) bad(`D1: handler THROW ở lần ${i + 1} (${error})`);
    const m = (patch?.content?.[0]?.text ?? "").match(/handle: (ctx-[a-z0-9-]+)/);
    handles.push(m ? m[1] : null);
    sizes.push(existsSync(dbPath) ? statSync(dbPath).size : 0);
  }
  const maxSize = Math.max(...sizes);
  console.log(
    `INFO  D1 kích thước DB sau từng insert (MiB, cap ${capMb}): ` +
      sizes.map((s) => (s / 1048576).toFixed(2)).join(", "),
  );
  if (maxSize <= capBytes) {
    ok(`D1: DB không bao giờ vượt cap (max ${(maxSize / 1048576).toFixed(2)} MiB ≤ ${capMb} MiB qua 6 insert)`);
  } else {
    bad(`D1: DB vượt cap (max ${(maxSize / 1048576).toFixed(2)} MiB > ${capMb} MiB) — cap chỉ được kiểm lúc mở DB`);
  }
  const newest = handles[handles.length - 1];
  if (newest) {
    const res = await callTool(session, "ctx_fetch", { handle: newest });
    if (!res.error && res.result?.isError !== true && textOf(res.result).length > 0) {
      ok("D1: entry vừa ghi KHÔNG bị evict cùng các entry cũ");
    } else {
      bad("D1: entry vừa ghi bị evict — chọn victim theo created_at thuần trên row cùng millisecond");
    }
  } else {
    bad("D1: insert cuối không trả handle (entry vừa ghi bị mất)");
  }
  const oldest = handles[0];
  if (oldest) {
    const res = await callTool(session, "ctx_fetch", { handle: oldest });
    if (res.result?.isError === true) ok("D1: entry cũ nhất đã bị evict để giữ cap (ctx_fetch báo lỗi rõ)");
    else bad("D1: DB dưới cap mà entry cũ vẫn còn — evict không chạy");
  }
}

// ── D1: một entry lớn hơn cả cap ⇒ KHÔNG lưu, kết quả tool giữ nguyên ────
{
  const dataDir = join(ROOT, "cap-single");
  const before = logs.length;
  const session = loadSession({
    CONTEXT_MODE_DATA_DIR: dataDir,
    CONTEXT_MODE_MAX_DB_MB: "1",
    CONTEXT_MODE_MIN_BYTES: "1000",
  });
  const text = bigText(40000);
  const event = { toolName: "bash", input: { command: "huge" }, content: [{ type: "text", text }] };
  const original = JSON.stringify(event.content);
  let patch;
  let error;
  try {
    patch = await session.toolResult(event);
  } catch (e) {
    error = e;
  }
  if (error) bad(`D1 (entry quá cap): handler THROW (${error})`);
  if (patch === undefined && JSON.stringify(event.content) === original) {
    ok("D1: entry lớn hơn cả cap ⇒ không externalize, kết quả tool giữ nguyên");
  } else {
    bad("D1: entry lớn hơn cả cap vẫn được lưu — DB vượt cap");
  }
  const warns = logs.slice(before).filter((l) => l.includes("WARN"));
  if (warns.length === 1) ok("D1: đúng 1 dòng WARN cho entry quá cap");
  else bad(`D1: ${warns.length} dòng WARN cho entry quá cap — phải đúng 1`);
  const dbPath = join(dataDir, "context-mode.sqlite");
  if (!existsSync(dbPath) || statSync(dbPath).size <= 1024 * 1024) {
    ok("D1: DB không vượt 1 MiB khi entry quá cap");
  } else {
    bad(`D1: DB ${(statSync(dbPath).size / 1048576).toFixed(2)} MiB > 1 MiB`);
  }
}

// ── D2/AC9: TTL dọn entry quá hạn, entry mới vẫn còn ─────────────────────
{
  const dataDir = join(ROOT, "ttl");
  const session = loadSession({ CONTEXT_MODE_DATA_DIR: dataDir, CONTEXT_MODE_TTL_HOURS: "1" });
  const text = bigText(2000);
  const p1 = await session.toolResult({ toolName: "bash", input: { command: "ttl-1" }, content: [{ type: "text", text }] });
  const h1 = (p1?.content?.[0]?.text ?? "").match(/handle: (ctx-[a-z0-9-]+)/)?.[1];
  if (!h1) {
    bad("D2: không lấy được handle đầu tiên cho test TTL");
  } else {
    const { DatabaseSync } = await import("node:sqlite");
    const dbh = new DatabaseSync(join(dataDir, "context-mode.sqlite"));
    dbh.prepare("UPDATE blobs SET created_at = ? WHERE handle = ?").run(Date.now() - 48 * 3600_000, h1);
    dbh.close();

    const p2 = await session.toolResult({ toolName: "bash", input: { command: "ttl-2" }, content: [{ type: "text", text }] });
    const h2 = (p2?.content?.[0]?.text ?? "").match(/handle: (ctx-[a-z0-9-]+)/)?.[1];
    const gone = await callTool(session, "ctx_fetch", { handle: h1 });
    if (gone.error) bad(`D2: ctx_fetch handle quá hạn THROW (${gone.error})`);
    else if (gone.result?.isError === true) ok("D2/AC9: entry quá TTL bị dọn (ctx_fetch báo lỗi rõ)");
    else bad("D2/AC9: entry quá TTL vẫn còn — prune TTL không chạy");
    if (h2) {
      const alive = await callTool(session, "ctx_fetch", { handle: h2 });
      if (!alive.error && alive.result?.isError !== true) ok("D2: entry mới vẫn đọc được sau khi dọn TTL");
      else bad("D2: entry mới bị dọn oan cùng entry quá hạn");
    } else {
      bad("D2: insert thứ hai không trả handle");
    }
  }
}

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

# ── Lớp 2: extension có load được trong Pi THẬT không (AC8) ────────────────
# Stub `typebox` chứng minh logic, KHÔNG chứng minh được rằng import đó resolve
# được trong binary Pi (binary là bundle, không có node_modules). Pi in
# `Error: Failed to load extension "…"` rồi vẫn exit 0, nên phải assert trên nội
# dung output chứ không phải exit code. `CONTEXT_MODE_SELFTEST=1` chạy đúng
# primitive mà AC8 đòi: node:sqlite + FTS5 trong chính binary.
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
  PI_DATA="$TEST_ROOT/pi-data"
  mkdir -p "$PI_HOME/.pi/agent/extensions" "$PI_DATA"
  cp "$EXT" "$PI_HOME/.pi/agent/extensions/context-mode.ts"
  out=$(env -i HOME="$PI_HOME" PATH="/usr/local/bin:/usr/bin:/bin" \
        CONTEXT_MODE_SELFTEST=1 CONTEXT_MODE_DATA_DIR="$PI_DATA" \
        timeout 120 "$PI_BIN" --list-models 2>&1 || true)
  if grep -qF 'Failed to load extension' <<<"$out"; then
    printf 'FAIL  load test: pi báo "Failed to load extension"\n' >&2
    grep -F 'Failed to load extension' <<<"$out" >&2
    exit 1
  fi
  printf 'PASS  load test: pi load extension không lỗi (typebox + registerTool resolve được)\n'
  if grep -qF 'context_mode = enabled' <<<"$out"; then
    printf 'PASS  load test: log có "context_mode = enabled"\n'
  else
    printf 'FAIL  load test: không thấy log "context_mode = enabled"\n' >&2
    exit 1
  fi
  if grep -qF 'context_mode selftest = ok' <<<"$out"; then
    printf 'PASS  AC8: node:sqlite + FTS5 chạy được trong chính binary pi\n'
  else
    printf 'FAIL  AC8: selftest không ok trong binary pi\n' >&2
    grep -F 'context_mode' <<<"$out" >&2 || true
    exit 1
  fi
  if [ -f "$PI_DATA/context-mode.sqlite" ] && [ "$(stat -c '%a' "$PI_DATA/context-mode.sqlite")" = "600" ]; then
    printf 'PASS  AC9: DB tạo trong binary pi có mode 600\n'
  else
    printf 'FAIL  AC9: DB trong binary pi không có mode 600 (%s)\n' "$(ls -ld "$PI_DATA" 2>/dev/null || echo missing)" >&2
    exit 1
  fi
fi

echo "RESULT: PASS"
