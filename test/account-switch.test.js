"use strict";

const { test } = require("node:test");
const assert = require("node:assert");
const { EventEmitter } = require("node:events");
const { approveSession } = require("../Resources/vscode-shim/account-switch.js");
const { trackCliSpawn } = require("../Resources/vscode-shim/cli-control.js");

const SWITCHED = "3acdfbd9-c651-4be1-bd39-16a0324f21a7";
const OTHER = "8e78d026-c287-4210-996b-218bbb3b0469";

// What the CLI spawned with `args` gets for the override.
function override(...args) {
  let env;
  const spawner = {
    spawn(_command, _args, options) {
      env = options.env;
      return Object.assign(new EventEmitter(), { stdout: new EventEmitter(), stdin: null });
    },
  };
  trackCliSpawn(spawner);
  spawner.spawn("claude", ["--input-format", "stream-json", ...args], { env: { CLAUDE_CONFIG_DIR: "/nonexistent" } });
  return env.CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG;
}

test("only the CLI resuming an approved session skips the account check", () => {
  assert.strictEqual(override(`--resume=${SWITCHED}`), undefined);
  approveSession(SWITCHED);
  assert.strictEqual(override(`--resume=${SWITCHED}`), "1");
  assert.strictEqual(override("--resume", SWITCHED), "1");
});

test("another session opened in the same shim keeps the check", () => {
  approveSession(SWITCHED);
  assert.strictEqual(override(`--resume=${OTHER}`), undefined);
});

test("a new conversation keeps the check", () => {
  approveSession(SWITCHED);
  assert.strictEqual(override(), undefined);
});
