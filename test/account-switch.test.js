"use strict";

const { test } = require("node:test");
const assert = require("node:assert");
const { EventEmitter } = require("node:events");

const SWITCHED = "3acdfbd9-c651-4be1-bd39-16a0324f21a7";
const OTHER = "8e78d026-c287-4210-996b-218bbb3b0469";
const KEY = "CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG";

// The modules read the list at load, as in a new shim.
function shim(t, sessions) {
  process.env.CANOPY_SWITCHED_SESSIONS = sessions;
  t.after(() => { delete process.env.CANOPY_SWITCHED_SESSIONS; });
  for (const name of ["account-switch.js", "cli-control.js"]) {
    delete require.cache[require.resolve(`../Resources/vscode-shim/${name}`)];
  }
  const { approveSession } = require("../Resources/vscode-shim/account-switch.js");
  const { trackCliSpawn } = require("../Resources/vscode-shim/cli-control.js");
  let env;
  const spawner = {
    spawn(_command, _args, options) {
      env = options.env;
      return Object.assign(new EventEmitter(), { stdout: new EventEmitter(), stdin: null });
    },
  };
  trackCliSpawn(spawner);
  const override = (...args) => {
    spawner.spawn("claude", ["--input-format", "stream-json", ...args], { env: { CLAUDE_CONFIG_DIR: "/nonexistent" } });
    return env[KEY];
  };
  return { approveSession, override };
}

test("the CLI resuming a switched session skips the account check", (t) => {
  const { override } = shim(t, `${OTHER},${SWITCHED}`);
  assert.strictEqual(override(`--resume=${SWITCHED}`), "1");
  assert.strictEqual(override("--resume", SWITCHED), "1");
});

test("another session opened in the same shim keeps the check", (t) => {
  const { override } = shim(t, SWITCHED);
  assert.strictEqual(override(`--resume=${SWITCHED}`), "1");
  assert.strictEqual(override(`--resume=${OTHER}`), undefined);
});

test("a new conversation keeps the check", (t) => {
  assert.strictEqual(shim(t, SWITCHED).override(), undefined);
  assert.strictEqual(shim(t, "").override(), undefined);
});

test("a copy approved while the shim runs skips the check", (t) => {
  const { approveSession, override } = shim(t, "");
  assert.strictEqual(override(`--resume=${OTHER}`), undefined);
  approveSession(OTHER);
  assert.strictEqual(override(`--resume=${OTHER}`), "1");
});
