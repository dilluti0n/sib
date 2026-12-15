import {
	assert,
	assistant,
	chain,
	checkout,
	head,
	models,
	modelsSet,
	start,
	turn,
	user,
} from "./harness.mjs";

models.push({ provider: "o", id: "sib-ask-model", api: "oapi" });
start();
user("q");
assistant("a");
await turn();

// pi:model
await checkout(head());
assert.deepEqual(modelsSet, ["m"]);

// sib:model, as sib ask writes it
await checkout(
	chain([
		{ role: "user", content: "q" },
		{ role: "assistant", content: "a", "sib:model": "sib-ask-model" },
	]),
);
assert.deepEqual(modelsSet, ["m", "sib-ask-model"]);

// No model, or one Pi lacks: the current model stays.
await checkout("demo");
await checkout(chain([{ role: "assistant", content: "a", "pi:model": "gone" }]));
assert.deepEqual(modelsSet, ["m", "sib-ask-model"]);
