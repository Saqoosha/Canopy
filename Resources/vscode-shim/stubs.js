"use strict";

const types = require("./types.js");
const { writeStdout } = require("./protocol.js");
const { Disposable } = types;

const warnedStubs = new Set();
function warnOnce(apiName) {
  if (warnedStubs.has(apiName)) return;
  warnedStubs.add(apiName);
  process.stderr.write(`[vscode-shim] WARN: Stub called: ${apiName}\n`);
  writeStdout({ type: "log", level: "warn", msg: `Stub called: ${apiName}` });
}

const warnedMissing = new Set();
function reportMissing(apiName) {
  if (warnedMissing.has(apiName)) return;
  warnedMissing.add(apiName);
  const msg = `Unknown vscode API accessed: ${apiName}`;
  process.stderr.write(`[vscode-shim] WARN: ${msg}\n`);
  writeStdout({ type: "log", level: "warn", msg });
}

// A missing member of a namespace (`env.onDidChangeShell`) never reaches the
// top-level proxy, because the namespace object exists. This names it in the
// log. It is only a warning: a feature check on an optional API reads it too.
function guardNamespace(name, obj) {
  if (!obj || (typeof obj !== "object" && typeof obj !== "function")) return obj;
  return new Proxy(obj, {
    get(target, prop, receiver) {
      if (typeof prop === "string" && !Reflect.has(target, prop)) reportMissing(`vscode.${name}.${prop}`);
      return Reflect.get(target, prop, receiver);
    },
  });
}

function assembleVscodeModule({ window, workspace, commands, env }) {
  const knownApis = {
    ...types, // All types, enums, classes
    window,
    workspace,
    commands,
    env,
    languages: {
      getDiagnostics: () => [],
      onDidChangeDiagnostics: () => new Disposable(() => {}),
      // No editor here, so a registered provider is never asked for actions.
      registerCodeActionsProvider: () => new Disposable(() => {}),
    },
    extensions: {
      getExtension: () => undefined,
      all: [],
    },
    version: "1.100.0",
  };

  for (const name of ["window", "workspace", "commands", "env", "languages", "extensions"]) {
    knownApis[name] = guardNamespace(name, knownApis[name]);
  }

  // Proxy detects access to unknown APIs
  return new Proxy(knownApis, {
    get(target, prop) {
      if (prop in target) return target[prop];
      if (typeof prop === "symbol") return undefined;
      const msg = `Unknown vscode API accessed: vscode.${String(prop)}`;
      process.stderr.write(`[vscode-shim] WARN: ${msg}\n`);
      writeStdout({ type: "log", level: "warn", msg });
      return undefined;
    },
  });
}

module.exports = { assembleVscodeModule, warnOnce };
