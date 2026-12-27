"use strict";
// Runs the script `type_message` puts into a pane's page (Sources/Canopy/PanePrompt.swift)
// against a stand-in for the page's React tree.
const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");

const source = fs.readFileSync(path.join(__dirname, "../Sources/Canopy/PanePrompt.swift"), "utf8");
const body = source.match(/static let body = """\n([\s\S]*?)\n    """/)[1];
const AsyncFunction = (async () => {}).constructor;
const run = (composer) => new AsyncFunction("text", "document", body)("hi", { querySelector: () => composer });

/** A composer whose session sits `depth` fibers up. */
function composerWith(session, depth = 5) {
  let fiber = { memoizedProps: { session }, return: null };
  for (let i = 0; i < depth; i++) fiber = { memoizedProps: i % 2 ? null : { other: null, text: "x" }, return: fiber };
  return { __reactFiber$abc: fiber };
}

test("hands the text to the page's session, as typed by a person", async () => {
  const calls = [];
  const session = { heldPrompts: {}, send: async (...args) => calls.push(args) };
  assert.strictEqual(await run(composerWith(session)), "sent");
  assert.deepStrictEqual(calls, [["hi", [], false, { kind: "human" }, { canEdit: true, cancelParkedDialogs: false, expandMentions: false }]]);
});

test("says so when the page's send fails", async () => {
  const session = { heldPrompts: {}, send: async () => { throw new Error("no connection"); } };
  assert.strictEqual(await run(composerWith(session)), "send failed: Error: no connection");
});

test("cannot tell when the send is still going", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const answer = run(composerWith({ heldPrompts: {}, send: () => new Promise(() => {}) }));
  t.mock.timers.tick(8000);
  assert.strictEqual(await answer, "pending");
});

test("something else with a send is not the session", async () => {
  assert.strictEqual(await run(composerWith({ send: async () => {} })), "no session");
});

test("says so without a composer, and without React's key on it", async () => {
  assert.strictEqual(await run(null), "no composer");
  assert.strictEqual(await run({}), "no session");
});
