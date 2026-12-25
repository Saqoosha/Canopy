"use strict";

const { test } = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { EventEmitter } = require("node:events");
const { trackCliSpawn } = require("../Resources/vscode-shim/cli-control.js");

const ID = "8e78d026-c287-4210-996b-218bbb3b0469";
const AI = '{"type":"ai-title","aiTitle":"すごい！"}\n';
const CUSTOM = '{"type":"custom-title","customTitle":"api-work"}\n';

// Spawns through the tracked `spawn` and returns what the real one was given.
function spawnCli(t, { transcript, args = [`--resume=${ID}`], env = {}, cwd = "/x/tAIny Pilot_日本.x", command = ["--input-format", "stream-json"] } = {}) {
  const config = fs.mkdtempSync(path.join(os.tmpdir(), "peer-name-"));
  t.after(() => fs.rmSync(config, { recursive: true }));
  fs.mkdirSync(path.join(config, "projects", "-x"), { recursive: true });
  if (transcript) fs.writeFileSync(path.join(config, "projects", "-x", `${ID}.jsonl`), transcript);
  const child = new EventEmitter();
  Object.assign(child, { exitCode: null, signalCode: null, stdout: new EventEmitter() });
  child.stdin = { lines: [], write(line, callback) { this.lines.push(line); callback?.(); return true; } };
  let seen;
  const spawner = { spawn: (_command, _args, options) => { seen = options; return child; } };
  trackCliSpawn(spawner);
  const options = { cwd, env: { CLAUDE_CONFIG_DIR: config, ...env } };
  spawner.spawn("claude", [...command, ...args], options);
  return { options, seen, child };
}

test("a CLI spawn turns the CLI's own title off, without touching the caller's env", (t) => {
  const { options, seen } = spawnCli(t, { args: [] });
  assert.strictEqual(seen.env.CLAUDE_CODE_DISABLE_TERMINAL_TITLE, "1");
  assert.strictEqual(seen.env.CLAUDE_CODE_SESSION_NAME, undefined);
  assert.strictEqual(seen.cwd, options.cwd);
  assert.strictEqual(options.env.CLAUDE_CODE_DISABLE_TERMINAL_TITLE, undefined);
});

test("another process is spawned with its options as given", (t) => {
  const { options, seen } = spawnCli(t, { command: ["status"], args: [] });
  assert.strictEqual(seen, options);
});

test("a resume that would bring a generated title back gets a folder name", (t) => {
  assert.match(spawnCli(t, { transcript: AI }).seen.env.CLAUDE_CODE_SESSION_NAME, /^tainy-pilot-x-[0-9a-f]{4}$/);
  assert.match(spawnCli(t, { transcript: AI, args: ["--resume", ID], cwd: "/x/日本" }).seen.env.CLAUDE_CODE_SESSION_NAME, /^claude-[0-9a-f]{4}$/);
});

test("both records are found anywhere in a long transcript", (t) => {
  const filler = '{"type":"user"}\n'.repeat(600000); // over one 8 MB read
  assert.match(spawnCli(t, { transcript: AI + filler }).seen.env.CLAUDE_CODE_SESSION_NAME, /^tainy-pilot-x-/);
  assert.match(spawnCli(t, { transcript: filler + AI }).seen.env.CLAUDE_CODE_SESSION_NAME, /^tainy-pilot-x-/);
  assert.strictEqual(spawnCli(t, { transcript: CUSTOM + filler + AI }).seen.env.CLAUDE_CODE_SESSION_NAME, undefined);
});

test("a record split across two reads is found", (t) => {
  const transcript = "x".repeat(8 * 1024 * 1024 - 10) + AI;
  assert.match(spawnCli(t, { transcript }).seen.env.CLAUDE_CODE_SESSION_NAME, /^tainy-pilot-x-/);
});

test("a name the user chose is left to the CLI", (t) => {
  assert.strictEqual(spawnCli(t, { transcript: CUSTOM + AI }).seen.env.CLAUDE_CODE_SESSION_NAME, undefined);
  assert.strictEqual(spawnCli(t, { transcript: AI, env: { CLAUDE_CODE_SESSION_NAME: "mine" } }).seen.env.CLAUDE_CODE_SESSION_NAME, "mine");
});

test("a resume with no generated title, or no transcript, gets no name", (t) => {
  assert.strictEqual(spawnCli(t, { transcript: '{"type":"user"}\n' }).seen.env.CLAUDE_CODE_SESSION_NAME, undefined);
  assert.strictEqual(spawnCli(t).seen.env.CLAUDE_CODE_SESSION_NAME, undefined);
});

test("an unreadable projects folder does not stop the spawn", (t) => {
  const { seen } = spawnCli(t, { env: { CLAUDE_CONFIG_DIR: "/nonexistent" } });
  assert.strictEqual(seen.env.CLAUDE_CODE_DISABLE_TERMINAL_TITLE, "1");
});

test("generate_session_title is sent with persist false, and its callback kept", (t) => {
  const { child } = spawnCli(t, { args: [] });
  let called = false;
  const request = { subtype: "generate_session_title", description: "d", persist: true };
  child.stdin.write(JSON.stringify({ type: "control_request", request_id: "r", request }) + "\n", () => { called = true; });
  assert.ok(called);
  assert.ok(child.stdin.lines[0].endsWith("\n"));
  assert.deepStrictEqual(JSON.parse(child.stdin.lines[0]),
    { type: "control_request", request_id: "r", request: { ...request, persist: false } });
});

test("any other line passes through byte for byte", (t) => {
  const { child } = spawnCli(t, { args: [] });
  const line = '{"type":"user", "message":{"content":"\\"generate_session_title\\" persist"}}\n';
  child.stdin.write(line);
  assert.strictEqual(child.stdin.lines[0], line);
});
