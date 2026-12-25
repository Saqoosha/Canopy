"use strict";

// Keeps the CLI's own session title out of its peer name (what ListAgents and the
// sidebar chip show). The CLI writes that title inside the session, so it comes back in
// the voice of the user's output style. Measured on CLI 2.1.357.

const crypto = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

// The CLI keeps re-appending both records; in 250 transcripts the last one sat within 34 KB of the end.
const TAIL_BYTES = 256 * 1024;

function resumedId(args) {
  const at = args.findIndex((arg) => arg === "--resume" || String(arg).startsWith("--resume="));
  if (at < 0) return null;
  const id = args[at] === "--resume" ? args[at + 1] : args[at].slice("--resume=".length);
  return /^[0-9a-f-]{36}$/i.test(id ?? "") ? id : null;
}

function readTail(file) {
  const fd = fs.openSync(file, "r");
  try {
    const { size } = fs.fstatSync(fd);
    const buffer = Buffer.alloc(Math.min(size, TAIL_BYTES));
    return buffer.toString("utf8", 0, fs.readSync(fd, buffer, 0, buffer.length, size - buffer.length));
  } finally {
    fs.closeSync(fd);
  }
}

// True when the CLI would take its generated title back as the name. A `custom-title`
// is a name the user chose, which the CLI restores by itself.
function resumesGeneratedTitle(id, configDir) {
  const projects = path.join(configDir, "projects");
  let generated = false;
  for (const dir of fs.readdirSync(projects)) {
    const file = path.join(projects, dir, `${id}.jsonl`);
    if (!fs.existsSync(file)) continue;
    const tail = readTail(file);
    if (tail.includes('"type":"custom-title"')) return false;
    generated ||= tail.includes('"type":"ai-title"');
  }
  return generated;
}

// Shaped like the CLI's derived name, with four hex digits for its two: the CLI does not
// tell apart two sessions given the same name.
function folderName(cwd) {
  const slug = path.basename(cwd).toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");
  return `${slug || "claude"}-${crypto.randomBytes(2).toString("hex")}`;
}

function cliEnv(args, options) {
  const env = { ...(options?.env ?? process.env), CLAUDE_CODE_DISABLE_TERMINAL_TITLE: "1" };
  const id = resumedId(args);
  if (!id || env.CLAUDE_CODE_SESSION_NAME) return env;
  try {
    if (resumesGeneratedTitle(id, env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude"))) {
      env.CLAUDE_CODE_SESSION_NAME = folderName(String(options?.cwd ?? process.cwd()));
    }
  } catch (error) {
    process.stderr.write(`[peer-name] could not read the transcript of ${id}: ${error.message}\n`);
  }
  return env;
}

// extension.js asks for `persist: true`, which makes the generated title the name.
function withoutTitlePersist(chunk) {
  if (typeof chunk !== "string" || !chunk.includes('"generate_session_title"')) return chunk;
  return chunk.split("\n").map((line) => {
    let message;
    try { message = JSON.parse(line); } catch { return line; }
    if (message?.type !== "control_request" || message.request?.subtype !== "generate_session_title") return line;
    message.request.persist = false;
    return JSON.stringify(message);
  }).join("\n");
}

module.exports = { cliEnv, withoutTitlePersist };
