"use strict";

const { Disposable } = require("./types.js");
const { writeStdout } = require("./protocol.js");

// ---------------------------------------------------------------------------
// Commands — registerCommand / executeCommand / setContext
// ---------------------------------------------------------------------------
function createCommands() {
  const handlers = new Map(); // command id → handler function
  const contextValues = new Map(); // context key → value (for setContext)

  function registerCommand(id, handler) {
    handlers.set(id, handler);
    return new Disposable(() => handlers.delete(id));
  }

  async function executeCommand(id, ...args) {
    if (id === "setContext") {
      contextValues.set(args[0], args[1]);
      return;
    }
    // The new-look offer saves `claudeCode.newLook` and then asks VS Code to
    // reload the window; a panel that failed to load asks for the same command.
    // The host restarts the session, which is what re-runs WindowLook. A
    // registered handler would not: nothing in the shim reloads the extension.
    if (id === "workbench.action.reloadWindow") {
      writeStdout({ type: "reload_window" });
      return;
    }
    const handler = handlers.get(id);
    if (handler) return handler(...args);
    // Unknown commands silently ignored (many are VSCode-internal)
  }

  function getContext(key) {
    return contextValues.get(key);
  }

  return { registerCommand, executeCommand, getContext };
}

module.exports = { createCommands };
