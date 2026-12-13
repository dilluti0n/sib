import { SessionManager } from "@earendil-works/pi-coding-agent";
import { assert, assistant, checkout, demo, head, quit, sessionManager, session, sib, start, turn, user, writes } from "./harness.mjs";

start();

// Each entry maps to its own commit.
const q1 = user("q1");
assistant("a1");
await turn();
const h1 = head();
assert.equal(session().anchors.get(q1), sib("rev-parse", h1 + "^"));
user("q2");
assistant("a2");
await turn();
const h2 = head();
assert.equal(sib("rev-parse", h2 + "~2"), h1);

// Branching in Pi continues from the entry it branches at.
sessionManager().branch(q1);
assistant("alt");
await turn();
assert.equal(sib("rev-parse", head() + "^"), session().anchors.get(q1));
assert(session().tips.has(h2) && session().tips.has(head()) && !session().tips.has(h1));

// A failed run is not committed; Pi resends its prompt on a new branch.
const before = head(), fork = sessionManager().getLeafId(), n = writes.length;
user("q3");
assistant([], { stopReason: "error" });
await turn();
assert.equal(writes.length, n);
sessionManager().branch(fork);
user("q3");
assistant("a3");
await turn();
assert.equal(sib("rev-parse", head() + "~2"), before);

// Checkout commits nothing, keeps the tips and anchors every loaded entry.
const tips = new Set(session().tips);
await checkout("demo");
assert.equal(head(), demo);
for (const tip of tips) assert(session().tips.has(tip));
const m = writes.length;
await turn();
assert.equal(writes.length, m);

// Branching inside a loaded chain continues from its original commit.
const second = sessionManager().getBranch().filter(e => e.type === "message")[1].id;
sessionManager().branch(second);
user("fork");
assistant("f");
await turn();
assert.equal(sib("rev-parse", head() + "~2"), sib("rev-parse", "demo~2"));

// Leaving the Pi session drops its anchors but not the tips.
const tip = head();
await quit();
assert.equal(session().anchors.size, 0);
assert(session().tips.has(tip));

// Loading a chain drops the tips it passes through.
start();
user("x1");
assistant("y1");
await turn();
const mid = head();
user("x2");
assistant("y2");
await turn();
const end = head();
await checkout(mid);
assert(session().tips.has(mid) && session().tips.has(end));
await checkout(end);
assert(!session().tips.has(mid) && session().tips.has(end));

// So does committing, even from the root of a Pi session Sib has no anchors for.
const file = sessionManager().getSessionFile();
await quit();
start(SessionManager.open(file));
user("x3");
await turn();
assert(!session().tips.has(end));
assert.equal(sib("rev-parse", head() + "^"), end);
