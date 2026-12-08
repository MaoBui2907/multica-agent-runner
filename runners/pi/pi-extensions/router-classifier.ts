/**
 * Router classifier provider (HYP-389) — a *thin engine*, not the config.
 *
 * The engine registers System One classifier models (jev, clef-flash, …) behind
 * one HTTP endpoint and sends `classify()` calls to it. Everything that changes
 * when a model is added, removed or repriced lives in `classifiers.json`, which
 * is a ConfigMap (`pi-models` in the StatefulSet, copied into `$HOME/.pi/agent`
 * by `entrypoint.sh`). Adding a model must never require editing this file.
 *
 * Why an extension is required at all: `models.json` cannot express a classifier
 * — the schema has no `type: "classifier"` and no way to attach a `classify()`
 * implementation, so Pi treats such an entry as a chat model. Only
 * `pi.registerProvider(..., { models: [{ type: "classifier", … }], classifiers })`
 * registers a real classifier.
 *
 * Wire facts this file is built around (probed against `router.maobui.com`, and
 * re-checked here by `runners/pi/tests/classifier_extension_test.sh`):
 *
 *  - the model id sent upstream is the exact `id` from the config: the router
 *    picks credentials by prefix, so `openrouter/typesafe/jev-1.14` works while
 *    `typesafe/jev-1.14` answers 400 "No credentials for provider: typesafe";
 *  - System One rejects Pi's `bool` question with 400 invalid_union, so the
 *    config maps question types on the way out (`bool → noul`) and answer types
 *    on the way back (`noul → bool`);
 *  - `classify()` must never throw: Pi documents fail-closed behavior, so every
 *    failure (no credential, fetch reject, non-2xx, bad JSON, timeout) becomes
 *    `stopReason: "error"` with an empty `answers` map, and the caller MUST check
 *    `stopReason` before trusting `answers`.
 *
 * This extension deliberately does none of the following: enable codemode,
 * edit `settings.json`, read or persist credentials, log secrets or full
 * responses, or call any model other than the one requested.
 */

import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const LOG_PREFIX = "[router-classifier]";
const DEFAULT_MAX_STATE_CHARS = 16_000;
const DEFAULT_TIMEOUT_MS = 20_000;
const DEFAULT_ENDPOINT = "/systemone";
/** A provider called `openrouter` makes Pi strip the model id prefix. */
const FORBIDDEN_PROVIDER_NAME = "openrouter";

type Json = Record<string, unknown>;

interface NormalizedModel {
	id: string;
	name: string;
	contextWindow: number;
	cost: { input: number; output: number; cacheRead: number; cacheWrite: number };
	baseUrl?: string;
}

interface Wire {
	questionTypeMap?: Record<string, string>;
	answerTypeMap?: Record<string, string>;
}

interface NormalizedProvider {
	name: string;
	api: string;
	baseUrl: string;
	endpoint: string;
	apiKey?: string;
	wire: Wire;
	models: NormalizedModel[];
}

interface Answer {
	type: string;
	[key: string]: unknown;
}

interface ClassifyResult {
	api?: string;
	provider: string;
	model: string;
	answers: Record<string, Answer>;
	stopReason: "stop" | "error" | "aborted";
	errorMessage?: string;
	timestamp: number;
	usage: {
		input: number;
		output: number;
		totalTokens: number;
		cost: { input: number; output: number; cacheRead: number; cacheWrite: number; total: number };
	};
}

// ── logging: ids, statuses, sizes and usage only ─────────────────────────────

function warn(message: string): void {
	try {
		console.error(`${LOG_PREFIX} WARN: ${message}`);
	} catch {
		/* a logging failure must never take the extension down */
	}
}

function note(message: string): void {
	try {
		console.error(`${LOG_PREFIX} ${message}`);
	} catch {
		/* ignore */
	}
}

function describeError(error: unknown): string {
	if (error instanceof Error && typeof error.message === "string") return error.message;
	if (typeof error === "string") return error;
	return "unknown error";
}

/** Current credential for a provider, or undefined when it cannot be resolved. */
function secretFor(provider: NormalizedProvider): string | undefined {
	try {
		return resolveApiKey(provider.apiKey);
	} catch {
		return undefined;
	}
}

/**
 * Keep diagnostics but never the credential: a fetch rejection, an abort reason or
 * a proxy error can echo the request (including its headers) back at us, and that
 * text ends up in `errorMessage` and in the pod log.
 */
function redact(text: string, secret: string | undefined): string {
	let out = text;
	if (secret && secret.length >= 4) out = out.split(secret).join("[redacted]");
	out = out.replace(/(Bearer\s+)[^\s"',;]+/gi, "$1[redacted]");
	out = out.replace(/(authorization["'\s:=]+)[^\s"',;]+/gi, "$1[redacted]");
	return out;
}

// ── small helpers ───────────────────────────────────────────────────────────

function isJson(value: unknown): value is Json {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

function asNumber(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function nonEmptyString(value: unknown): string | undefined {
	return typeof value === "string" && value.trim() !== "" ? value : undefined;
}

function positiveInt(value: unknown): number | undefined {
	// Numbers from JSON, and decimal strings from the environment.
	const n = typeof value === "string" && value.trim() !== "" ? Number(value) : asNumber(value);
	return n !== undefined && Number.isFinite(n) && n > 0 ? Math.floor(n) : undefined;
}

function zeroUsage(): ClassifyResult["usage"] {
	return {
		input: 0,
		output: 0,
		totalTokens: 0,
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
	};
}

// ── config loading ──────────────────────────────────────────────────────────

function configPath(): string {
	const override = nonEmptyString(process.env.PI_CLASSIFIERS_FILE);
	if (override) return override;
	const home = nonEmptyString(process.env.HOME) ?? homedir();
	return join(home, ".pi", "agent", "classifiers.json");
}

/**
 * Resolve a credential reference. `$NAME` / `${NAME}` read the environment at
 * *call* time (never at load time, never cached in module state); anything else
 * is a literal.
 */
function resolveApiKey(reference: string | undefined): string | undefined {
	const ref = nonEmptyString(reference);
	if (!ref) return undefined;
	if (!ref.startsWith("$") || ref.startsWith("$$")) {
		return ref.startsWith("$$") ? `$${ref.slice(2)}` : ref;
	}
	const name = ref.startsWith("${") && ref.endsWith("}") ? ref.slice(2, -1) : ref.slice(1);
	if (name === "") return undefined;
	const value = process.env[name];
	return nonEmptyString(value);
}

/** Name of the env var a `$NAME` reference points at, for warnings only. */
function envNameOf(reference: string | undefined): string | undefined {
	const ref = nonEmptyString(reference);
	if (!ref || !ref.startsWith("$") || ref.startsWith("$$")) return undefined;
	return ref.startsWith("${") && ref.endsWith("}") ? ref.slice(2, -1) : ref.slice(1);
}

function normalizeCost(raw: unknown): NormalizedModel["cost"] | undefined {
	if (!isJson(raw)) return undefined;
	const input = asNumber(raw.input);
	const output = asNumber(raw.output);
	if (input === undefined || output === undefined) return undefined;
	return {
		input,
		output,
		cacheRead: asNumber(raw.cacheRead) ?? 0,
		cacheWrite: asNumber(raw.cacheWrite) ?? 0,
	};
}

function normalizeModel(name: string, raw: unknown): NormalizedModel | undefined {
	if (!isJson(raw)) {
		warn(`provider "${name}": bỏ qua model không phải object`);
		return undefined;
	}
	const id = nonEmptyString(raw.id);
	if (!id) {
		warn(`provider "${name}": bỏ qua model thiếu "id"`);
		return undefined;
	}
	const contextWindow = positiveInt(raw.contextWindow);
	if (!contextWindow) {
		warn(`provider "${name}": bỏ qua model "${id}" thiếu/không hợp lệ "contextWindow"`);
		return undefined;
	}
	const cost = normalizeCost(raw.cost);
	if (!cost) {
		warn(`provider "${name}": bỏ qua model "${id}" thiếu/không hợp lệ "cost" ({input, output} bắt buộc)`);
		return undefined;
	}
	return {
		id,
		name: nonEmptyString(raw.name) ?? id,
		contextWindow,
		cost,
		baseUrl: nonEmptyString(raw.baseUrl),
	};
}

function normalizeWire(raw: unknown, name: string): Wire {
	if (raw === undefined) return {};
	if (!isJson(raw)) {
		warn(`provider "${name}": "wire" không phải object — coi như không map (passthrough)`);
		return {};
	}
	const questionTypeMap = isJson(raw.questionTypeMap)
		? Object.fromEntries(
				Object.entries(raw.questionTypeMap).flatMap(([k, v]) =>
					typeof v === "string" ? [[k, v] as [string, string]] : [],
				),
			)
		: undefined;
	const answerTypeMap = isJson(raw.answerTypeMap)
		? Object.fromEntries(
				Object.entries(raw.answerTypeMap).flatMap(([k, v]) =>
					typeof v === "string" ? [[k, v] as [string, string]] : [],
				),
			)
		: undefined;
	return { questionTypeMap, answerTypeMap };
}

function normalizeProvider(name: string, raw: unknown): NormalizedProvider | undefined {
	if (name === FORBIDDEN_PROVIDER_NAME) {
		// Pi strips the provider name from the front of a model id, so a provider
		// called `openrouter` would send `typesafe/jev-…` and the router answers
		// 400 "No credentials for provider: typesafe".
		warn(`provider "${name}": tên provider KHÔNG được là "${FORBIDDEN_PROVIDER_NAME}" (Pi cắt prefix model id) — bỏ qua provider`);
		return undefined;
	}
	if (!isJson(raw)) {
		warn(`provider "${name}": bỏ qua (không phải object)`);
		return undefined;
	}
	const baseUrl = nonEmptyString(raw.baseUrl);
	if (!baseUrl) {
		warn(`provider "${name}": bỏ qua (thiếu "baseUrl")`);
		return undefined;
	}
	if (!Array.isArray(raw.models) || raw.models.length === 0) {
		warn(`provider "${name}": bỏ qua (thiếu "models" hoặc rỗng)`);
		return undefined;
	}

	const models: NormalizedModel[] = [];
	for (const rawModel of raw.models) {
		const model = normalizeModel(name, rawModel);
		if (model) models.push(model);
	}
	if (models.length === 0) {
		warn(`provider "${name}": không model nào hợp lệ — bỏ qua provider`);
		return undefined;
	}

	const endpoint = nonEmptyString(raw.endpoint) ?? DEFAULT_ENDPOINT;
	const apiKey = nonEmptyString(raw.apiKey);
	const envName = envNameOf(apiKey);
	if (envName && !nonEmptyString(process.env[envName])) {
		// Not fatal: the variable may be injected later. Say it once, without a value.
		warn(`provider "${name}": env ${envName} đang chưa set — classify() sẽ trả stopReason "error" cho tới khi có`);
	}

	return {
		name,
		api: nonEmptyString(raw.api) ?? `${name}-systemone`,
		baseUrl: baseUrl.replace(/\/+$/, ""),
		endpoint: endpoint.startsWith("/") ? endpoint : `/${endpoint}`,
		apiKey,
		wire: normalizeWire(raw.wire, name),
		models,
	};
}

function loadProviders(): NormalizedProvider[] {
	const path = configPath();
	let text: string;
	try {
		text = readFileSync(path, "utf8");
	} catch {
		warn(`không đọc được ${path} — không đăng ký classifier provider nào (runtime vẫn chạy)`);
		return [];
	}

	let parsed: unknown;
	try {
		parsed = JSON.parse(text);
	} catch (error) {
		// A broken file must never take Pi down: report and register nothing.
		warn(`${path} không phải JSON hợp lệ (${describeError(error)}) — bỏ qua toàn bộ file`);
		return [];
	}
	if (!isJson(parsed) || !isJson(parsed.providers)) {
		warn(`${path} thiếu object "providers" — bỏ qua toàn bộ file`);
		return [];
	}

	const providers: NormalizedProvider[] = [];
	for (const [name, raw] of Object.entries(parsed.providers)) {
		try {
			const provider = normalizeProvider(name, raw);
			if (provider) providers.push(provider);
		} catch (error) {
			warn(`provider "${name}": lỗi khi đọc config (${describeError(error)}) — bỏ qua provider`);
		}
	}
	return providers;
}

// ── wire mapping ────────────────────────────────────────────────────────────

function mapQuestion(
	question: unknown,
	wire: Wire,
): { ok: true; value: Json } | { ok: false; reason: string } {
	if (!isJson(question)) return { ok: false, reason: "question không phải object" };
	const type = nonEmptyString(question.type);
	if (!type) return { ok: false, reason: "question thiếu type" };
	const target = wire.questionTypeMap?.[type] ?? type;
	if (typeof target !== "string" || target === "") {
		return { ok: false, reason: `không map được question type "${type}"` };
	}
	const value: Json = { type: target };
	if (question.instructions !== undefined) value.instructions = question.instructions;
	if (question.criteria !== undefined) value.criteria = question.criteria;
	return { ok: true, value };
}

function clamp01(value: number): number {
	return Math.min(1, Math.max(0, value));
}

function mapAnswer(answer: unknown, wire: Wire): Answer | undefined {
	if (!isJson(answer)) return undefined;
	const type = nonEmptyString(answer.type);
	const target = (type && wire.answerTypeMap?.[type]) ?? type;
	if (!target) return undefined;

	if (target === "bool") {
		// System One answers carry the value in a field named after the answer type
		// (`{"type":"noul","noul":0.93}`), not in `probability`. Reading the echoed
		// type key LAST keeps a real `probability`/`confidence` authoritative, and the
		// `asNumber` guard keeps the branch fail-closed when the value is absent or
		// not a number (AC4).
		const probability =
			asNumber(answer.probability) ??
			asNumber(answer.confidence) ??
			asNumber(type ? answer[type] : undefined);
		if (probability === undefined) return undefined;
		return { type: "bool", probability: clamp01(probability) };
	}
	if (target === "choice") {
		const choice = nonEmptyString(answer.choice);
		if (!choice) return undefined;
		const probabilities = isJson(answer.probabilities) ? answer.probabilities : {};
		return {
			type: "choice",
			choice,
			probabilities,
			confidence: asNumber(answer.confidence) ?? 0,
		};
	}
	if (target === "score") {
		const score = asNumber(answer.score);
		if (score === undefined) return undefined;
		return { type: "score", score, confidence: asNumber(answer.confidence) ?? 0 };
	}
	return undefined;
}

// ── state truncation (a cost control, not advice) ───────────────────────────

interface TruncatedState {
	value: unknown;
	truncated: boolean;
	chars: number;
}

/**
 * Keep the state sent upstream bounded: 300k characters ≈ $0.0063 per call,
 * which costs more than a chat turn. The cut is deterministic — same state, same
 * bytes — and the sent state carries `stateTruncated: true` so the classifier
 * knows it is looking at a prefix rather than at the whole state.
 */
function truncateState(state: unknown, maxChars: number): TruncatedState {
	let serialized: string;
	try {
		const json = JSON.stringify(state ?? {});
		serialized = typeof json === "string" ? json : JSON.stringify({ unserializable: true });
	} catch {
		serialized = JSON.stringify({ unserializable: true });
	}

	if (serialized.length <= maxChars) {
		try {
			return { value: JSON.parse(serialized), truncated: false, chars: serialized.length };
		} catch {
			/* fall through to the truncated form */
		}
	}

	const wrap = (prefix: string) => ({ stateTruncated: true, truncatedJson: prefix });
	let budget = Math.max(0, maxChars - JSON.stringify(wrap("")).length);
	let value = wrap(serialized.slice(0, budget));
	let text = JSON.stringify(value);
	while (text.length > maxChars && budget > 0) {
		budget = Math.max(0, budget - (text.length - maxChars) - 8);
		value = wrap(serialized.slice(0, budget));
		text = JSON.stringify(value);
	}
	return { value, truncated: true, chars: text.length };
}

// ── classify ────────────────────────────────────────────────────────────────

function maxStateChars(): number {
	const configured = positiveInt(process.env.PI_CLASSIFIER_MAX_STATE_CHARS);
	return configured ?? DEFAULT_MAX_STATE_CHARS;
}

function timeoutMs(): number {
	const configured = positiveInt(process.env.PI_CLASSIFIER_TIMEOUT_MS);
	return configured ?? DEFAULT_TIMEOUT_MS;
}

function combineSignals(external: AbortSignal | undefined): AbortSignal | undefined {
	const timeout = typeof AbortSignal !== "undefined" && typeof AbortSignal.timeout === "function"
		? AbortSignal.timeout(timeoutMs())
		: undefined;
	if (!external) return timeout;
	if (!timeout) return external;
	const anyOf = (AbortSignal as unknown as { any?: (signals: AbortSignal[]) => AbortSignal }).any;
	if (typeof anyOf === "function") return anyOf([external, timeout]);
	return external;
}

async function classifyWithProvider(
	provider: NormalizedProvider,
	model: { id?: string; provider?: string },
	context: Json,
	options: Json,
): Promise<ClassifyResult> {
	const modelId = nonEmptyString(model?.id) ?? "unknown";
	const base: Pick<ClassifyResult, "api" | "provider" | "model" | "timestamp"> = {
		api: provider.api,
		provider: provider.name,
		model: modelId,
		timestamp: Date.now(),
	};

	const fail = (message: string): ClassifyResult => {
		const safe = redact(message, secretFor(provider));
		warn(`classify ${provider.name}/${modelId}: ${safe}`);
		return { ...base, answers: {}, stopReason: "error", errorMessage: safe, timestamp: Date.now(), usage: zeroUsage() };
	};

	try {
		const apiKey = resolveApiKey(provider.apiKey);
		if (!apiKey) {
			const envName = envNameOf(provider.apiKey);
			return fail(
				envName
					? `thiếu credential: env ${envName} chưa set`
					: `thiếu credential: provider "${provider.name}" không có apiKey dùng được`,
			);
		}

		const questions = isJson(context?.questions) ? context.questions : {};
		const wireQuestions: Json = {};
		const rejected: string[] = [];
		for (const [id, question] of Object.entries(questions)) {
			const mapped = mapQuestion(question, provider.wire);
			// One unmappable question is that question's problem only: the rest of
			// the request still goes out.
			if (mapped.ok) wireQuestions[id] = mapped.value;
			else rejected.push(`${id} (${mapped.reason})`);
		}
		if (Object.keys(wireQuestions).length === 0) {
			return fail(
				rejected.length > 0
					? `không câu hỏi nào map được: ${rejected.join(", ")}`
					: "không có câu hỏi nào để classify",
			);
		}

		const state = truncateState(context?.state, maxStateChars());
		const url = `${provider.baseUrl}${provider.endpoint}`;
		const payload = { model: modelId, state: state.value, questions: wireQuestions };
		const externalSignal = (context?.signal as AbortSignal | undefined) ?? (options?.signal as AbortSignal | undefined);

		let response: Response;
		try {
			response = await fetch(url, {
				method: "POST",
				headers: { "content-type": "application/json", authorization: `Bearer ${apiKey}` },
				body: JSON.stringify(payload),
				signal: combineSignals(externalSignal),
			});
		} catch (error) {
			return fail(`fetch thất bại: ${describeError(error)}`);
		}

		if (!response.ok) {
			// Status only: response bodies can echo request headers on some gateways.
			return fail(`router trả HTTP ${response.status}`);
		}

		let body: unknown;
		try {
			body = await response.json();
		} catch (error) {
			return fail(`response không phải JSON: ${describeError(error)}`);
		}
		if (!isJson(body) || !isJson(body.answers)) {
			return fail("response thiếu object \"answers\"");
		}

		const answers: Record<string, Answer> = {};
		const unmapped: string[] = [];
		for (const id of Object.keys(wireQuestions)) {
			const answer = mapAnswer((body.answers as Json)[id], provider.wire);
			if (answer) answers[id] = answer;
			else unmapped.push(id);
		}
		if (Object.keys(answers).length === 0) {
			return fail(
				unmapped.length > 0
					? `không map được answer cho: ${unmapped.join(", ")}`
					: "response không có answer nào",
			);
		}

		const usageRaw = isJson(body.usage) ? body.usage : {};
		const inputTokens = asNumber(usageRaw.input_tokens) ?? 0;
		const outputTokens = asNumber(usageRaw.output_tokens) ?? 0;
		const reportedCost = asNumber(usageRaw.cost);
		const catalog = provider.models.find((m) => m.id === modelId)?.cost ?? {
			input: 0,
			output: 0,
			cacheRead: 0,
			cacheWrite: 0,
		};
		const total = reportedCost ?? (inputTokens * catalog.input + outputTokens * catalog.output) / 1_000_000;

		const notes: string[] = [];
		if (rejected.length > 0) notes.push(`bỏ qua question không map được: ${rejected.join(", ")}`);
		if (unmapped.length > 0) notes.push(`không có answer hợp lệ cho: ${unmapped.join(", ")}`);

		note(
			`classify ${provider.name}/${modelId}: HTTP ${response.status} state=${state.chars} chars${
				state.truncated ? " (truncated)" : ""
			} answers=${Object.keys(answers).length} usage=${inputTokens + outputTokens} tokens`,
		);
		if (notes.length > 0) warn(`classify ${provider.name}/${modelId}: ${notes.join("; ")}`);

		return {
			...base,
			answers,
			stopReason: "stop",
			errorMessage: notes.length > 0 ? notes.join("; ") : undefined,
			timestamp: Date.now(),
			usage: {
				input: inputTokens,
				output: outputTokens,
				totalTokens: inputTokens + outputTokens,
				cost: {
					input: (inputTokens * catalog.input) / 1_000_000,
					output: (outputTokens * catalog.output) / 1_000_000,
					cacheRead: 0,
					cacheWrite: 0,
					total,
				},
			},
		};
	} catch (error) {
		// The contract: classify() never throws.
		return fail(`lỗi không mong đợi: ${describeError(error)}`);
	}
}

// ── registration ────────────────────────────────────────────────────────────

function registerProvider(pi: ExtensionAPI, provider: NormalizedProvider): void {
	pi.registerProvider(provider.name, {
		name: provider.name,
		baseUrl: provider.baseUrl,
		...(provider.apiKey ? { apiKey: provider.apiKey } : {}),
		models: provider.models.map((model) => ({
			type: "classifier",
			id: model.id,
			name: model.name,
			api: provider.api,
			...(model.baseUrl ? { baseUrl: model.baseUrl } : {}),
			input: ["text"],
			contextWindow: model.contextWindow,
			cost: model.cost,
		})),
		classifiers: {
			[provider.api]: {
				classify: (model: { id?: string; provider?: string }, context: Json, options: Json) =>
					classifyWithProvider(provider, model, context, options),
			},
		},
	} as never);
	note(
		`registered provider "${provider.name}" api="${provider.api}" models=[${provider.models
			.map((m) => m.id)
			.join(", ")}] → ${provider.baseUrl}${provider.endpoint}`,
	);
}

export default function routerClassifier(pi: ExtensionAPI): void {
	// Nothing may escape this factory: a throwing extension makes Pi print
	// "Failed to load extension" and drop the whole registration.
	try {
		const providers = loadProviders();
		if (providers.length === 0) {
			note("không có classifier provider nào được đăng ký (runtime vẫn chạy)");
			return;
		}
		for (const provider of providers) {
			try {
				registerProvider(pi, provider);
			} catch (error) {
				warn(`đăng ký provider "${provider.name}" thất bại (${describeError(error)}) — bỏ qua provider`);
			}
		}
	} catch (error) {
		warn(`không khởi tạo được extension (${describeError(error)}) — runtime vẫn chạy`);
	}
}
