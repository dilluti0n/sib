import {
	assert,
	assistant,
	chain,
	checkout,
	head,
	models,
	session,
	sessionManager,
	sib,
	start,
	toolResult,
	turn,
	user,
} from "./harness.mjs";
import { transformMessages } from "./node_modules/@earendil-works/pi-ai/dist/api/transform-messages.js";

const traces = (tip) =>
	sib("rev-jsonl", tip)
		.split("\n")
		.map((line) => JSON.parse(line));
const messages = () => sessionManager().buildSessionContext().messages;

// Pi knows these two; google/gemini is unknown.
models.push(
	{ provider: "openai", id: "gpt", api: "openai-responses" },
	{ provider: "anthropic", id: "claude", api: "anthropic-messages" },
);
const openai = { provider: "openai", model: "gpt", api: "openai-responses" };
const anthropic = { provider: "anthropic", model: "claude", api: "anthropic-messages" };
const google = { provider: "google", model: "gemini", api: "google-generative-ai" };

start();

// Tool calls, results and reasoning of several providers.
const item = {
	type: "reasoning",
	id: "rs_1",
	summary: [{ type: "summary_text", text: "plan" }],
	content: [],
	encrypted_content: "ENC",
};
user("q1");
assistant(
	[
		{ type: "thinking", thinking: "plan", thinkingSignature: JSON.stringify(item) },
		{ type: "text", text: "let me look" },
		{
			type: "toolCall",
			id: "call_a|fc_1",
			name: "bash",
			arguments: { command: "ls -a", n: [1, { x: "y" }] },
		},
		{ type: "toolCall", id: "call_b|fc_2", name: "read", arguments: { path: "f" } },
	],
	{ ...openai, stopReason: "toolUse" },
);
toolResult("call_a|fc_1", "bash", "out");
toolResult("call_b|fc_2", "read", "nope", true);
assistant("done", openai);
user("q2");
assistant(
	[
		{ type: "thinking", thinking: "hmm", thinkingSignature: "SIG" },
		{
			type: "thinking",
			thinking: "[Reasoning redacted]",
			thinkingSignature: "DATA",
			redacted: true,
		},
		{ type: "toolCall", id: "call_c", name: "bash", arguments: { command: "pwd" } },
	],
	{ ...anthropic, stopReason: "toolUse" },
);
user("q3");
assistant(
	[
		{ type: "thinking", thinking: "g", thinkingSignature: "GSIG" },
		{ type: "text", text: "a3" },
	],
	google,
);
await turn();
const tip = head();

// Keep Anthropic replay data separate from OpenAI encrypted reasoning.
const reasoning = traces(tip).filter((t) => t.type === "reasoning");
assert.deepEqual(reasoning, [
	{ type: "reasoning", summary: "plan", encrypted_content: "ENC", "pi:model": "gpt" },
	{ type: "reasoning", summary: "hmm", "anthropic:signature": "SIG", "pi:model": "claude" },
	{ type: "reasoning", "anthropic:data": "DATA", "pi:model": "claude" },
	{ type: "reasoning", summary: "g", "pi:thinkingSignature": "GSIG", "pi:model": "gemini" },
]);
const call = traces(tip).find((t) => t.type === "function_call");
assert.deepEqual(Object.keys(call).sort(), ["call_id", "content", "name", "pi:model", "type"]);
// Pi's call_x|fc_y keeps only the call_id, on both ends of the pair.
assert.deepEqual(
	traces(tip)
		.filter((t) => t.call_id?.startsWith("call_a"))
		.map((t) => t.call_id),
	["call_a", "call_a"],
);

// Checkout rebuilds the Pi messages.
await checkout(tip);
const loaded = messages();
assert.deepEqual(
	loaded.map((m) => m.role),
	[
		"user",
		"assistant",
		"toolResult",
		"toolResult",
		"assistant",
		"user",
		"assistant",
		"user",
		"assistant",
	],
);
assert.deepEqual(
	loaded[1].content.map((c) => c.type),
	["thinking", "text", "toolCall", "toolCall"],
);
assert.equal(loaded[1].stopReason, "toolUse");
assert.deepEqual(loaded[1].content[2].arguments, { command: "ls -a", n: [1, { x: "y" }] });
assert.deepEqual(JSON.parse(loaded[1].content[0].thinkingSignature), {
	type: "reasoning",
	summary: [{ type: "summary_text", text: "plan" }],
	content: [],
	encrypted_content: "ENC",
});
assert.equal(loaded[3].toolName, "read");
assert.equal(loaded[3].isError, true);
assert.equal(loaded[6].content[0].thinkingSignature, "SIG");
assert.deepEqual(loaded[6].content[1], {
	type: "thinking",
	thinking: "[Reasoning redacted]",
	thinkingSignature: "DATA",
	redacted: true,
});
assert.equal(loaded[6].content.length, 3);
assert.equal(loaded[8].content[0].thinkingSignature, "GSIG");

// Round trip: serialized again from the root, the loaded branch gives the same commits.
session().anchors.clear();
await turn();
assert.equal(head(), tip);

// Another model sees normalized call IDs and an answer for the dangling call.
const out = transformMessages(
	loaded,
	{ provider: "z", api: "anthropic-messages", id: "z", input: ["text"] },
	(id) => id.replace(/[^a-zA-Z0-9_-]/g, "_"),
);
assert.equal(out[2].toolCallId, "call_a");
assert(out.some((m) => m.role === "toolResult" && m.content[0].text === "No result provided"));

// Provider and model come back when Pi knows the model.
// Provider and api come from the model id; a model Pi lacks keeps its name.
assert.deepEqual(
	[loaded[4].api, loaded[4].provider, loaded[4].model],
	["openai-responses", "openai", "gpt"],
);
assert.deepEqual([loaded[8].api, loaded[8].provider, loaded[8].model], ["sib", "sib", "gemini"]);
start();
user("q");
assistant("a");
await turn();
await checkout(head());
const a = messages()[1];
assert.deepEqual([a.api, a.provider, a.model], ["xapi", "x", "m"]);

// A chain without pi: fields stays foreign.
await checkout("demo");
assert.deepEqual(
	messages()
		.filter((m) => m.role === "assistant")
		.map((m) => m.provider),
	["sib", "sib"],
);

// Legacy Pi signatures and new sib ask blocks both survive checkout.
await checkout(
	chain([
		{ type: "reasoning", "pi:model": "claude", summary: "old", encrypted_content: "OLD" },
		{ type: "reasoning", "sib:model": "claude", summary: "", "anthropic:signature": "SIG" },
		{ type: "reasoning", "sib:model": "claude", "anthropic:data": "DATA" },
	]),
);
assert.deepEqual(
	messages().flatMap((m) => m.content.map((c) => c.thinkingSignature)),
	["OLD", "SIG", "DATA"],
);

// Roles Pi knows go in as is; anything else becomes assistant text.
await checkout(
	chain([
		{ role: "system", content: "be brief" },
		{ role: "developer", content: "dev" },
		{ type: "function_call_output", call_id: "lost", content: "orphan" },
		{ role: "user", content: "q" },
		{ role: "assistant", content: "a" },
	]),
);
assert.deepEqual(
	messages().map((m) => [m.role, typeof m.content === "string" ? m.content : m.content[0].text]),
	[
		["system", "be brief"],
		["assistant", "dev"],
		["assistant", "orphan"],
		["user", "q"],
		["assistant", "a"],
	],
);
