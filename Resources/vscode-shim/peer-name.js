"use strict";

// Keeps the CLI's own session title out of its peer name (what ListAgents and the
// sidebar chip show). The CLI writes that title inside the session, so it comes back in
// the voice of the user's output style. Measured on CLI 2.1.357.

const crypto = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const CHUNK_BYTES = 8 * 1024 * 1024;
const CHOSEN = '"type":"custom-title"';
const GENERATED = '"type":"ai-title"';

function resumedId(args) {
  const at = args.findIndex((arg) => arg === "--resume" || String(arg).startsWith("--resume="));
  if (at < 0) return null;
  const id = args[at] === "--resume" ? args[at + 1] : args[at].slice("--resume=".length);
  return /^[0-9a-f-]{36}$/i.test(id ?? "") ? id : null;
}

// Which of `needles` the file holds. The whole file is read: a record can sit megabytes
// from the end. Quotes inside a message are escaped, so only a real record matches.
function findRecords(file, needles) {
  const found = new Set();
  const overlap = Math.max(...needles.map((needle) => needle.length)) - 1;
  const buffer = Buffer.allocUnsafe(CHUNK_BYTES);
  const fd = fs.openSync(file, "r");
  try {
    let kept = 0;
    let read;
    while ((read = fs.readSync(fd, buffer, kept, buffer.length - kept, null)) > 0) {
      const view = buffer.subarray(0, kept + read);
      for (const needle of needles) if (view.includes(needle)) found.add(needle);
      kept = Math.min(overlap, view.length);
      buffer.copy(buffer, 0, view.length - kept, view.length);
    }
  } finally {
    fs.closeSync(fd);
  }
  return found;
}

// True when the CLI would take its generated title back as the name. A `custom-title`
// is a name the user chose, which the CLI restores by itself.
function resumesGeneratedTitle(id, configDir) {
  const projects = path.join(configDir, "projects");
  let generated = false;
  for (const dir of fs.readdirSync(projects)) {
    const file = path.join(projects, dir, `${id}.jsonl`);
    if (!fs.existsSync(file)) continue;
    const found = findRecords(file, [CHOSEN, GENERATED]);
    if (found.has(CHOSEN)) return false;
    generated ||= found.has(GENERATED);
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

module.exports = { cliEnv, resumedId, withoutTitlePersist };
