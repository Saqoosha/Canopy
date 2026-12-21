"use strict";

const { test } = require("node:test");
const assert = require("node:assert");
const { Readable } = require("node:stream");

const { trackCliSpawn } = require("../Resources/vscode-shim/cli-control.js");
const { restoreReadImages } = require("../Resources/vscode-shim/read-images.js");
const { createWindow } = require("../Resources/vscode-shim/window.js");
const protocol = require("../Resources/vscode-shim/protocol.js");

const image = (data) => ({ type: "image", source: { type: "base64", media_type: "image/png", data } });
const text = (t) => ({ type: "text", text: t });
const result = (id, content, extra = {}) => ({
  type: "user", parent_tool_use_id: null, ...extra,
  message: { role: "user", content: [{ type: "tool_result", tool_use_id: id, content }] },
});
const toPage = (frame) => ({ type: "from-extension", message: { type: "io_message", channelId: "c", message: frame } });
const held = (message) => message.message.message.message.content[0].content;

/** A CLI whose stdout is a real stream, spawned the way the extension does it. */
function spawnCli() {
  const child = { stdout: new Readable({ read() {} }), stdin: { write() {} }, exitCode: null, signalCode: null };
  const spawner = { spawn: () => child };
  trackCliSpawn(spawner);
  return spawner.spawn("claude", ["--input-format", "stream-json"], {});
}
const emit = (cli, frame) => cli.stdout.push(JSON.stringify(frame) + "\n");

test("a stripped Read result gets its images back, after its text", () => {
  emit(spawnCli(), result("a", [text("note"), image("1"), image("2")]));
  assert.deepStrictEqual(held(restoreReadImages(toPage(result("a", [text("note")])))), [text("note"), image("1"), image("2")]);
});

test("a line split across chunks, inside a character, is read whole", () => {
  const cli = spawnCli();
  const line = Buffer.from(JSON.stringify(result("split", [text("画像"), image("x")])) + "\n");
  const cut = line.indexOf(Buffer.from("画")) + 1;
  cli.stdout.push(line.subarray(0, cut));
  cli.stdout.push(line.subarray(cut));
  assert.deepStrictEqual(held(restoreReadImages(toPage(result("split", [])))), [image("x")]);
});

test("a result that kept its image is untouched, and its copy is let go", () => {
  emit(spawnCli(), result("b", [image("1")]));
  const whole = toPage(result("b", [image("1")]));
  assert.strictEqual(restoreReadImages(whole), whole);
  const later = toPage(result("b", []));
  assert.strictEqual(restoreReadImages(later), later);
});

test("a subagent's image and an unknown result change nothing", () => {
  const cli = spawnCli();
  emit(cli, result("sub", [image("1")], { parent_tool_use_id: "toolu_1" }));
  emit(cli, result("keep", [image("1")]));
  for (const frame of [toPage(result("sub", [])), toPage(result("other", [])), { type: "response" }]) {
    assert.strictEqual(restoreReadImages(frame), frame);
  }
});

test("the stream still delivers every byte, and does not start before it is read", async () => {
  const cli = spawnCli();
  emit(cli, result("c", [image("1")]));
  assert.strictEqual(cli.stdout.readableFlowing, null);
  cli.stdout.push(null);
  let got = "";
  for await (const chunk of cli.stdout) got += chunk;
  assert.strictEqual(got, JSON.stringify(result("c", [image("1")])) + "\n");
});

test("the page's webview sends the restored frame", () => {
  emit(spawnCli(), result("wired", [image("1")]));
  const window = createWindow();
  let webview = null;
  window.registerWebviewViewProvider("claude.chat", { resolveWebviewView(view) { webview = view.webview; } });
  window._activateFirstProvider();
  const lines = [];
  protocol._setWriter((data) => lines.push(data));
  try { webview.postMessage(toPage(result("wired", []))); } finally { protocol._setWriter((data) => process.stdout.write(data)); }
  const sent = lines.map((l) => JSON.parse(l)).find((m) => m.type === "webview_message");
  assert.deepStrictEqual(held(sent.message), [image("1")]);
});
