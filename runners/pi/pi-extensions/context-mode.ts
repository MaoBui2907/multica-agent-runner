/**
 * context-mode (HYP-439) — keep large tool output OUT of the context window.
 *
 * Why this exists: every byte a tool returns is paid for again on every later
 * turn of the run (input tokens). A single `bash` call that prints 200 KB of
 * build log costs that 200 KB for the rest of the session. This extension
 * writes such output to a local SQLite FTS5 database and hands the model a
 * short summary plus a handle, so the bytes can be pulled back on demand.
 *
 * Decisions already made (do not reopen — see HYP-437 / HYP-439):
 *  - Default ON. The only switch is `CONTEXT_MODE_ENABLED` at pod level
 *    (`/run/secrets/env/runner.env` or the manifest `env:` block) + pod restart.
 *    There is deliberately NO agent-level toggle.
 *  - Nothing is vendored from `mksglu/context-mode` (ELv2, bus factor 1, 7 MB
 *    prebuilt bundle). Only the idea is reused; all code here is ours.
 *  - No MCP server, no spawned process. Everything is in-process.
 *  - NO tool call is ever denied, and `read` results are NEVER rewritten. The
 *    commands whose output must stay byte-exact for the review gate (`multica`,
 *    `git diff`, `git show`) are excluded by regex on the bash command text.
 *  - Fail-soft: any infrastructure error prints exactly ONE WARN line and then
 *    disables the extension for the rest of the session. It never breaks a run
 *    and never retries.
 *
 * Security: no network, no telemetry. The database holds raw tool output, so it
 * lives outside the workdir, is created `0600` inside a `0700` directory, has a
 * TTL plus a size cap, and output content is NEVER written to the log.
 */

import { createHash, randomBytes } from "node:crypto";
import { chmodSync, mkdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { Type } from "typebox";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const LOG_PREFIX = "[context-mode]";

/** Chosen by the user on HYP-437: externalize above 16 KiB. */
const DEFAULT_MIN_BYTES = 16384;
/** Commands whose output must stay byte-identical (review gate evidence). */
const DEFAULT_EXCLUDE_COMMANDS = "multica|git diff|git show";
/** Outside the workdir on purpose: nothing here may end up in a git checkout. */
const DEFAULT_DATA_DIR = "/home/agent/.context-mode";
/** Proposed by the Engineer (HYP-439 §2): rows older than this are pruned. */
const DEFAULT_TTL_HOURS = 24;
/**
 * Proposed by the Engineer (HYP-439 §2): hard cap on the DB file. Enforced
 * after EVERY insert (D1/HYP-439): an entry that alone exceeds the cap is not
 * stored at all, so the file can never grow past it.
 */
const DEFAULT_MAX_DB_MB = 256;
/** Proposed by the Engineer: a single fetch may not re-flood the context. */
const DEFAULT_MAX_FETCH_BYTES = 1048576;

const HEAD_LINES = 40;
const TAIL_LINES = 20;
/** Bound the FTS indexing work for pathological outputs (fetch stays exact). */
const MAX_INDEX_LINES = 20000;

/**
 * Only these tools are ever externalized. `read` is deliberately absent: the
 * agent's own file reads must come back exactly as the tool produced them
 * (AC4), and `AGENTS.md` tells agents to use `read`.
 */
const EXTERNALIZED_TOOLS = new Set(["bash", "grep"]);

type SqliteStatement = {
	run: (...args: unknown[]) => { changes: number | bigint };
	get: (...args: unknown[]) => unknown;
	all: (...args: unknown[]) => unknown[];
};

type SqliteDb = {
	exec: (sql: string) => void;
	prepare: (sql: string) => SqliteStatement;
	close: () => void;
};

function readEnv(name: string): string | undefined {
	try {
		const value = process.env[name];
		return typeof value === "string" ? value : undefined;
	} catch {
		return undefined;
	}
}

/** Default ON; only an explicit `false` / `0` / `off` (any case) turns it off. */
function parseEnabled(raw: string | undefined): boolean {
	if (raw === undefined) return true;
	const value = raw.trim().toLowerCase();
	return !(value === "false" || value === "0" || value === "off");
}

function parsePositiveInt(raw: string | undefined, fallback: number): number {
	if (raw === undefined || raw.trim() === "") return fallback;
	const value = Number(raw.trim());
	if (!Number.isFinite(value) || !Number.isInteger(value) || value <= 0) return fallback;
	return value;
}

/**
 * Text of a tool result, or `null` when it cannot be handled safely.
 * Anything that is not a pure list of text blocks (images, unknown shapes) is
 * left completely untouched — this extension never guesses.
 */
function extractText(content: unknown): string | null {
	if (typeof content === "string") return content;
	if (!Array.isArray(content)) return null;
	const parts: string[] = [];
	for (const block of content) {
		if (block === null || typeof block !== "object") return null;
		const candidate = block as { type?: unknown; text?: unknown };
		if (candidate.type !== "text" || typeof candidate.text !== "string") return null;
		parts.push(candidate.text);
	}
	return parts.join("\n");
}

function sha256Hex(buffer: Buffer): string {
	return createHash("sha256").update(buffer).digest("hex");
}

/** FTS5 phrase query that can never be a syntax error: quotes are doubled. */
function ftsPhrase(query: string): string {
	return `"${query.replace(/"/g, '""')}"`;
}

export default function contextMode(pi: ExtensionAPI): void {
	// A throwing factory makes Pi print "Failed to load extension" and drop every
	// registration, so nothing may escape this function.
	try {
		const enabled = parseEnabled(readEnv("CONTEXT_MODE_ENABLED"));
		if (!enabled) {
			// Nothing is registered: no handler, no tool, no DB file (AC1).
			console.error(`${LOG_PREFIX} context_mode = disabled (CONTEXT_MODE_ENABLED=false)`);
			return;
		}

		const minBytes = parsePositiveInt(readEnv("CONTEXT_MODE_MIN_BYTES"), DEFAULT_MIN_BYTES);
		const ttlHours = parsePositiveInt(readEnv("CONTEXT_MODE_TTL_HOURS"), DEFAULT_TTL_HOURS);
		const maxDbMb = parsePositiveInt(readEnv("CONTEXT_MODE_MAX_DB_MB"), DEFAULT_MAX_DB_MB);
		const maxFetchBytes = parsePositiveInt(readEnv("CONTEXT_MODE_MAX_FETCH_BYTES"), DEFAULT_MAX_FETCH_BYTES);
		const dataDir = (readEnv("CONTEXT_MODE_DATA_DIR") ?? "").trim() || DEFAULT_DATA_DIR;
		const excludeSource = (readEnv("CONTEXT_MODE_EXCLUDE_COMMANDS") ?? "").trim() || DEFAULT_EXCLUDE_COMMANDS;

		let excludeRegex: RegExp;
		try {
			// Case-insensitive ON PURPOSE: the real invocation in `AGENTS.md` is
			// `"$MULTICA_CLI_PATH" …`, which a case-sensitive `multica` would miss —
			// and missing it means externalizing exactly the output the review gate
			// needs byte-exact (AC3).
			excludeRegex = new RegExp(excludeSource, "i");
		} catch (error) {
			// A broken exclude regex could silently externalize `multica …` output,
			// which the review gate needs byte-exact. Fail closed: disable.
			console.error(
				`${LOG_PREFIX} WARN: CONTEXT_MODE_EXCLUDE_COMMANDS không phải regex hợp lệ (${String(
					(error as Error)?.message ?? error,
				).slice(0, 120)}) — tắt context-mode cho toàn bộ session`,
			);
			return;
		}

		console.error(
			`${LOG_PREFIX} context_mode = enabled min_bytes=${minBytes} exclude=${excludeSource} data_dir=${dataDir} ` +
				`ttl_hours=${ttlHours} max_db_mb=${maxDbMb} max_fetch_bytes=${maxFetchBytes}`,
		);

		const stats = { externalized: 0, bytesIn: 0, bytesOut: 0, skipped: 0 };
		let db: SqliteDb | null = null;
		let dbPath = "";
		let disabled = false;
		let warned = false;
		let capWarned = false;

		/**
		 * One entry that cannot fit under `CONTEXT_MODE_MAX_DB_MB` is NOT stored:
		 * the tool result is handed back untouched (no handle is invented for data
		 * that is not there) and the reason is logged once per session.
		 */
		const noteCapSkip = (byteLen: number): void => {
			stats.skipped += 1;
			if (!capWarned) {
				capWarned = true;
				console.error(
					`${LOG_PREFIX} WARN: output ${byteLen} byte không vừa dưới CONTEXT_MODE_MAX_DB_MB=${maxDbMb} — ` +
						"không externalize, giữ nguyên kết quả tool",
				);
			}
		};

		/** One WARN line per session, then stay off. Never throws, never retries. */
		const failSoft = (reason: unknown): void => {
			disabled = true;
			if (!warned) {
				warned = true;
				const message = String((reason as Error)?.message ?? reason).slice(0, 200);
				console.error(`${LOG_PREFIX} WARN: ${message} — tắt context-mode cho phần còn lại của session`);
			}
			try {
				db?.close();
			} catch {
				/* closing a broken handle must not throw either */
			}
			db = null;
		};

		const openDb = async (): Promise<SqliteDb | null> => {
			if (db) return db;
			// Dynamic import: if `node:sqlite` is missing the extension must degrade
			// to "disabled", not to "failed to load".
			const sqlite = (await import("node:sqlite")) as { DatabaseSync: new (path: string) => SqliteDb };
			mkdirSync(dataDir, { recursive: true, mode: 0o700 });
			try {
				chmodSync(dataDir, 0o700);
			} catch {
				/* the dir may be owned by another uid; the file mode below still holds */
			}
			dbPath = join(dataDir, "context-mode.sqlite");
			const handle = new sqlite.DatabaseSync(dbPath);
			// The DB holds raw tool output: owner-only, and no WAL side files.
			chmodSync(dbPath, 0o600);
			handle.exec("PRAGMA journal_mode=DELETE");
			handle.exec(
				"CREATE TABLE IF NOT EXISTS blobs (" +
					"handle TEXT PRIMARY KEY, tool TEXT NOT NULL, created_at INTEGER NOT NULL, " +
					"byte_len INTEGER NOT NULL, line_count INTEGER NOT NULL, sha256 TEXT NOT NULL, raw BLOB NOT NULL)",
			);
			handle.exec("CREATE VIRTUAL TABLE IF NOT EXISTS lines_fts USING fts5(handle UNINDEXED, line_no UNINDEXED, body)");
			db = handle;
			prune(handle, dbPath);
			return handle;
		};

		/**
		 * TTL + size cap. Called at first open AND after every insert — a cap that
		 * is only checked once, before the first write, is not a cap at all
		 * (D1/HYP-439: the store grew monotonically for the rest of the session).
		 *
		 * `keep` is the handle that was just written: it is never chosen as an
		 * eviction victim by ordering (rows written in the same millisecond made
		 * `ORDER BY created_at` evict the newest entry), and it is removed only as
		 * the last resort, when it alone still exceeds the cap. Returns `false`
		 * when `keep` had to go, so the caller can leave the tool result alone
		 * instead of handing out a handle that no longer resolves.
		 */
		const prune = (handle: SqliteDb, path: string, keep?: string): boolean => {
			const cutoff = Date.now() - ttlHours * 3600_000;
			handle.exec("BEGIN");
			handle.prepare("DELETE FROM lines_fts WHERE handle IN (SELECT handle FROM blobs WHERE created_at < ?)").run(cutoff);
			handle.prepare("DELETE FROM blobs WHERE created_at < ?").run(cutoff);
			handle.exec("COMMIT");

			const capBytes = maxDbMb * 1024 * 1024;
			let size = statSync(path).size;
			if (size <= capBytes) return true;

			const oldest = keep
				? handle.prepare("SELECT handle FROM blobs WHERE handle != ? ORDER BY created_at ASC, rowid ASC LIMIT 200")
				: handle.prepare("SELECT handle FROM blobs ORDER BY created_at ASC, rowid ASC LIMIT 200");
			for (let round = 0; round < 50 && size > capBytes; round++) {
				const rows = (keep ? oldest.all(keep) : oldest.all()) as Array<{ handle?: unknown }>;
				if (rows.length === 0) break;
				handle.exec("BEGIN");
				for (const row of rows) {
					const handle_ = String(row.handle ?? "");
					if (!handle_) continue;
					handle.prepare("DELETE FROM lines_fts WHERE handle = ?").run(handle_);
					handle.prepare("DELETE FROM blobs WHERE handle = ?").run(handle_);
				}
				handle.exec("COMMIT");
				handle.exec("VACUUM");
				size = statSync(path).size;
			}
			if (size <= capBytes) return true;
			if (!keep) return true;

			// Nothing but `keep` is left and the file is still over the cap: keeping
			// it would break the cap, so it goes too and the caller must not
			// externalize this result.
			handle.exec("BEGIN");
			handle.prepare("DELETE FROM lines_fts WHERE handle = ?").run(keep);
			handle.prepare("DELETE FROM blobs WHERE handle = ?").run(keep);
			handle.exec("COMMIT");
			handle.exec("VACUUM");
			return false;
		};

		pi.on("tool_result", async (event: unknown) => {
			if (disabled) return;
			try {
				const result = event as { toolName?: unknown; input?: unknown; content?: unknown };
				const toolName = typeof result?.toolName === "string" ? result.toolName : "";
				if (!EXTERNALIZED_TOOLS.has(toolName)) return;

				if (toolName === "bash") {
					const input = result.input as { command?: unknown } | null | undefined;
					const command = typeof input?.command === "string" ? input.command : "";
					if (excludeRegex.test(command)) return; // byte-exact output (AC3)
				}

				const text = extractText(result.content);
				if (text === null) return;

				const raw = Buffer.from(text, "utf8");
				if (raw.byteLength <= minBytes) return;
				// A string that does not survive a UTF-8 round trip must never be
				// externalized: the fetch could not hand back the same bytes.
				if (raw.toString("utf8") !== text) return;

				const handle = await openDb();
				if (!handle) return;

				const lines = text.split("\n");
				const id = `ctx-${Date.now().toString(36)}-${randomBytes(6).toString("hex")}`;
				const digest = sha256Hex(raw);

				// An entry bigger than the whole budget can never be stored without
				// breaking the cap (D1/HYP-439) — skip it instead of writing first
				// and apologising later.
				if (raw.byteLength > maxDbMb * 1024 * 1024) {
					noteCapSkip(raw.byteLength);
					return;
				}

				handle.exec("BEGIN");
				handle
					.prepare("INSERT INTO blobs(handle, tool, created_at, byte_len, line_count, sha256, raw) VALUES (?,?,?,?,?,?,?)")
					.run(id, toolName, Date.now(), raw.byteLength, lines.length, digest, raw);
				const insertLine = handle.prepare("INSERT INTO lines_fts(handle, line_no, body) VALUES (?,?,?)");
				let indexed = 0;
				for (let index = 0; index < lines.length && indexed < MAX_INDEX_LINES; index++) {
					const line = lines[index];
					if (line.trim() === "") continue;
					insertLine.run(id, index + 1, line);
					indexed++;
				}
				handle.exec("COMMIT");

				// Re-check the cap after EVERY write, keeping the entry just written:
				// this is the step whose absence made the documented cap a lie.
				if (!prune(handle, dbPath, id)) {
					noteCapSkip(raw.byteLength);
					return;
				}

				const head = lines.slice(0, HEAD_LINES);
				const tail = lines.length > HEAD_LINES + TAIL_LINES ? lines.slice(lines.length - TAIL_LINES) : lines.slice(HEAD_LINES);
				const summary = [
					`[context-mode] Output lớn của tool \`${toolName}\` đã được externalize (bản raw nằm ngoài context).`,
					`handle: ${id}`,
					`lines: ${lines.length} | bytes: ${raw.byteLength} | sha256: ${digest.slice(0, 16)}… | fts_lines: ${indexed}`,
					`--- ${head.length} dòng đầu ---`,
					head.join("\n"),
					`--- ${tail.length} dòng cuối ---`,
					tail.join("\n"),
					"Tra cứu lại bản raw (byte-identical, dùng khi cần bằng chứng chính xác):",
					`  ctx_fetch({ handle: "${id}", startLine: 1, endLine: ${lines.length} })`,
					`  ctx_search({ handle: "${id}", query: "từ khoá" })`,
					"Không ra verdict trên bản tóm tắt này: đọc raw qua ctx_fetch trước.",
				].join("\n");

				stats.externalized += 1;
				stats.bytesIn += raw.byteLength;
				stats.bytesOut += Buffer.byteLength(summary, "utf8");

				return { content: [{ type: "text", text: summary }] };
			} catch (error) {
				failSoft(error);
				return;
			}
		});

		// No `tool_call` handler at all: nothing can ever be blocked (AC5).

		pi.registerTool({
			name: "ctx_search",
			label: "context-mode search",
			description:
				"Tìm trong output đã được context-mode externalize (SQLite FTS5). Trả về snippet + số dòng của các dòng khớp. " +
				"Chỉ dùng với handle mà bản tóm tắt [context-mode] đưa ra.",
			parameters: Type.Object({
				handle: Type.String({ description: "handle lấy từ bản tóm tắt [context-mode]" }),
				query: Type.String({ description: "cụm từ cần tìm (FTS5, không phải regex)" }),
				limit: Type.Optional(Type.Number({ description: "số dòng tối đa trả về (mặc định 20)" })),
			}),
			async execute(_toolCallId: string, params: { handle: string; query: string; limit?: number }) {
				if (disabled) {
					return {
						content: [{ type: "text", text: "LỖI: context-mode đã tắt trong session này — không tra cứu được." }],
						isError: true,
					};
				}
				const handle = String(params?.handle ?? "").trim();
				const query = String(params?.query ?? "").trim();
				if (!handle || !query) {
					return { content: [{ type: "text", text: "LỖI: ctx_search cần cả `handle` và `query` khác rỗng." }], isError: true };
				}
				const limit = Number.isInteger(params?.limit) && (params?.limit as number) > 0 ? Math.min(params.limit as number, 200) : 20;
				try {
					const database = await openDb();
					if (!database) {
						return { content: [{ type: "text", text: "LỖI: không mở được DB context-mode." }], isError: true };
					}
					const statement = database.prepare(
						"SELECT line_no, snippet(lines_fts, 2, '[', ']', '…', 12) AS sn FROM lines_fts " +
							"WHERE lines_fts MATCH ? AND handle = ? ORDER BY line_no LIMIT ?",
					);
					let rows = statement.all(ftsPhrase(query), handle, limit) as Array<{ line_no?: unknown; sn?: unknown }>;
					if (rows.length === 0) {
						const tokens = query.split(/\s+/).filter((token) => token.length > 0);
						if (tokens.length > 1) {
							rows = statement.all(tokens.map(ftsPhrase).join(" OR "), handle, limit) as Array<{
								line_no?: unknown;
								sn?: unknown;
							}>;
						}
					}
					if (rows.length === 0) {
						return {
							content: [{ type: "text", text: `Không có dòng nào khớp '${query}' trong handle ${handle}.` }],
							details: { handle, query, matches: 0 },
						};
					}
					const body = rows.map((row) => `L${String(row.line_no)}: ${String(row.sn)}`).join("\n");
					return {
						content: [{ type: "text", text: `handle ${handle} — ${rows.length} dòng khớp '${query}':\n${body}` }],
						details: { handle, query, matches: rows.length },
					};
				} catch (error) {
					// A broken query / missing FTS5 is infrastructure: warn once, disable.
					failSoft(error);
					return { content: [{ type: "text", text: "LỖI: ctx_search gặp lỗi nội bộ — context-mode đã tắt." }], isError: true };
				}
			},
		});

		pi.registerTool({
			name: "ctx_fetch",
			label: "context-mode fetch",
			description:
				"Lấy lại bản raw (đúng byte) của output đã được context-mode externalize, theo khoảng dòng 1-based inclusive. " +
				"Không truyền startLine/endLine thì lấy toàn bộ.",
			parameters: Type.Object({
				handle: Type.String({ description: "handle lấy từ bản tóm tắt [context-mode]" }),
				startLine: Type.Optional(Type.Number({ description: "dòng bắt đầu (1-based, inclusive)" })),
				endLine: Type.Optional(Type.Number({ description: "dòng kết thúc (1-based, inclusive)" })),
			}),
			async execute(_toolCallId: string, params: { handle: string; startLine?: number; endLine?: number }) {
				if (disabled) {
					return {
						content: [{ type: "text", text: "LỖI: context-mode đã tắt trong session này — không lấy lại được raw." }],
						isError: true,
					};
				}
				const handle = String(params?.handle ?? "").trim();
				if (!handle) {
					return { content: [{ type: "text", text: "LỖI: ctx_fetch cần `handle` khác rỗng." }], isError: true };
				}
				try {
					const database = await openDb();
					if (!database) {
						return { content: [{ type: "text", text: "LỖI: không mở được DB context-mode." }], isError: true };
					}
					const row = database
						.prepare("SELECT line_count, byte_len, sha256, raw FROM blobs WHERE handle = ?")
						.get(handle) as { line_count?: unknown; byte_len?: unknown; sha256?: unknown; raw?: unknown } | undefined;
					if (!row) {
						return {
							content: [{ type: "text", text: `LỖI: không có handle '${handle}' (chưa từng externalize, hoặc đã hết TTL).` }],
							isError: true,
						};
					}
					const lineCount = Number(row.line_count);
					// node:sqlite hands a BLOB back as a Uint8Array, and
					// `Uint8Array#toString()` is NOT a UTF-8 decode — it would join the
					// byte values with commas. Always go through Buffer.
					const stored = Buffer.from(row.raw as Uint8Array);
					if (sha256Hex(stored) !== String(row.sha256)) {
						return { content: [{ type: "text", text: `LỖI: bản raw của '${handle}' không còn khớp sha256 — từ chối trả dữ liệu.` }], isError: true };
					}
					const startLine = params?.startLine === undefined ? 1 : Number(params.startLine);
					const endLine = params?.endLine === undefined ? lineCount : Number(params.endLine);
					const validRange =
						Number.isInteger(startLine) &&
						Number.isInteger(endLine) &&
						startLine >= 1 &&
						endLine >= startLine &&
						endLine <= lineCount;
					if (!validRange) {
						return {
							content: [
								{
									type: "text",
									text:
										`LỖI: khoảng dòng không hợp lệ (startLine=${String(params?.startLine)}, endLine=${String(params?.endLine)}). ` +
										`Handle '${handle}' có ${lineCount} dòng; cần 1 ≤ startLine ≤ endLine ≤ ${lineCount}.`,
								},
							],
							isError: true,
						};
					}

					const text = stored.toString("utf8");
					const isFull = startLine === 1 && endLine === lineCount;
					const slice = isFull ? text : text.split("\n").slice(startLine - 1, endLine).join("\n");
					const sliceBytes = Buffer.byteLength(slice, "utf8");
					if (sliceBytes > maxFetchBytes) {
						return {
							content: [
								{
									type: "text",
									text:
										`LỖI: khoảng dòng ${startLine}–${endLine} nặng ${sliceBytes} byte > trần ${maxFetchBytes} byte. ` +
										"Hãy thu hẹp khoảng dòng (hoặc dùng ctx_search) — không cắt ngầm để giữ đúng byte.",
								},
							],
							isError: true,
						};
					}
					return {
						content: [{ type: "text", text: slice }],
						details: { handle, startLine, endLine, lineCount, bytes: sliceBytes, sha256: String(row.sha256), full: isFull },
					};
				} catch (error) {
					failSoft(error);
					return { content: [{ type: "text", text: "LỖI: ctx_fetch gặp lỗi nội bộ — context-mode đã tắt." }], isError: true };
				}
			},
		});

		pi.on("session_shutdown", () => {
			try {
				console.error(
					`${LOG_PREFIX} context_mode stats = externalized=${stats.externalized} bytes_in=${stats.bytesIn} bytes_out=${stats.bytesOut} skipped=${stats.skipped}`,
				);
			} catch {
				/* a logging failure must never take the session down */
			}
			try {
				db?.close();
			} catch {
				/* ignore */
			}
			db = null;
		});

		// Optional self-test (AC8 evidence inside the real pi-bolt binary):
		// CONTEXT_MODE_SELFTEST=1 proves node:sqlite + FTS5 work in this runtime.
		if (readEnv("CONTEXT_MODE_SELFTEST") === "1") {
			void (async () => {
				try {
					const handle = await openDb();
					if (!handle) return;
					const probe = `selftest-${randomBytes(4).toString("hex")}`;
					handle.prepare("INSERT INTO lines_fts(handle, line_no, body) VALUES (?,?,?)").run(probe, 1, "selftest alpha");
					const found = handle.prepare("SELECT count(*) AS c FROM lines_fts WHERE lines_fts MATCH ? AND handle = ?").get(
						ftsPhrase("selftest alpha"),
						probe,
					) as { c?: unknown };
					handle.prepare("DELETE FROM lines_fts WHERE handle = ?").run(probe);
					console.error(`${LOG_PREFIX} context_mode selftest = ok (node:sqlite + fts5 rows=${String(found?.c)})`);
				} catch (error) {
					console.error(`${LOG_PREFIX} context_mode selftest = FAILED (${String((error as Error)?.message ?? error).slice(0, 160)})`);
				}
			})();
		}
	} catch {
		// Registration failure must not take Pi down: the run continues exactly as
		// it did before this extension existed.
	}
}
