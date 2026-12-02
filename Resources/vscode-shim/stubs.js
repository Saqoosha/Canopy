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

// A missing member of a namespace (`env.onDidChangeShell`) does not hit the
// top-level proxy: the namespace object is present, and the read is
// `undefined` with no warning. CC 2.1.334 then calls it and activate throws,
// but only after the editor-group wait. Naming the read here puts the
// missing member in the log. It is only a warning: an extension that
// feature-checks an optional API reads it too, and keeps going.
function guardNamespace(name, obj) {
  if (!obj || (typeof obj !== "object" && typeof obj !== "function")) return obj;
  return new Proxy(obj, {
    get(target, prop, receiver) {
      if (typeof prop !== "string") return Reflect.get(target, prop, receiver);
      if (Object.prototype.hasOwnProperty.call(target, prop)) return Reflect.get(target, prop, receiver);
      if (Object.prototype.hasOwnProperty.call(Object.prototype, prop)) {
        return Reflect.get(target, prop, receiver);
      }
      reportMissing(`vscode.${name}.${prop}`);
      return undefined;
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
