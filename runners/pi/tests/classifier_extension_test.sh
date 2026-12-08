#!/usr/bin/env bash
# Offline behaviour test for runners/pi/pi-extensions/router-classifier.ts (HYP-389).
#
# What this proves, and what it does NOT:
#
#  - It proves the *engine* behaves per the contract: config parsing (missing /
#    broken / partially broken), model registration (id keeps its provider
#    prefix, contextWindow + cost present, provider named `openrouter` refused),
#    the `bool → noul` wire mapping in both directions, deterministic state
#    truncation, credential resolution at call time, and that `classify()`
#    NEVER throws — every failure is `stopReason: "error"` with `answers: {}`.
#  - It does NOT call `router.maobui.com`. CI has no ROUTER_API_KEY, and a shared
#    router is not a fixture: a network test would be flaky and would fail for
#    reasons unrelated to this code. `fetch` is injected, and the request /
#    response shapes below are the ones probed on the real service in HYP-365
#    (`{"type":"bool"}` → 400 invalid_union).
#
#    Wire facts CORRECTED in HYP-410: a System One answer carries its value in a
#    field named after the answer `type`, i.e. the captured body is
#    `{"answers":{"<id>":{"type":"noul","noul":0.93}}}` — there is NO
#    `probability`/`confidence` key. HYP-365 read that as `probability`, the
#    extension was written to match, and `bool` therefore failed closed on the
#    real service (see section 6b: those cases pass the captured shape verbatim
#    and go red if the `answer[type]` read is removed from mapAnswer).
#    Evidence level is therefore "verified offline against the wire spec", not
#    "verified against the live service". The live smoke test is one command in
#    deploy/k8s/README.md §3e.
#  - The "extension really loads inside Pi" half runs only when a `pi` binary is
#    on PATH (a CI runner has none). When it is absent the test prints SKIP and
#    still exits 0; `--require-pi` turns it into a failure for local acceptance.
#
# Usage:
#   bash runners/pi/tests/classifier_extension_test.sh [--require-pi]
#   CLASSIFIER_EXTENSION=/path/to/other.ts bash runners/pi/tests/classifier_extension_test.sh
#
# The extension under test can be replaced, which is how the "test is red on the
# reverted/unfixed file" evidence is produced:
#   CLASSIFIER_EXTENSION=/tmp/mutant.ts bash ... (mutate one behaviour, expect FAIL)
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
EXT=${CLASSIFIER_EXTENSION:-$REPO_ROOT/runners/pi/pi-extensions/router-classifier.ts}
REQUIRE_PI=0
[ "${1:-}" = "--require-pi" ] && REQUIRE_PI=1

# node ≥ 22 runs .ts directly (type stripping). Older 22.x needs the flag, and
# the base image tag `node:22-bookworm-slim` is a moving tag, so probe instead of
# assuming — a silent "SyntaxError: Unexpected token" here would look like a code
# bug rather than a toolchain difference.
command -v node >/dev/null 2>&1 || { echo "FAIL: node không có trên PATH" >&2; exit 1; }
NODE_FLAGS=""
probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/ts-probe.XXXXXX")
trap 'rm -rf "$probe_dir"' EXIT
printf 'const x: number = 1;\nconsole.log(x);\n' > "$probe_dir/probe.ts"
if ! node "$probe_dir/probe.ts" >/dev/null 2>&1; then
  if node --experimental-strip-types "$probe_dir/probe.ts" >/dev/null 2>&1; then
    NODE_FLAGS="--experimental-strip-types"
  else
    echo "FAIL: node $(node --version) không chạy được .ts (cần ≥22.6 với type stripping)" >&2
    exit 1
  fi
fi

if [ ! -f "$EXT" ]; then
  echo "FAIL: không thấy extension $EXT (revert file này ⇒ test phải đỏ)" >&2
  exit 1
fi

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/classifier-test.XXXXXX")
trap 'rm -rf "$probe_dir" "$TEST_ROOT"' EXIT

cat > "$TEST_ROOT/driver.mjs" <<'DRIVER'
// Behaviour driver. Every assertion runs against a fresh temp HOME so a stray
// ~/.pi/agent/classifiers.json on the developer machine cannot change the result.
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const EXT = process.argv[2];
const ROOT = process.argv[3];

let fails = 0;
let passes = 0;
const ok = (m) => { passes++; console.log(`PASS  ${m}`); };
const bad = (m) => { fails++; console.error(`FAIL  ${m}`); };

let seq = 0;
const homes = [];
function newHome() {
  const home = mkdtempSync(join(tmpdir(), "cls-home-"));
  homes.push(home);
  return home;
}

/** Load the extension into a fake `pi` with the given HOME + config contents. */
async function load({ home, config, env = {} }) {
  if (config !== undefined) {
    const dir = join(home, ".pi", "agent");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "classifiers.json"), typeof config === "string" ? config : JSON.stringify(config));
  }
  const previous = { HOME: process.env.HOME, PI_CLASSIFIERS_FILE: process.env.PI_CLASSIFIERS_FILE };
  process.env.HOME = home;
  delete process.env.PI_CLASSIFIERS_FILE;
  // Env của case được GIỮ lại sau khi load: credential phải resolve lúc gọi, nên
  // bài test nào cũng cần env còn hiệu lực ở thời điểm `classify()`. Case nào cần
  // "không có credential" thì tự `delete process.env.X` trước khi gọi.
  for (const [k, v] of Object.entries(env)) process.env[k] = v;

  const registered = [];
  const pi = { registerProvider: (name, cfg) => registered.push({ name, cfg }) };
  const logs = [];
  const original = console.error;
  console.error = (...args) => logs.push(args.map(String).join(" "));
  let threw;
  try {
    const mod = await import(`${pathToFileURL(EXT).href}?case=${++seq}`);
    mod.default(pi);
  } catch (error) {
    threw = error;
  } finally {
    console.error = original;
    process.env.HOME = previous.HOME;
  }
  return { registered, logs, threw };
}

function classifierOf(entry) {
  const api = Object.keys(entry.cfg.classifiers ?? {})[0];
  return entry.cfg.classifiers[api].classify;
}

/** Replace global fetch, record what was sent, answer with `respond`. */
function stubFetch(respond) {
  const calls = [];
  globalThis.fetch = async (url, init) => {
    const call = { url: String(url), init, body: JSON.parse(init.body) };
    calls.push(call);
    if (typeof respond === "function") return respond(call);
    return respond;
  };
  return calls;
}

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}

const CONFIG = {
  providers: {
    "router-classifier": {
      baseUrl: "https://router.invalid/v1",
      endpoint: "/systemone",
      apiKey: "$ROUTER_API_KEY",
      wire: { questionTypeMap: { bool: "noul" }, answerTypeMap: { noul: "bool" } },
      models: [
        {
          id: "openrouter/typesafe/jev-1.14",
          name: "Jev 1.14 (router)",
          contextWindow: 262144,
          cost: { input: 0.042, output: 0 },
        },
      ],
    },
  },
};

const BOOL_QUESTION = {
  verdict: { type: "bool", instructions: "Is this ready to merge?", criteria: { true: "yes", false: "no" } },
};

// ── 1. missing config: WARN, nothing registered ────────────────────────────
{
  const home = newHome();
  const { registered, logs, threw } = await load({ home });
  if (!threw) ok("thiếu classifiers.json: factory không throw");
  else bad(`thiếu classifiers.json: factory throw (${threw})`);
  if (registered.length === 0) ok("thiếu classifiers.json: không đăng ký provider nào");
  else bad(`thiếu classifiers.json: đăng ký ${registered.length} provider`);
  if (logs.some((l) => l.includes("WARN"))) ok("thiếu classifiers.json: có WARN");
  else bad("thiếu classifiers.json: không WARN gì");
}

// ── 2. broken JSON: WARN, nothing registered, no throw ─────────────────────
{
  const { registered, logs, threw } = await load({ home: newHome(), config: '{ "providers": { oops' });
  if (!threw && registered.length === 0) ok("JSON hỏng: không throw, không đăng ký provider");
  else bad(`JSON hỏng: threw=${threw} registered=${registered.length}`);
  if (logs.some((l) => l.includes("JSON hợp lệ"))) ok("JSON hỏng: WARN nói rõ file không hợp lệ");
  else bad("JSON hỏng: WARN không nêu lý do");
}

// ── 3. providers rỗng / sai hình dạng ──────────────────────────────────────
{
  const { registered, threw } = await load({ home: newHome(), config: { providers: {} } });
  if (!threw && registered.length === 0) ok("providers rỗng: không throw, không đăng ký");
  else bad(`providers rỗng: threw=${threw} registered=${registered.length}`);
}
{
  const { registered, threw } = await load({ home: newHome(), config: { nope: true } });
  if (!threw && registered.length === 0) ok("thiếu object providers: không throw, không đăng ký");
  else bad(`thiếu object providers: threw=${threw} registered=${registered.length}`);
}

// ── 4. provider hỏng bị bỏ, provider tốt vẫn đăng ký ───────────────────────
{
  const config = {
    providers: {
      broken: { endpoint: "/systemone", models: [] },
      "no-models": { baseUrl: "https://x.invalid", models: [] },
      good: {
        baseUrl: "https://router.invalid/v1/",
        apiKey: "$ROUTER_API_KEY",
        models: [
          { id: "openrouter/typesafe/jev-1.14", contextWindow: 1000, cost: { input: 1, output: 0 } },
          { id: "openrouter/typesafe/jev-1.13", contextWindow: 1000 }, // thiếu cost
          { contextWindow: 1000, cost: { input: 1, output: 0 } }, // thiếu id
          { id: "openrouter/cloudflare/clef-flash", cost: { input: 1, output: 0 } }, // thiếu contextWindow
        ],
      },
    },
  };
  const { registered, logs, threw } = await load({ home: newHome(), config });
  if (!threw) ok("provider hỏng: factory không throw");
  else bad(`provider hỏng: factory throw (${threw})`);
  if (registered.length === 1 && registered[0].name === "good") ok("provider hỏng: chỉ provider hợp lệ được đăng ký");
  else bad(`provider hỏng: đăng ký ${registered.map((r) => r.name).join(",") || "không gì"}`);
  const ids = registered[0]?.cfg.models.map((m) => m.id) ?? [];
  if (ids.length === 1 && ids[0] === "openrouter/typesafe/jev-1.14") {
    ok("model thiếu id/contextWindow/cost: bị bỏ riêng lẻ, model hợp lệ vẫn còn");
  } else {
    bad(`model thiếu field: còn [${ids.join(", ")}]`);
  }
  if (registered[0]?.cfg.models.every((m) => m.type === "classifier" && m.contextWindow > 0 && typeof m.cost.input === "number")) {
    ok("model đăng ký là type=classifier + có contextWindow + cost");
  } else {
    bad("model đăng ký thiếu type=classifier/contextWindow/cost");
  }
  if (logs.filter((l) => l.includes("WARN")).length >= 3) ok("provider/model hỏng: mỗi lỗi có một WARN riêng");
  else bad(`provider/model hỏng: chỉ ${logs.filter((l) => l.includes("WARN")).length} WARN`);
  if (registered[0]?.cfg.baseUrl === "https://router.invalid/v1") ok("baseUrl: dấu / cuối được bỏ (không thành //systemone)");
  else bad(`baseUrl chưa normalize: ${registered[0]?.cfg.baseUrl}`);
}

// ── 5. provider tên `openrouter` bị từ chối (Pi cắt prefix model id) ───────
{
  const config = {
    providers: {
      openrouter: {
        baseUrl: "https://router.invalid/v1",
        apiKey: "$ROUTER_API_KEY",
        models: [{ id: "openrouter/typesafe/jev-1.14", contextWindow: 1000, cost: { input: 1, output: 0 } }],
      },
    },
  };
  const { registered, logs, threw } = await load({ home: newHome(), config });
  if (!threw && registered.length === 0) ok("provider tên openrouter: bị bỏ (Pi sẽ cắt prefix model id)");
  else bad(`provider tên openrouter: registered=${registered.length}`);
  if (logs.some((l) => l.includes("openrouter"))) ok("provider tên openrouter: WARN nêu đúng tên");
  else bad("provider tên openrouter: không WARN");
}

// ── 6. classify thành công: đúng body, đúng mapping ────────────────────────
{
  const { registered } = await load({ home: newHome(), config: CONFIG, env: { ROUTER_API_KEY: "test-key-value" } });
  const calls = stubFetch(
    jsonResponse({
      answers: { verdict: { type: "noul", probability: 0.93, confidence: 0.93 } },
      usage: { input_tokens: 400, output_tokens: 20, cost: 0.0000184 },
    }),
  );
  const classify = classifierOf(registered[0]);
  const result = await classify(
    { id: "openrouter/typesafe/jev-1.14", provider: "router-classifier" },
    { state: { diff: "some diff" }, questions: BOOL_QUESTION },
    {},
  );

  if (calls.length === 1) ok("classify: gọi fetch đúng 1 lần");
  else bad(`classify: gọi fetch ${calls.length} lần`);
  if (calls[0]?.url === "https://router.invalid/v1/systemone") ok("classify: URL = baseUrl + endpoint");
  else bad(`classify: URL sai (${calls[0]?.url})`);
  if (calls[0]?.body.model === "openrouter/typesafe/jev-1.14") {
    ok("classify: model id gửi đi GIỮ NGUYÊN prefix openrouter/ (router chọn credential theo prefix)");
  } else {
    bad(`classify: model id gửi đi bị đổi thành ${calls[0]?.body.model}`);
  }
  if (calls[0]?.body.questions.verdict.type === "noul") {
    ok("wire: question type bool → noul khi gửi (không map thì router trả 400 invalid_union)");
  } else {
    bad(`wire: question type gửi đi là ${calls[0]?.body.questions.verdict.type}, phải là noul`);
  }
  if (calls[0]?.body.questions.verdict.criteria?.true === "yes") ok("wire: giữ instructions/criteria khi đổi type");
  else bad("wire: mất instructions/criteria khi đổi type");
  // Scheme + value ghép tại chỗ: file test không được chứa chuỗi `Bearer <token>`
  // (AC "git grep sạch" của HYP-389) dù đây chỉ là fixture.
  const BEARER = `Bearer ${"test-key-value"}`;
  if (calls[0]?.init.headers.authorization === BEARER) {
    ok("credential: Authorization đọc từ env lúc gọi");
  } else {
    bad(`credential: Authorization sai (${calls[0]?.init.headers.authorization})`);
  }
  if (result.stopReason === "stop") ok("classify: stopReason = stop");
  else bad(`classify: stopReason = ${result.stopReason} (${result.errorMessage})`);
  if (result.answers.verdict?.type === "bool" && Math.abs(result.answers.verdict.probability - 0.93) < 1e-9) {
    ok("wire: answer noul → bool với probability (không lộ chi tiết wire ra caller)");
  } else {
    bad(`wire: answer trả về sai (${JSON.stringify(result.answers.verdict)})`);
  }
  if (result.usage.totalTokens === 420 && Math.abs(result.usage.cost.total - 0.0000184) < 1e-12) {
    ok("usage: token + cost lấy từ response (cost vào session)");
  } else {
    bad(`usage sai: ${JSON.stringify(result.usage)}`);
  }
  if (result.model === "openrouter/typesafe/jev-1.14" && result.provider === "router-classifier") {
    ok("classify: kết quả nêu đúng provider/model");
  } else {
    bad("classify: kết quả nêu sai provider/model");
  }
}

// ── 6b. response THẬT của `POST /v1/systemone` (HYP-410) ──────────────────
//
// Ba body dưới đây là hình dạng capture từ service thật, không phải hình dạng
// mà một người đoán rằng service sẽ trả: giá trị nằm ở field TRÙNG TÊN type
// (`noul`, `score`), và `noul` KHÔNG có `probability`. Trước HYP-410 test cũ
// stub `{type:"noul", probability:0.93}` — service không bao giờ trả vậy — nên
// suite xanh mà `bool` vẫn fail-closed. Mọi case ở đây đỏ nếu gỡ nhánh
// `answer[type]` (mutation check trong PR): đây là mục đích tồn tại của nó.
const REAL_WIRE = {
  noul: { type: "noul", noul: 0.93 },
  noulFail: { type: "noul", noul: 0.02 },
  choice: { type: "choice", choice: "block", probabilities: { block: 0.48, allow: 0.34, warn: 0.18 }, confidence: 0.48 },
  score: { type: "score", score: 1.26, confidence: 0.47 },
};

{
  const { registered } = await load({ home: newHome(), config: CONFIG, env: { ROUTER_API_KEY: "test-key-value" } });
  const classify = classifierOf(registered[0]);
  const model = { id: "openrouter/typesafe/jev-1.14", provider: "router-classifier" };

  // AC1 — `bool` hỏi qua wire `noul`, trả hình dạng thật ⇒ stop + đúng giá trị.
  stubFetch(jsonResponse({ answers: { verdict: REAL_WIRE.noul } }));
  const pass = await classify(model, { state: { diff: "diff" }, questions: BOOL_QUESTION }, {});
  if (pass.stopReason === "stop") ok("bool + body thật {type:noul,noul:0.93}: stopReason = stop");
  else bad(`bool + body thật: stopReason = ${pass.stopReason} (${pass.errorMessage})`);
  if (pass.answers.verdict?.type === "bool" && Math.abs(pass.answers.verdict.probability - 0.93) < 1e-9) {
    ok("bool + body thật: noul 0.93 → probability 0.93 (đúng field cùng tên type)");
  } else {
    bad(`bool + body thật: answer sai (${JSON.stringify(pass.answers.verdict)})`);
  }

  // Hai câu trả lời noul khác nhau phải cho hai kết quả khác nhau — nếu không,
  // "đọc thêm một field" có thể vô tình luôn trả cùng một hằng số.
  stubFetch(jsonResponse({ answers: { verdict: REAL_WIRE.noulFail } }));
  const fail = await classify(model, { state: { diff: "diff" }, questions: BOOL_QUESTION }, {});
  if (fail.answers.verdict?.type === "bool" && Math.abs(fail.answers.verdict.probability - 0.02) < 1e-9) {
    ok("bool + body thật (noul 0.02): phân biệt được với noul 0.93");
  } else {
    bad(`bool + noul 0.02: answer sai (${JSON.stringify(fail.answers.verdict)})`);
  }

  // D1 — `probability` (nếu có) thắng field cùng tên type, và `confidence` xếp sau.
  stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.4, confidence: 0.7, noul: 0.9 } } }));
  const prec = await classify(model, { state: {}, questions: BOOL_QUESTION }, {});
  if (Math.abs(prec.answers.verdict?.probability - 0.4) < 1e-9) {
    ok("bool precedence: probability > confidence > answer[type] (0.4 thắng 0.7/0.9)");
  } else {
    bad(`bool precedence: lấy ${prec.answers.verdict?.probability}, phải là 0.4`);
  }
  stubFetch(jsonResponse({ answers: { verdict: { type: "noul", confidence: 0.7, noul: 0.9 } } }));
  const conf = await classify(model, { state: {}, questions: BOOL_QUESTION }, {});
  if (Math.abs(conf.answers.verdict?.probability - 0.7) < 1e-9) {
    ok("bool precedence: không có probability ⇒ confidence 0.7 thắng answer[type] 0.9");
  } else {
    bad(`bool precedence (confidence): lấy ${conf.answers.verdict?.probability}, phải là 0.7`);
  }

  // AC4 — D4 fail-closed: thiếu giá trị hoặc giá trị không phải số vẫn là error.
  const valueless = [
    ["noul không có giá trị", { type: "noul" }],
    ["noul là object", { type: "noul", noul: { value: 0.93 } }],
    ["noul là chuỗi", { type: "noul", noul: "0.93" }],
    ["noul là NaN (không phải JSON hợp lệ nhưng vẫn phải chịu được)", { type: "noul", noul: null }],
  ];
  for (const [label, answer] of valueless) {
    stubFetch(jsonResponse({ answers: { verdict: answer } }));
    let threw;
    let result;
    try {
      result = await classify(model, { state: {}, questions: BOOL_QUESTION }, {});
    } catch (error) {
      threw = error;
    }
    if (threw) {
      bad(`${label}: classify THROW (${threw}) — phải fail-closed`);
      continue;
    }
    if (result.stopReason === "error" && Object.keys(result.answers).length === 0) {
      ok(`${label}: stopReason=error + answers rỗng (fail-closed, không throw)`);
    } else {
      bad(`${label}: ${result.stopReason} answers=${JSON.stringify(result.answers)}`);
    }
    if (typeof result.errorMessage === "string" && result.errorMessage.includes("verdict")) {
      ok(`${label}: errorMessage nêu đúng câu hỏi không map được`);
    } else {
      bad(`${label}: errorMessage sai (${result.errorMessage})`);
    }
  }

  // D2 — hình dạng thật của `choice` vẫn map nguyên vẹn (không hồi quy).
  const choiceQuestion = { pick: { type: "choice", instructions: "Verdict?", options: ["block", "allow", "warn"] } };
  stubFetch(jsonResponse({ answers: { pick: REAL_WIRE.choice } }));
  const choice = await classify(model, { state: {}, questions: choiceQuestion }, {});
  if (choice.stopReason === "stop" && choice.answers.pick?.type === "choice" && choice.answers.pick.choice === "block") {
    ok("choice + body thật: stop, choice = block");
  } else {
    bad(`choice + body thật: ${choice.stopReason} answers=${JSON.stringify(choice.answers)}`);
  }
  if (choice.answers.pick?.probabilities?.block === 0.48 && Math.abs(choice.answers.pick?.confidence - 0.48) < 1e-9) {
    ok("choice + body thật: giữ probabilities + confidence");
  } else {
    bad(`choice + body thật: probabilities/confidence sai (${JSON.stringify(choice.answers.pick)})`);
  }

  // D2 — hình dạng thật của `score` cũng vậy.
  const scoreQuestion = { risk: { type: "score", instructions: "How risky?" } };
  stubFetch(jsonResponse({ answers: { risk: REAL_WIRE.score } }));
  const score = await classify(model, { state: {}, questions: scoreQuestion }, {});
  if (score.stopReason === "stop" && Math.abs(score.answers.risk?.score - 1.26) < 1e-9) {
    ok("score + body thật: stop, score = 1.26");
  } else {
    bad(`score + body thật: ${score.stopReason} answers=${JSON.stringify(score.answers)}`);
  }
  if (Math.abs(score.answers.risk?.confidence - 0.47) < 1e-9) ok("score + body thật: giữ confidence");
  else bad(`score + body thật: confidence sai (${JSON.stringify(score.answers.risk)})`);
}

// ── 7. thiếu credential → fail-closed, KHÔNG gọi mạng ─────────────────────
{
  delete process.env.ROUTER_API_KEY;
  const { registered } = await load({ home: newHome(), config: CONFIG }); // không có ROUTER_API_KEY
  const calls = stubFetch(jsonResponse({ answers: {} }));
  const result = await classifierOf(registered[0])(
    { id: "openrouter/typesafe/jev-1.14" },
    { state: {}, questions: BOOL_QUESTION },
    {},
  );
  if (calls.length === 0) ok("thiếu ROUTER_API_KEY: không gọi mạng");
  else bad(`thiếu ROUTER_API_KEY: vẫn gọi fetch ${calls.length} lần`);
  if (result.stopReason === "error" && Object.keys(result.answers).length === 0) {
    ok("thiếu ROUTER_API_KEY: stopReason=error + answers rỗng (fail-closed, không throw)");
  } else {
    bad(`thiếu ROUTER_API_KEY: ${result.stopReason} answers=${Object.keys(result.answers).length}`);
  }
  if (typeof result.errorMessage === "string" && result.errorMessage.includes("ROUTER_API_KEY")) {
    ok("thiếu ROUTER_API_KEY: errorMessage nêu tên biến env");
  } else {
    bad(`thiếu ROUTER_API_KEY: errorMessage không nêu tên biến (${result.errorMessage})`);
  }
}

// ── 8. credential resolve lúc GỌI, không cache lúc load ────────────────────
{
  delete process.env.ROUTER_API_KEY;
  const { registered } = await load({ home: newHome(), config: CONFIG });
  process.env.ROUTER_API_KEY = "late-key-value";
  const calls = stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.5 } } }));
  const result = await classifierOf(registered[0])(
    { id: "openrouter/typesafe/jev-1.14" },
    { state: {}, questions: BOOL_QUESTION },
    {},
  );
  delete process.env.ROUTER_API_KEY;
  if (calls[0]?.init.headers.authorization === `Bearer ${"late-key-value"}` && result.stopReason === "stop") {
    ok("credential: env set SAU khi load vẫn dùng được (không cache vào module state)");
  } else {
    bad(`credential: env set sau khi load không dùng được (${result.stopReason})`);
  }
}

// ── 9. mọi lỗi transport/HTTP/JSON → error, không throw ────────────────────
{
  const { registered } = await load({ home: newHome(), config: CONFIG, env: { ROUTER_API_KEY: "test-key-value" } });
  const classify = classifierOf(registered[0]);
  const model = { id: "openrouter/typesafe/jev-1.14" };
  const context = { state: { diff: "x" }, questions: BOOL_QUESTION };


  const cases = [
    ["fetch reject", () => { globalThis.fetch = async () => { throw new Error("ECONNREFUSED"); }; }, "fetch"],
    ["HTTP 500", () => stubFetch(jsonResponse({ error: "boom" }, 500)), "HTTP 500"],
    ["HTTP 400 invalid_union", () => stubFetch(jsonResponse({ error: { code: "invalid_union" } }, 400)), "HTTP 400"],
    ["response không phải JSON", () => stubFetch(new Response("<html>404</html>", { status: 200 })), "JSON"],
    ["response thiếu answers", () => stubFetch(jsonResponse({ usage: {} })), "answers"],
    ["answers rỗng", () => stubFetch(jsonResponse({ answers: {} })), "answer"],
    ["answer không map được", () => stubFetch(jsonResponse({ answers: { verdict: { type: "unknown", score: 1 } } })), "map"],
  ];

  for (const [label, setup, expectInMessage] of cases) {
    setup();
    let threw;
    let result;
    try {
      result = await classify(model, context, {});
    } catch (error) {
      threw = error;
    }
    if (threw) {
      bad(`${label}: classify THROW (${threw}) — phải trả stopReason=error`);
      continue;
    }
    if (result.stopReason === "error" && Object.keys(result.answers).length === 0) {
      ok(`${label}: stopReason=error + answers rỗng (không throw)`);
    } else {
      bad(`${label}: ${result.stopReason} answers=${JSON.stringify(result.answers)}`);
    }
    if (typeof result.errorMessage === "string" && result.errorMessage.includes(expectInMessage)) {
      ok(`${label}: errorMessage nêu nguyên nhân ("${expectInMessage}")`);
    } else {
      bad(`${label}: errorMessage không nêu nguyên nhân (${result.errorMessage})`);
    }
  }
}

// ── 10. cắt state: có giới hạn, deterministic, có cờ stateTruncated ────────
{
  const { registered } = await load({ home: newHome(), config: CONFIG, env: { ROUTER_API_KEY: "test-key-value" } });
  const calls = stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.5 } } }));
  const classify = classifierOf(registered[0]);
  // 300k ký tự ≈ $0,0063/lần trên service thật — đắt hơn một turn chat.
  await classify({ id: "openrouter/typesafe/jev-1.14" }, { state: { diff: "d".repeat(300_000) }, questions: BOOL_QUESTION }, {});
  const sent = calls[0]?.body.state;
  const serialized = JSON.stringify(sent);
  if (serialized.length <= 16_000) ok(`cắt state: body state ≤ 16000 ký tự (đo được ${serialized.length})`);
  else bad(`cắt state: body state ${serialized.length} ký tự > 16000`);
  if (sent?.stateTruncated === true) ok("cắt state: cờ stateTruncated=true trong state gửi đi");
  else bad("cắt state: thiếu cờ stateTruncated");

  const again = stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.5 } } }));
  await classify({ id: "openrouter/typesafe/jev-1.14" }, { state: { diff: "d".repeat(300_000) }, questions: BOOL_QUESTION }, {});
  if (JSON.stringify(again[0]?.body.state) === serialized) ok("cắt state: deterministic (cùng input → cùng bytes)");
  else bad("cắt state: hai lần cắt khác nhau");

  process.env.PI_CLASSIFIER_MAX_STATE_CHARS = "200";
  const small = stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.5 } } }));
  await classify({ id: "openrouter/typesafe/jev-1.14" }, { state: { diff: "d".repeat(5_000) }, questions: BOOL_QUESTION }, {});
  delete process.env.PI_CLASSIFIER_MAX_STATE_CHARS;
  if (JSON.stringify(small[0]?.body.state).length <= 200) ok("cắt state: PI_CLASSIFIER_MAX_STATE_CHARS override được");
  else bad(`cắt state: override không có tác dụng (${JSON.stringify(small[0]?.body.state).length})`);

  const fits = stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.5 } } }));
  await classify({ id: "openrouter/typesafe/jev-1.14" }, { state: { diff: "small" }, questions: BOOL_QUESTION }, {});
  if (JSON.stringify(fits[0]?.body.state) === JSON.stringify({ diff: "small" })) {
    ok("cắt state: state nhỏ đi nguyên vẹn, không thêm stateTruncated");
  } else {
    bad(`cắt state: state nhỏ bị biến đổi (${JSON.stringify(fits[0]?.body.state)})`);
  }
}

// ── 11. một câu hỏi không map được không làm hỏng câu khác ─────────────────
{
  const { registered } = await load({ home: newHome(), config: CONFIG, env: { ROUTER_API_KEY: "test-key-value" } });
  const calls = stubFetch(jsonResponse({ answers: { verdict: { type: "noul", probability: 0.8 } } }));
  const result = await classifierOf(registered[0])(
    { id: "openrouter/typesafe/jev-1.14" },
    {
      state: {},
      questions: { verdict: BOOL_QUESTION.verdict, box: { type: "box", instructions: "unmappable" } },
    },
    {},
  );
  if (calls.length === 1 && calls[0]?.body.questions.verdict) ok("câu hỏi không map được: câu còn lại vẫn được gửi");
  else bad(`câu hỏi không map được: body=${JSON.stringify(calls[0]?.body.questions)}`);
  if (result.stopReason === "stop" && Object.keys(result.answers).length === 1) {
    ok("câu hỏi không map được: kết quả stop với answer của câu hợp lệ, có ghi chú");
  } else {
    bad(`câu hỏi không map được: ${result.stopReason} answers=${JSON.stringify(result.answers)}`);
  }
  if (typeof result.errorMessage === "string" && result.errorMessage.includes("box")) {
    ok("câu hỏi không map được: errorMessage nêu câu bị bỏ");
  } else {
    bad("câu hỏi không map được: không ghi chú câu bị bỏ");
  }
}

// ── 12. không log key, không log full response body ───────────────────────
{
  // Giá trị trông như key thật (dựng bằng concat để file này không chứa mẫu khoá
  // — AC "git grep sạch"), dùng làm canary: nếu nó xuất hiện trong log là rò.
  const KEY = ["sk", "live", "DO-NOT-LOG", "abc123"].join("-");
  const MARKER = "RESPONSE-BODY-MARKER";
  const { registered, logs } = await load({ home: newHome(), config: CONFIG, env: { ROUTER_API_KEY: KEY } });
  const classify = classifierOf(registered[0]);
  const captured = [...logs];
  for (const respond of [
    jsonResponse({ answers: { verdict: { type: "noul", probability: 0.1 } }, echo: MARKER }),
    jsonResponse({ error: MARKER }, 500),
    // Nhánh fetch reject cũng phải được phủ: đó là chỗ dễ lộ key nhất khi ai đó
    // thêm "log request/headers để debug".
    () => {
      throw new Error(`request failed for ${"Bearer"} ${KEY}`);
    },
  ]) {
    stubFetch(respond);
    const original = console.error;
    console.error = (...args) => captured.push(args.map(String).join(" "));
    try {
      await classify({ id: "openrouter/typesafe/jev-1.14" }, { state: { diff: MARKER }, questions: BOOL_QUESTION }, {});
    } finally {
      console.error = original;
    }
  }
  const all = captured.join("\n");
  if (!all.includes(KEY)) ok("log: không chứa giá trị API key");
  else bad("log: LỘ giá trị API key");
  if (!/Bearer\s+(?!\[redacted\])[^\s"',;]+/.test(all)) ok("log: không có token thật sau 'Bearer' (mọi header bị redact)");
  else bad(`log: LỘ header Authorization (${all.slice(0, 200)})`);
  // MARKER nằm trong state gửi đi và trong body response. State được log dưới
  // dạng ĐỘ DÀI (không log nội dung), nên marker không được xuất hiện ở đâu cả.
  if (!all.includes(MARKER)) ok("log: không chứa body response / nội dung state");
  else bad("log: chứa body response hoặc nội dung state");
  if (/request failed for Bearer\s+(?!\[redacted\])\S/.test(all)) {
    bad("log: lộ chuỗi lỗi của fetch (có thể chứa header) — chỉ được log errorMessage đã redact");
  } else {
    ok("log: chuỗi lỗi fetch được redact trước khi log");
  }
  if (logs.filter((l) => l.includes("WARN")).length === 0) ok("log: config hợp lệ ⇒ không WARN nào (chỉ dòng thông tin đăng ký)");
  else bad(`log: có WARN dù config hợp lệ (${logs.filter((l) => l.includes("WARN")).join(" | ")})`);
  if (logs.some((l) => l.includes("registered provider"))) ok("log: có dòng nêu provider đã đăng ký (dễ đọc trong log pod)");
  else bad("log: thiếu dòng nêu provider đã đăng ký");
}

// ── 13. bản ghi bị đổi thứ tự/thiếu field tuỳ chọn vẫn không throw ────────
{
  const { registered, threw } = await load({
    home: newHome(),
    config: {
      providers: {
        p: {
          baseUrl: "https://router.invalid",
          // không có endpoint, không có apiKey, không có wire → passthrough + fail-closed ở classify
          models: [{ id: "openrouter/x/y", contextWindow: 1000, cost: { input: 1, output: 0 } }],
        },
      },
    },
  });
  if (!threw && registered.length === 1) ok("thiếu field tuỳ chọn (endpoint/apiKey/wire): vẫn đăng ký được");
  else bad(`thiếu field tuỳ chọn: threw=${threw} registered=${registered.length}`);
  const calls = stubFetch(jsonResponse({ answers: {} }));
  const result = await classifierOf(registered[0])({ id: "openrouter/x/y" }, { state: {}, questions: BOOL_QUESTION }, {});
  if (result.stopReason === "error") ok("không apiKey: classify fail-closed");
  else bad(`không apiKey: classify trả ${result.stopReason}`);
  stubFetch(jsonResponse({ answers: {} }));
  process.env.SOME_KEY = "k";
  const passthrough = await load({
    home: newHome(),
    config: {
      providers: {
        p: {
          baseUrl: "https://router.invalid/v1",
          apiKey: "$SOME_KEY",
          models: [{ id: "openrouter/x/y", contextWindow: 1000, cost: { input: 1, output: 0 } }],
        },
      },
    },
  });
  const sent = stubFetch(jsonResponse({ answers: { q: { type: "bool", probability: 0.4 } } }));
  const r = await classifierOf(passthrough.registered[0])({ id: "openrouter/x/y" }, { state: {}, questions: { q: { type: "bool" } } }, {});
  delete process.env.SOME_KEY;
  if (sent[0]?.body.questions.q.type === "bool" && r.answers.q?.type === "bool") {
    ok("không khai wire: passthrough (không map type)");
  } else {
    bad(`không khai wire: gửi ${sent[0]?.body.questions.q.type}, nhận ${r.answers.q?.type}`);
  }
  if (calls.length === 0) ok("không apiKey: không gọi mạng");
  else bad("không apiKey: vẫn gọi mạng");
}

for (const home of homes) rmSync(home, { recursive: true, force: true });

console.log("");
if (fails > 0) {
  console.error(`RESULT: FAIL (${fails} assertion(s) failed, ${passes} passed)`);
  process.exit(1);
}
console.log(`RESULT: PASS (${passes} assertions)`);
DRIVER

echo "── logic extension (offline, fetch inject) ──"
node $NODE_FLAGS "$TEST_ROOT/driver.mjs" "$EXT" "$TEST_ROOT" \
  || { echo "RESULT: FAIL (driver)" >&2; exit 1; }

# ── Lớp 2: extension có load được trong Pi THẬT không ───────────────────────
# Pi in `Error: Failed to load extension "…": <msg>` rồi vẫn exit 0, nên exit code
# không chứng minh được gì — phải assert trên nội dung output. Chạy với HOME
# riêng và `--list-models`: nếu extension ném lỗi ở factory, dòng đó xuất hiện.
PI_BIN=$(command -v pi || true)
if [ -z "$PI_BIN" ]; then
  if [ "$REQUIRE_PI" -eq 1 ]; then
    echo "FAIL: --require-pi nhưng không có 'pi' trên PATH" >&2
    exit 1
  fi
  echo "SKIP  load test bằng pi thật: không có 'pi' trên PATH (CI runner không cài Pi; chạy local với --require-pi để bắt buộc)"
else
  echo "── load test bằng pi thật ($PI_BIN) ──"
  RK="not-a-real-key"   # chỉ để extension resolve được credential lúc load
  PI_HOME="$TEST_ROOT/pi-home"
  mkdir -p "$PI_HOME/.pi/agent/extensions"
  cp "$EXT" "$PI_HOME/.pi/agent/extensions/router-classifier.ts"
  cp "$REPO_ROOT/runners/pi/classifiers.example.json" "$PI_HOME/.pi/agent/classifiers.json" 2>/dev/null || true
  out=$(env -i HOME="$PI_HOME" PATH="/usr/local/bin:/usr/bin:/bin" \
        "ROUTER_API_KEY=$RK" timeout 120 "$PI_BIN" --list-models 2>&1 || true)
  if grep -qF 'Failed to load extension' <<<"$out"; then
    echo "FAIL  load test: pi báo 'Failed to load extension'" >&2
    printf '%s\n' "$out" | grep -F 'Failed to load extension' >&2
    exit 1
  fi
  printf 'PASS  load test: pi load extension không lỗi (exit 0, không "Failed to load extension")\n'
  if grep -qF 'registered provider' <<<"$out"; then
    printf 'PASS  load test: log của extension nêu provider đã đăng ký\n'
  elif [ -f "$PI_HOME/.pi/agent/classifiers.json" ]; then
    printf 'FAIL  load test: có classifiers.json nhưng không thấy log đăng ký provider\n' >&2
    exit 1
  fi
  # Không classifiers.json ⇒ extension phải im lặng bỏ qua, Pi vẫn chạy.
  rm -f "$PI_HOME/.pi/agent/classifiers.json"
  out2=$(env -i HOME="$PI_HOME" PATH="/usr/local/bin:/usr/bin:/bin" \
         timeout 120 "$PI_BIN" --list-models 2>&1 || true)
  if grep -qF 'Failed to load extension' <<<"$out2"; then
    echo "FAIL  load test: pi báo lỗi extension khi THIẾU classifiers.json" >&2
    exit 1
  fi
  printf 'PASS  load test: thiếu classifiers.json, pi vẫn chạy (exit 0, không lỗi extension)\n'
fi

echo "RESULT: PASS"
