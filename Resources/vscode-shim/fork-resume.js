"use strict";

// A session moved to another login resumes as a copy. CLI 2.1.340+ refuses to
// resume a transcript on a login other than the one it began with ("this
// session can't continue on your current sign-in") and names `--fork-session`
// as the way to continue on the current one. Why the id arrives here:
// `OpenSession.forkResumeOnAccountSwitch`.

// True when `args` resumes `sessionId`, as `--resume=<id>` (what the extension
// writes) or `--resume <id>`.
function resumes(args, sessionId) {
  return args.some((arg, i) =>
    arg === `--resume=${sessionId}` || (arg === "--resume" && args[i + 1] === sessionId));
}

// `args` with `--fork-session` added when it is the CLI spawn resuming `sessionId`; otherwise `args` itself.
function withForkSession(args, sessionId) {
  if (!Array.isArray(args) || !sessionId) return args;
  // Only the CLI spawn carries `--input-format`; git, ripgrep and MCP do not.
  if (!args.includes("--input-format") || !resumes(args, sessionId)) return args;
  if (args.includes("--fork-session")) return args;
  return [...args, "--fork-session"];
}

function install(child_process, sessionId, log) {
  const origSpawn = child_process.spawn;
  child_process.spawn = function (command, args, options) {
    const forked = withForkSession(args, sessionId);
    if (forked === args) return origSpawn.apply(this, arguments);
    log(`[fork-resume] resuming ${sessionId} as a copy: it began on another login\n`);
    return origSpawn.call(this, command, forked, options);
  };
}

module.exports = { withForkSession, install };
