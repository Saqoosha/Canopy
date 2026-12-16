"use strict";

const { test } = require("node:test");
const assert = require("node:assert");

const { withForkSession, install } = require("../Resources/vscode-shim/fork-resume.js");

const ID = "3acdfbd9-c651-4be1-bd39-16a0324f21a7";
const CLI = ["--output-format", "stream-json", "--input-format", "stream-json"];

test("adds --fork-session to the CLI spawn resuming the id, in the extension's --resume= form", () => {
  assert.deepStrictEqual(withForkSession([...CLI, `--resume=${ID}`], ID), [...CLI, `--resume=${ID}`, "--fork-session"]);
});

test("adds --fork-session for the two-argument --resume form", () => {
  assert.deepStrictEqual(withForkSession([...CLI, "--resume", ID], ID), [...CLI, "--resume", ID, "--fork-session"]);
});

test("leaves a spawn resuming another id alone", () => {
  const args = [...CLI, "--resume=00000000-0000-0000-0000-000000000000"];
  assert.strictEqual(withForkSession(args, ID), args);
});

test("leaves a spawn that is not the CLI alone", () => {
  const args = ["log", `--resume=${ID}`];
  assert.strictEqual(withForkSession(args, ID), args);
});

test("does not add the flag twice", () => {
  const args = [...CLI, `--resume=${ID}`, "--fork-session"];
  assert.strictEqual(withForkSession(args, ID), args);
});

test("install rewrites only the matching spawn", () => {
  const calls = [];
  const cp = { spawn: (command, args, options) => calls.push({ command, args, options }) };
  const logged = [];
  install(cp, ID, (line) => logged.push(line));
  cp.spawn("claude", [...CLI, `--resume=${ID}`], { cwd: "/a" });
  cp.spawn("git", ["status"], { cwd: "/b" });
  assert.deepStrictEqual(calls[0].args, [...CLI, `--resume=${ID}`, "--fork-session"]);
  assert.deepStrictEqual(calls[0].options, { cwd: "/a" });
  assert.deepStrictEqual(calls[1].args, ["status"]);
  assert.strictEqual(logged.length, 1);
});
