#!/usr/bin/env node
"use strict";

// CRITICAL: Redirect console BEFORE anything else
console.log = (...args) => process.stderr.write("[ext:log] " + args.map(String).join(" ") + "\n");
console.warn = (...args) => process.stderr.write("[ext:warn] " + args.map(String).join(" ") + "\n");
console.error = (...args) => process.stderr.write("[ext:error] " + args.map(String).join(" ") + "\n");

const Module = require("node:module");
const path = require("node:path");
const fs = require("node:fs");

// Must run before extension.js loads — see keychain-login-guard.js.
require("./keychain-login-guard.js").install(require("node:child_process"), (line) =>
  process.stderr.write(line + "\n"),
);

// SSH remote: the workspace folder lives on the remote machine and is absent
// locally. CC extension 2.1.112 calls fs.realpathSync(workspaceFolder) without
// try/catch during webview view setup, crashing the shim with ENOENT. Patch
// the sync forms to return the input path unresolved on ENOENT so the
// extension can proceed; other fs operations against the remote path are
// already expected to fail gracefully (documented SSH limitations).
if (process.env.CANOPY_SSH_HOST) {
  process.stderr.write(
    `[vscode-shim] SSH remote mode (host=${process.env.CANOPY_SSH_HOST}); installing fs/spawn patches\n`,
  );

  const origRealpathSync = fs.realpathSync;
  function patchedRealpathSync(p, options) {
    try {
      return origRealpathSync.call(fs, p, options);
    } catch (err) {
      if (err && err.code === "ENOENT") return typeof p === "string" ? p : String(p);
      throw err;
    }
  }
  if (typeof origRealpathSync.native === "function") {
    const origNative = origRealpathSync.native;
    patchedRealpathSync.native = function (p, options) {
      try {
        return origNative.call(fs, p, options);
      } catch (err) {
        if (err && err.code === "ENOENT") return typeof p === "string" ? p : String(p);
        throw err;
      }
    };
  }
  fs.realpathSync = patchedRealpathSync;

  // CC extension 2.1.112 passes the workspace folder as cwd when spawning the
  // CLI wrapper. In SSH mode the folder only exists remotely, so spawn
  // ENOENTs — the extension misreports this as "native binary not found".
  // The wrapper ignores cwd (uses CANOPY_SSH_CWD env var), so redirect cwd
  // to HOME for the wrapper spawn. Other spawns (git, ripgrep, MCP) must NOT
  // be rewritten: they would run in HOME and return wrong results (e.g.
  // @-mention would list HOME files instead of failing cleanly, which is the
  // documented SSH limitation).
  const child_process = require("node:child_process");
  const origSpawn = child_process.spawn;
  const homeDir = process.env.HOME || require("node:os").homedir();
  const wrapperPath = process.env.CANOPY_SSH_WRAPPER_PATH || "";
  function cwdExistsLocally(p) {
    try { return fs.existsSync(p); } catch { return false; }
  }
  function isSshWrapper(command) {
    // Exact-path match against the wrapper Swift bundled and passed via env.
    // Avoids false positives on user-configured custom wrappers that happen
    // to share the basename, and false negatives if the path layout changes.
    return typeof command === "string" && wrapperPath !== "" && command === wrapperPath;
  }
  function rewriteCwd(options) {
    if (!options || typeof options.cwd !== "string") return options;
    if (cwdExistsLocally(options.cwd)) return options;
    return { ...options, cwd: homeDir };
  }
  child_process.spawn = function (command, argsOrOptions, options) {
    if (!isSshWrapper(command)) return origSpawn.apply(this, arguments);
    if (Array.isArray(argsOrOptions)) {
      return origSpawn.call(this, command, argsOrOptions, rewriteCwd(options));
    }
    // spawn(command, options) overload — argsOrOptions is actually options.
    if (argsOrOptions && typeof argsOrOptions === "object") {
      return origSpawn.call(this, command, rewriteCwd(argsOrOptions));
    }
    // spawn(command) — no args/options at all.
    return origSpawn.call(this, command);
  };
}

// Worktree sessions start the CLI in the main checkout; why: `ShimProcess.worktreeEntry`.
// Only the CLI spawn carries `--input-format`; git, ripgrep and MCP keep the workspace cwd.
if (process.env.CANOPY_CLI_CWD) {
  const cliCwd = process.env.CANOPY_CLI_CWD;
  process.stderr.write(`[vscode-shim] CLI starts in ${cliCwd} (worktree session)\n`);
  const child_process = require("node:child_process");
  const origSpawn = child_process.spawn;
  child_process.spawn = function (command, args, options) {
    if (Array.isArray(args) && args.includes("--input-format") && options && typeof options === "object") {
      return origSpawn.call(this, command, args, { ...options, cwd: cliCwd });
    }
    return origSpawn.apply(this, arguments);
  };
}

if (process.env.CANOPY_FORK_RESUME) {
  require("./fork-resume.js").install(require("node:child_process"), process.env.CANOPY_FORK_RESUME,
    (line) => process.stderr.write(line));
}

const { writeStdout, startStdinReader } = require("./protocol.js");
const { trackCliSpawn, sendSetCwd } = require("./cli-control.js");

// Before the extension loads, so its CLI spawn is the one kept.
trackCliSpawn(require("node:child_process"));

const { createExtensionContext } = require("./context.js");
const { createCommands } = require("./commands.js");
const { createWorkspace, loadJson } = require("./workspace.js");
const { createWindow } = require("./window.js");
const { describeActivationError } = require("./activation-error.js");
const { createEnv, isTelemetryEnabledFromConfiguration } = require("./env.js");
const { assembleVscodeModule } = require("./stubs.js");

// How long `ready` waits for an async `resolveWebviewView` to settle.
const PROVIDER_RESOLVE_WAIT_MS = 5000;

// ---------------------------------------------------------------------------
// Arg parsing
// ---------------------------------------------------------------------------
function parseArgs(argv) {
  const args = {};
  for (let i = 2; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--extension-path" && argv[i + 1]) {
      args.extensionPath = argv[++i];
    } else if (arg === "--cwd" && argv[i + 1]) {
      args.cwd = argv[++i];
    } else if (arg === "--resume" && argv[i + 1]) {
      args.resume = argv[++i];
    } else if (arg === "--permission-mode" && argv[i + 1]) {
      args.permissionMode = argv[++i];
    } else if (arg === "--settings-path" && argv[i + 1]) {
      args.settingsPath = argv[++i];
    }
  }
  return args;
}

// ---------------------------------------------------------------------------
// Glob resolution for extension path containing *
// ---------------------------------------------------------------------------
function resolveExtensionPath(extPath) {
  if (!extPath.includes("*")) return extPath;
  const dir = path.dirname(extPath);
  const pattern = path.basename(extPath);
  if (!fs.existsSync(dir)) return extPath;
  const entries = fs.readdirSync(dir);
  // Convert glob pattern to regex (simple: * → .*)
  const re = new RegExp("^" + pattern.replace(/\*/g, ".*") + "$");
  const matches = entries.filter((e) => re.test(e)).sort();
  if (matches.length === 0) return extPath;
  // Use the latest (last sorted) entry
  return path.join(dir, matches[matches.length - 1]);
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------
async function main() {
  const args = parseArgs(process.argv);

  // Validate required args
  if (!args.extensionPath) {
    writeStdout({ type: "error", message: "Missing required arg: --extension-path" });
    process.exit(1);
  }
  if (!args.cwd) {
    writeStdout({ type: "error", message: "Missing required arg: --cwd" });
    process.exit(1);
  }

  // Resolve extension path (supports glob)
  const extensionPath = resolveExtensionPath(args.extensionPath);

  // extension.js can be at root (newer CC builds) or in dist/ (older)
  let extensionJsPath = path.join(extensionPath, "extension.js");
  if (!fs.existsSync(extensionJsPath)) {
    extensionJsPath = path.join(extensionPath, "dist", "extension.js");
  }

  if (!fs.existsSync(extensionJsPath)) {
    writeStdout({ type: "error", message: `extension.js not found in ${extensionPath} (checked root and dist/)` });
    process.exit(1);
  }

  // Read extension's package.json
  let extensionPackageJson = {};
  try {
    const raw = fs.readFileSync(path.join(extensionPath, "package.json"), "utf-8");
    extensionPackageJson = JSON.parse(raw);
  } catch {
    // Non-fatal — extension may work without it
  }

  // Storage path
  const storagePath = path.join(
    process.env.HOME || process.env.USERPROFILE || "/tmp",
    "Library",
    "Application Support",
    "Canopy",
  );

  // Create all modules
  const commands = createCommands();
  const workspace = createWorkspace({
    cwd: args.cwd,
    settingsPath: path.join(args.cwd, ".vscode", "settings.json"),
    extensionPackageJson,
    canopySettingsPath: args.settingsPath,
  });
  const window = createWindow();
  // Canopy settings only: telemetry keys are application-scoped in VS Code.
  const canopySettings = args.settingsPath ? loadJson(args.settingsPath) : {};
  const env = createEnv({
    machineIdPath: path.join(storagePath, "machineId"),
    remoteName: undefined,
    isTelemetryEnabled: isTelemetryEnabledFromConfiguration((key) => canopySettings?.[key]),
  });

  // Assemble vscode shim
  const vscodeModule = assembleVscodeModule({ window, workspace, commands, env });

  // Hook Module._resolveFilename to intercept require("vscode")
  const origResolveFilename = Module._resolveFilename;
  Module._resolveFilename = function (request, parent, isMain, options) {
    if (request === "vscode") return "vscode";
    return origResolveFilename.call(this, request, parent, isMain, options);
  };
  require.cache.vscode = { id: "vscode", filename: "vscode", loaded: true, exports: vscodeModule };

  // Create ExtensionContext
  // remoteHost keys the workspaceState file apart from a local session at the
  // same path — see `workspaceStateFile` for why.
  const context = createExtensionContext({
    extensionPath,
    storagePath,
    workspacePath: args.cwd,
    remoteHost: process.env.CANOPY_SSH_HOST,
  });

  // Start stdin reader. When stdin closes (Canopy exits/crashes), exit gracefully.
  let webviewReady = false;
  const stdinRl = startStdinReader((msg) => {
    if (msg.type === "webview_message") {
      window._handleWebviewMessage(msg.message);
    } else if (msg.type === "webview_ready") {
      webviewReady = true;
    } else if (msg.type === "notification_response") {
      window._handleNotificationResponse(msg.requestId, msg.buttonValue);
    } else if (msg.type === "set_cwd") {
      sendSetCwd(msg, writeStdout);
    }
  });
  stdinRl.on("close", () => {
    process.stderr.write("[vscode-shim] stdin closed, exiting\n");
    process.exit(0);
  });

  // Process cleanup: kill all children on exit.
  // Cannot use process.kill(-pid) — we share the parent's process group,
  // so that would kill Canopy itself. Instead, find and kill children individually.
  function killChildren() {
    try {
      const { execSync } = require("node:child_process");
      const output = execSync(`/usr/bin/pgrep -P ${process.pid}`, { encoding: "utf-8", timeout: 2000 });
      for (const line of output.trim().split("\n")) {
        const childPid = parseInt(line, 10);
        if (childPid > 0) {
          try { process.kill(childPid, "SIGTERM"); } catch { /* already dead */ }
        }
      }
    } catch {
      // pgrep exits 1 when no children found — expected
    }
  }
  process.on("exit", killChildren);
  process.on("SIGTERM", () => process.exit(0));
  process.on("SIGINT", () => process.exit(0));

  // Load and activate extension
  const savedCwd = process.cwd();
  process.chdir(extensionPath);
  try {
    const ext = require(extensionJsPath);
    await ext.activate(context);
  } catch (err) {
    // The stderr line lands at `.info` in `ShimProcess`, i.e. an in-memory ring
    // buffer measured at anywhere from 37 s to ~5 minutes — reliably gone by the
    // time a user notices sessions will not open and starts looking. The NDJSON
    // frame's `stack` is logged at `.error`, which is archived.
    process.stderr.write(`[vscode-shim] Activation error: ${err.stack}\n`);
    writeStdout({
      type: "error",
      ...describeActivationError(err, window._activationLog()),
    });
    process.exit(1);
  } finally {
    process.chdir(savedCwd);
  }

  // Activate the first webview provider. The host reads `webview_look` before
  // `ready` and settles the look as classic on `ready` (`ShimProcess`), so a
  // provider that assigns html after an await is given time to do it first.
  // Bounded: a provider promise that never settles must not hold `ready`.
  const resolving = window._activateFirstProvider();
  if (resolving && typeof resolving.then === "function") {
    await Promise.race([
      Promise.resolve(resolving).catch((err) => {
        process.stderr.write(`[vscode-shim] resolveWebviewView failed: ${err && err.stack}\n`);
      }),
      new Promise((resolve) => setTimeout(resolve, PROVIDER_RESOLVE_WAIT_MS).unref()),
    ]);
  }

  // Signal readiness
  writeStdout({ type: "ready" });
}

main().catch((err) => {
  // Nothing is written to stderr on this path at all, so the `stack` field is
  // the only record of where a fatal came from.
  writeStdout({ type: "error", message: `Fatal: ${err.message}`, stack: err.stack });
  process.exit(1);
});
