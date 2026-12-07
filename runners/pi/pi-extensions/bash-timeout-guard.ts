/**
 * Bash timeout guard (HYP-392) — a ceiling on every bash tool call.
 *
 * Why this exists: the bash tool schema in Pi says verbatim
 * `Timeout in seconds (optional, no default timeout)`. A call without `timeout`
 * therefore has no ceiling at all: nothing kills it, no `tool_result` comes back,
 * and the run stays silent until the platform watchdog cancels it (~121
 * minutes). Six runs died exactly that way (HYP-390 `llama-server … | head -8`,
 * HYP-369, CTO HYP-364, QA HYP-178, QA HYP-133, one more Engineer run) — the
 * last message in each was a `tool_use` with no `tool_result`.
 *
 * The reproduction is cheap and is the reason this hook exists:
 *   bash -c 'echo x; sleep 600' | head -8
 * `head` waits for more lines than the producer emits, so the pipe never
 * closes and the call never returns.
 *
 * What this does — and does not do:
 *
 *  - It only fills in the `timeout` *field* of the tool input when the model
 *    did not provide a usable one. A usable value is a finite number > 0; that
 *    is exactly the contract Pi checks (`resolveTimeoutMs` throws on
 *    non-finite / <= 0, so those values are useless and must be replaced).
 *  - It NEVER rewrites the `command` string. Wrapping the string in
 *    `timeout 1200 …` would silently break pipelines, heredocs and `&&` chains
 *    (a wrapper process becomes the pipeline's last element, `$?` no longer
 *    belongs to the command, and a shell function/alias stops resolving).
 *  - It respects a longer explicit timeout: a real build (CUDA, `npm ci`,
 *    `cargo build`) may legitimately run past the default. The default is a
 *    floor against *silence*, not a policy against long work.
 *  - It never throws. Per `docs/extensions.md`, an error in a `tool_call`
 *    handler BLOCKS the tool — turning a bug in this file into a broken bash
 *    tool, which is worse than no ceiling. Every unexpected shape leaves the
 *    input untouched and returns.
 *  - It is independent of `router-classifier.ts`: no import, no shared config,
 *    no shared state. Shipping one without the other must change nothing.
 *
 * The default is 1200 s (20 minutes): wide enough for real long work, ~6x below
 * the ~121 minute watchdog, so an invisible hang becomes a visible
 * `exit_code 124` plus the output collected so far.
 */

import { type ExtensionAPI, isToolCallEventType } from "@earendil-works/pi-coding-agent";

const LOG_PREFIX = "[bash-timeout-guard]";

/** CTO-chosen ceiling (HYP-391 plan): 20 minutes. */
const DEFAULT_TIMEOUT_SECONDS = 1200;

/**
 * Only a usable explicit timeout is left alone. `undefined`, `null`, `0`,
 * negatives, `NaN`, `Infinity` and non-numbers (`"1200"` from a model that
 * quoted it) are all values Pi itself would reject or ignore, so they do not
 * count as "the model asked for a longer timeout".
 */
function isUsableTimeout(value: unknown): boolean {
	return typeof value === "number" && Number.isFinite(value) && value > 0;
}

function note(message: string): void {
	try {
		console.error(`${LOG_PREFIX} ${message}`);
	} catch {
		/* a logging failure must never take the extension down */
	}
}

export default function bashTimeoutGuard(pi: ExtensionAPI): void {
	// Nothing may escape this factory: a throwing extension makes Pi print
	// "Failed to load extension" and drop the whole registration.
	try {
		// One line per process, not one per call: the point is "operators can see
		// it is running", and a line on every bash call would drown the pod log.
		let loggedFirstFill = false;

		pi.on("tool_call", (event) => {
			try {
				if (!isToolCallEventType("bash", event)) return;

				// `event.input` is mutable and the mutation really reaches the tool
				// (docs/extensions.md §tool_call). Any shape other than an object is
				// left exactly as it arrived.
				const input = event.input as unknown;
				if (input === null || typeof input !== "object") return;

				const mutable = input as { timeout?: unknown };
				if (isUsableTimeout(mutable.timeout)) return;

				mutable.timeout = DEFAULT_TIMEOUT_SECONDS;
				if (!loggedFirstFill) {
					loggedFirstFill = true;
					note(`không có timeout tường minh → đặt trần ${DEFAULT_TIMEOUT_SECONDS}s`);
				}
			} catch {
				// Never block the tool: leave the input as-is and continue.
			}
		});
	} catch {
		// Registration failure must not take Pi down either; the platform watchdog
		// remains the last line of defence.
	}
}
