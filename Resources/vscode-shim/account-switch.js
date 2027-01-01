"use strict";

// Sessions the user moved to the login this shim runs on. Why: `SwitchedAccountSessions`.
// Decided per CLI spawn: one shim can open several sessions, and only these skip the check.

const { resumedId } = require("./peer-name.js");

const approved = new Set((process.env.CANOPY_SWITCHED_SESSIONS ?? "").split(",").filter(Boolean));

function approveSession(sessionId) {
  if (sessionId) approved.add(sessionId);
}

function withAccountOverride(args, env) {
  const id = resumedId(args);
  if (!approved.has(id)) return env;
  process.stderr.write(`[account-switch] resuming ${id} with the account check off\n`);
  return { ...env, CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG: "1" };
}

module.exports = { approveSession, withAccountOverride };
