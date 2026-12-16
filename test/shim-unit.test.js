"use strict";

const { describe, it, beforeEach, afterEach } = require("node:test");
const assert = require("node:assert/strict");
const { Readable } = require("node:stream");

const { writeStdout, startStdinReader, _setWriter } = require("../Resources/vscode-shim/protocol.js");

describe("writeStdout", () => {
  it("writes JSON + newline", () => {
    let captured = "";
    _setWriter((data) => { captured += data; });

    writeStdout({ type: "hello", value: 42 });

    assert.equal(captured, '{"type":"hello","value":42}\n');
  });

  it("handles nested objects", () => {
    let captured = "";
    _setWriter((data) => { captured += data; });

    writeStdout({ a: { b: { c: [1, 2, 3] } } });

    assert.equal(captured, '{"a":{"b":{"c":[1,2,3]}}}\n');
  });
});

describe("startStdinReader", () => {
  it("parses valid JSON", async () => {
    const received = [];
    const input = new Readable({ read() {} });

    const rl = startStdinReader((msg) => { received.push(msg); }, input);

    input.push('{"type":"test","n":1}\n');
    input.push('{"type":"test","n":2}\n');
    input.push(null);

    await new Promise((resolve) => rl.on("close", resolve));

    assert.equal(received.length, 2);
    assert.deepEqual(received[0], { type: "test", n: 1 });
    assert.deepEqual(received[1], { type: "test", n: 2 });
  });

  it("skips invalid JSON lines", async () => {
    const received = [];
    const input = new Readable({ read() {} });

    // Capture stderr to verify warning
    const stderrChunks = [];
    const origStderrWrite = process.stderr.write;
    process.stderr.write = (chunk) => { stderrChunks.push(chunk); return true; };

    const rl = startStdinReader((msg) => { received.push(msg); }, input);

    input.push('not json at all\n');
    input.push('{"valid":true}\n');
    input.push('also {broken\n');
    input.push(null);

    await new Promise((resolve) => rl.on("close", resolve));

    // Restore stderr
    process.stderr.write = origStderrWrite;

    assert.equal(received.length, 1);
    assert.deepEqual(received[0], { valid: true });
    assert.equal(stderrChunks.length, 2);
    assert.match(stderrChunks[0], /Invalid JSON/);
  });
});

// ===========================================================================
// types.js tests
// ===========================================================================
const {
  Uri,
  EventEmitter,
  Disposable,
  Position,
  Range,
  Selection,
  RelativePattern,
  ViewColumn,
  StatusBarAlignment,
  ConfigurationTarget,
  ProgressLocation,
  UIKind,
  FileType,
  FileChangeType,
  DiagnosticSeverity,
  TabInputText,
  TabInputTextDiff,
  TabInputWebview,
  FileSystemError,
  NotebookCellData,
  NotebookCellKind,
  NotebookEdit,
  NotebookRange,
  WorkspaceEdit,
  MarkdownString,
  CancellationTokenNone,
  CancellationTokenSource,
  CommentMode,
  LogLevel,
} = require("../Resources/vscode-shim/types.js");

const nodePath = require("node:path");

describe("Uri", () => {
  it("Uri.file creates file URI", () => {
    const uri = Uri.file("/Users/test/file.txt");
    assert.equal(uri.scheme, "file");
    assert.equal(uri.path, "/Users/test/file.txt");
    assert.equal(uri.fsPath, "/Users/test/file.txt");
  });

  it("Uri.file resolves relative paths", () => {
    const uri = Uri.file("relative/path.txt");
    assert.equal(uri.scheme, "file");
    assert.equal(uri.path, nodePath.resolve("relative/path.txt"));
  });

  it("Uri.joinPath appends segments", () => {
    const base = Uri.file("/Users/test");
    const joined = Uri.joinPath(base, "sub", "file.txt");
    assert.equal(joined.scheme, "file");
    assert.equal(joined.path, "/Users/test/sub/file.txt");
  });

  it("Uri.parse handles file URIs", () => {
    const uri = Uri.parse("file:///Users/test/file.txt");
    assert.equal(uri.scheme, "file");
    assert.equal(uri.path, "/Users/test/file.txt");
    assert.equal(uri.fsPath, "/Users/test/file.txt");
  });

  it("Uri.parse handles http URIs", () => {
    const uri = Uri.parse("https://example.com/path?q=1#frag");
    assert.equal(uri.scheme, "https");
    assert.equal(uri.authority, "example.com");
    assert.equal(uri.path, "/path");
    assert.equal(uri.query, "q=1");
    assert.equal(uri.fragment, "frag");
  });

  it("Uri.from creates URI from components", () => {
    const uri = Uri.from({ scheme: "https", authority: "example.com", path: "/api" });
    assert.equal(uri.scheme, "https");
    assert.equal(uri.authority, "example.com");
    assert.equal(uri.path, "/api");
  });

  it("Uri.toString produces string", () => {
    const uri = Uri.parse("https://example.com/path?q=1#frag");
    assert.equal(uri.toString(), "https://example.com/path?q=1#frag");
  });

  it("Uri.toJSON serializes correctly", () => {
    const uri = Uri.file("/test/path");
    const json = uri.toJSON();
    assert.equal(json.scheme, "file");
    assert.equal(json.fsPath, "/test/path");
    assert.equal(json.path, "/test/path");
  });

  it("Uri.with returns new Uri with changed properties", () => {
    const base = Uri.from({ scheme: "https", authority: "example.com", path: "/old" });
    const changed = base.with({ path: "/new" });
    assert.equal(changed.path, "/new");
    assert.equal(changed.scheme, "https");
    assert.equal(base.path, "/old"); // original unchanged
  });
});

describe("EventEmitter", () => {
  it("fire calls listeners", () => {
    const emitter = new EventEmitter();
    const received = [];
    emitter.event((data) => received.push(data));

    emitter.fire("hello");
    emitter.fire("world");

    assert.deepEqual(received, ["hello", "world"]);
  });

  it("event returns disposable that removes listener", () => {
    const emitter = new EventEmitter();
    const received = [];
    const disposable = emitter.event((data) => received.push(data));

    emitter.fire("before");
    disposable.dispose();
    emitter.fire("after");

    assert.deepEqual(received, ["before"]);
  });

  it("dispose removes all listeners", () => {
    const emitter = new EventEmitter();
    const received = [];
    emitter.event((data) => received.push(data));
    emitter.event((data) => received.push(data));

    emitter.fire("before");
    emitter.dispose();
    emitter.fire("after");

    assert.deepEqual(received, ["before", "before"]);
  });
});

describe("Disposable", () => {
  it("calls callback on dispose", () => {
    let called = false;
    const d = new Disposable(() => { called = true; });
    assert.equal(called, false);
    d.dispose();
    assert.equal(called, true);
  });

  it("calls callback only once", () => {
    let count = 0;
    const d = new Disposable(() => { count++; });
    d.dispose();
    d.dispose();
    assert.equal(count, 1);
  });

  it("Disposable.from creates composite disposable", () => {
    let a = false, b = false;
    const d = Disposable.from(
      new Disposable(() => { a = true; }),
      new Disposable(() => { b = true; }),
    );
    d.dispose();
    assert.equal(a, true);
    assert.equal(b, true);
  });
});

describe("Position and Range", () => {
  it("Position stores line and character", () => {
    const p = new Position(10, 5);
    assert.equal(p.line, 10);
    assert.equal(p.character, 5);
  });

  it("Range from line/char numbers", () => {
    const r = new Range(1, 2, 3, 4);
    assert.equal(r.start.line, 1);
    assert.equal(r.start.character, 2);
    assert.equal(r.end.line, 3);
    assert.equal(r.end.character, 4);
  });

  it("Range from Position objects", () => {
    const start = new Position(1, 2);
    const end = new Position(3, 4);
    const r = new Range(start, end);
    assert.equal(r.start.line, 1);
    assert.equal(r.end.character, 4);
  });
});

describe("Selection", () => {
  it("has anchor and active", () => {
    const s = new Selection(1, 2, 3, 4);
    assert.equal(s.anchor.line, 1);
    assert.equal(s.anchor.character, 2);
    assert.equal(s.active.line, 3);
    assert.equal(s.active.character, 4);
    assert.equal(s.start.line, 1);
  });
});

describe("Enums", () => {
  it("ViewColumn has expected values", () => {
    assert.equal(ViewColumn.Active, -1);
    assert.equal(ViewColumn.Beside, -2);
    assert.equal(ViewColumn.One, 1);
    assert.equal(ViewColumn.Nine, 9);
  });

  it("StatusBarAlignment", () => {
    assert.equal(StatusBarAlignment.Left, 1);
    assert.equal(StatusBarAlignment.Right, 2);
  });

  it("ConfigurationTarget", () => {
    assert.equal(ConfigurationTarget.Global, 1);
    assert.equal(ConfigurationTarget.WorkspaceFolder, 3);
  });

  it("ProgressLocation", () => {
    assert.equal(ProgressLocation.Notification, 15);
  });

  it("UIKind", () => {
    assert.equal(UIKind.Desktop, 1);
    assert.equal(UIKind.Web, 2);
  });

  it("DiagnosticSeverity", () => {
    assert.equal(DiagnosticSeverity.Error, 0);
    assert.equal(DiagnosticSeverity.Hint, 3);
  });

  it("FileType", () => {
    assert.equal(FileType.Unknown, 0);
    assert.equal(FileType.SymbolicLink, 64);
  });

  it("FileChangeType", () => {
    assert.equal(FileChangeType.Changed, 1);
    assert.equal(FileChangeType.Deleted, 3);
  });
});

describe("Tab types", () => {
  it("TabInputText stores uri", () => {
    const uri = Uri.file("/test.txt");
    const tab = new TabInputText(uri);
    assert.equal(tab.uri, uri);
    assert.ok(tab instanceof TabInputText);
  });

  it("TabInputTextDiff stores original and modified", () => {
    const orig = Uri.file("/a.txt");
    const mod = Uri.file("/b.txt");
    const tab = new TabInputTextDiff(orig, mod);
    assert.equal(tab.original, orig);
    assert.equal(tab.modified, mod);
  });

  it("TabInputWebview stores viewType", () => {
    const tab = new TabInputWebview("myView");
    assert.equal(tab.viewType, "myView");
  });
});

describe("FileSystemError", () => {
  it("extends Error", () => {
    const err = FileSystemError.FileNotFound("/test");
    assert.ok(err instanceof Error);
    assert.ok(err instanceof FileSystemError);
    assert.match(err.message, /File not found/);
  });

  it("has static factory methods", () => {
    assert.ok(FileSystemError.FileExists("x") instanceof FileSystemError);
    assert.ok(FileSystemError.FileNotADirectory("x") instanceof FileSystemError);
    assert.ok(FileSystemError.FileIsADirectory("x") instanceof FileSystemError);
    assert.ok(FileSystemError.NoPermissions("x") instanceof FileSystemError);
    assert.ok(FileSystemError.Unavailable("x") instanceof FileSystemError);
  });
});

describe("Notebook stubs", () => {
  it("NotebookCellData stores kind, value, languageId", () => {
    const cell = new NotebookCellData(NotebookCellKind.Code, "print(1)", "python");
    assert.equal(cell.kind, 2);
    assert.equal(cell.value, "print(1)");
    assert.equal(cell.languageId, "python");
  });

  it("NotebookEdit.insertCells creates edit", () => {
    const edit = NotebookEdit.insertCells(0, []);
    assert.equal(edit.index, 0);
    assert.deepEqual(edit.cells, []);
  });

  it("NotebookEdit.deleteCells keeps the range and no cells", () => {
    const range = new NotebookRange(2, 3);
    const edit = NotebookEdit.deleteCells(range);
    assert.equal(edit.range, range);
    assert.equal(edit.index, 2);
    assert.deepEqual(edit.cells, []);
  });

  it("NotebookEdit.replaceCells keeps the range and the replacement cells", () => {
    const range = new NotebookRange(1, 4);
    const cells = [new NotebookCellData(NotebookCellKind.Code, "x", "python")];
    const edit = NotebookEdit.replaceCells(range, cells);
    assert.equal(edit.range, range);
    assert.equal(edit.index, 1);
    assert.equal(edit.cells, cells);
  });

  it("NotebookRange stores start and end", () => {
    const r = new NotebookRange(0, 5);
    assert.equal(r.start, 0);
    assert.equal(r.end, 5);
  });
});

describe("WorkspaceEdit", () => {
  it("stores edits by uri", () => {
    const ws = new WorkspaceEdit();
    const uri = Uri.file("/test.txt");
    ws.set(uri, [{ text: "hello" }]);
    assert.deepEqual(ws._edits.get(uri), [{ text: "hello" }]);
  });
});

describe("CancellationTokenNone", () => {
  it("is not cancelled", () => {
    assert.equal(CancellationTokenNone.isCancellationRequested, false);
  });

  it("onCancellationRequested returns disposable", () => {
    const d = CancellationTokenNone.onCancellationRequested();
    assert.equal(typeof d.dispose, "function");
  });
});

describe("MarkdownString", () => {
  it("stores the text CC 2.1.336 passes as a readonly-file message", () => {
    const md = new MarkdownString("This is a copy for review. To edit the file, use Open File.");
    assert.equal(md.value, "This is a copy for review. To edit the file, use Open File.");
    assert.equal(md.supportThemeIcons, false);
    assert.equal(md.supportHtml, false);
    assert.equal(md.isTrusted, undefined);
    md.isTrusted = true;
    md.supportHtml = true;
    assert.equal(md.isTrusted, true);
    assert.equal(md.supportHtml, true);
  });

  it("rejects a non-string value", () => {
    assert.throws(() => new MarkdownString(1), { name: "TypeError" });
  });

  it("appends escaped text, raw markdown, and a code fence", () => {
    const md = new MarkdownString("start");
    assert.equal(md.appendText("a *b*\n>c"), md);
    assert.equal(md.value, "starta&nbsp;\\*b\\*\n\n\\>c");
    assert.equal(md.appendMarkdown("**d**"), md);
    md.appendCodeblock("const x = 1", "js");
    assert.equal(md.value, "starta&nbsp;\\*b\\*\n\n\\>c**d**\n```js\nconst x = 1\n```\n");
    const fenced = new MarkdownString("");
    fenced.appendCodeblock("```\ninside\n```", "md");
    assert.equal(fenced.value, "\n````md\n```\ninside\n```\n````\n");
  });

  it("appendText leaves $(icon) as literal text even with supportThemeIcons", () => {
    const icons = new MarkdownString("", true);
    icons.appendText("see $(file) now");
    assert.equal(icons.supportThemeIcons, true);
    assert.equal(icons.value, "see&nbsp;$\\(file\\)&nbsp;now");
  });
});

describe("CancellationTokenSource", () => {
  it("starts uncancelled and fires listeners once on cancel", () => {
    const source = new CancellationTokenSource();
    assert.equal(source.token.isCancellationRequested, false);
    const seen = [];
    const sub = source.token.onCancellationRequested(() => seen.push("a"));
    source.token.onCancellationRequested(() => seen.push("b"));
    const dropped = source.token.onCancellationRequested(() => seen.push("x"));
    dropped.dispose();
    source.cancel();
    source.cancel();
    assert.equal(source.token.isCancellationRequested, true);
    assert.deepEqual(seen, ["a", "b"]);
    sub.dispose();
  });

  it("dispose drops listeners and dispose(true) cancels", () => {
    const quiet = new CancellationTokenSource();
    let fired = 0;
    quiet.token.onCancellationRequested(() => { fired += 1; });
    quiet.dispose();
    quiet.cancel();
    assert.equal(fired, 0);
    assert.equal(quiet.token.isCancellationRequested, true);

    const loud = new CancellationTokenSource();
    loud.token.onCancellationRequested(() => { fired += 1; });
    loud.dispose(true);
    assert.equal(fired, 1);
    assert.equal(loud.token.isCancellationRequested, true);
  });

  it("follows a parent token, including one that is already cancelled", () => {
    const parent = new CancellationTokenSource();
    const child = new CancellationTokenSource(parent.token);
    assert.equal(child.token.isCancellationRequested, false);
    const detached = new CancellationTokenSource(parent.token);
    detached.dispose();
    parent.cancel();
    assert.equal(child.token.isCancellationRequested, true);
    assert.equal(detached.token.isCancellationRequested, false);

    const done = new CancellationTokenSource();
    done.cancel();
    const late = new CancellationTokenSource(done.token);
    assert.equal(late.token.isCancellationRequested, true);
    let immediate = 0;
    late.token.onCancellationRequested(() => { immediate += 1; });
    assert.equal(immediate, 1);
  });

  it("keeps cancelling when a listener throws", () => {
    const stderr = [];
    const restore = captureStderr((chunk) => { stderr.push(chunk); });
    try {
      const source = new CancellationTokenSource();
      const seen = [];
      source.token.onCancellationRequested(() => { throw new Error("nope"); });
      source.token.onCancellationRequested(() => seen.push("ok"));
      source.cancel();
      assert.deepEqual(seen, ["ok"]);
      assert.match(stderr.join(""), /listener threw/);
    } finally {
      restore();
    }
  });
});

describe("CommentMode and LogLevel", () => {
  it("CommentMode.Preview is 1", () => {
    assert.equal(CommentMode.Editing, 0);
    assert.equal(CommentMode.Preview, 1);
  });

  it("LogLevel matches VS Code's numeric order", () => {
    assert.deepEqual(LogLevel, { Off: 0, Trace: 1, Debug: 2, Info: 3, Warning: 4, Error: 5 });
  });
});

describe("RelativePattern", () => {
  it("creates from string base", () => {
    const rp = new RelativePattern("/Users/test", "**/*.ts");
    assert.equal(rp.pattern, "**/*.ts");
    assert.equal(rp.base, "/Users/test");
    assert.ok(rp.baseUri instanceof Uri);
  });

  it("creates from Uri base", () => {
    const uri = Uri.file("/Users/test");
    const rp = new RelativePattern(uri, "*.js");
    assert.equal(rp.pattern, "*.js");
    assert.equal(rp.baseUri, uri);
  });
});

// ===========================================================================
// context.js tests
// ===========================================================================
const {
  createExtensionContext,
  Memento,
  workspaceStateFile,
  MAX_LABEL_LENGTH,
} = require("../Resources/vscode-shim/context.js");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

/** Redirect process.stderr.write for the duration of a block. */
function captureStderr(sink) {
  const original = process.stderr.write;
  process.stderr.write = (chunk, ...rest) => {
    sink(String(chunk));
    return true;
  };
  return () => { process.stderr.write = original; };
}

describe("ExtensionContext", () => {
  let ctx, tmpDir;
  beforeEach(() => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "canopy-test-"));
    ctx = createExtensionContext({
      extensionPath: "/fake/ext",
      storagePath: tmpDir,
      workspacePath: "/fake/workspace",
    });
  });
  afterEach(() => {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  });

  it("has extensionPath and extensionUri", () => {
    assert.equal(ctx.extensionPath, "/fake/ext");
    assert.equal(ctx.extensionUri.scheme, "file");
    assert.equal(ctx.extensionUri.fsPath, "/fake/ext");
  });

  it("has extension.id", () => {
    assert.equal(ctx.extension.id, "anthropic.claude-code");
    assert.equal(ctx.extension.extensionPath, "/fake/ext");
    assert.equal(ctx.extension.extensionUri.fsPath, "/fake/ext");
  });

  it("globalState.get returns undefined for missing key", () => {
    assert.equal(ctx.globalState.get("nonexistent"), undefined);
  });

  it("globalState.get returns default for missing key", () => {
    assert.equal(ctx.globalState.get("nonexistent", 42), 42);
  });

  it("globalState.update and get round-trips", () => {
    ctx.globalState.update("hello", "world");
    assert.equal(ctx.globalState.get("hello"), "world");

    ctx.globalState.update("obj", { a: 1 });
    assert.deepEqual(ctx.globalState.get("obj"), { a: 1 });

    // Delete via undefined
    ctx.globalState.update("hello", undefined);
    assert.equal(ctx.globalState.get("hello"), undefined);
    assert.ok(!ctx.globalState.keys().includes("hello"));
  });

  it("globalState persists to disk", () => {
    ctx.globalState.update("persist", "yes");

    const filePath = path.join(tmpDir, "globalState.json");
    const raw = fs.readFileSync(filePath, "utf-8");
    const data = JSON.parse(raw);
    assert.equal(data.persist, "yes");

    // New Memento instance reads from same file
    const ctx2 = createExtensionContext({
      extensionPath: "/fake/ext",
      storagePath: tmpDir,
      workspacePath: "/fake/workspace",
    });
    assert.equal(ctx2.globalState.get("persist"), "yes");
  });

  it("subscriptions is an array", () => {
    assert.ok(Array.isArray(ctx.subscriptions));
    assert.equal(ctx.subscriptions.length, 0);
  });

  // The Proxy does not stop the crash — the read still yields undefined and the
  // caller still throws — it names the member on the way past. Without it the
  // only evidence is the thrown message, which names the property read on
  // undefined (`reading 'get'`) and never the member that was missing.
  it("names an unknown ExtensionContext member instead of answering silently", () => {
    const warned = [];
    const restore = captureStderr((chunk) => warned.push(chunk));
    try {
      assert.equal(ctx.someFutureApi, undefined);
    } finally {
      restore();
    }
    assert.ok(
      warned.some((w) => w.includes("Unknown ExtensionContext member: someFutureApi")),
      warned.join(""),
    );
  });

  it("passes known members through without warning", () => {
    const warned = [];
    const restore = captureStderr((chunk) => warned.push(chunk));
    try {
      assert.equal(ctx.extensionPath, "/fake/ext");
      assert.equal(typeof ctx.globalState.get, "function");
      assert.equal(typeof ctx.workspaceState.get, "function");
    } finally {
      restore();
    }
    assert.deepEqual(warned, []);
  });

  // `util.inspect`, `JSON.stringify` and the promise machinery probe these on any
  // object handed to them. Warning there would bury the real signal under the
  // runtime's own bookkeeping.
  it("stays silent for symbol and `then` probes", () => {
    const warned = [];
    const restore = captureStderr((chunk) => warned.push(chunk));
    try {
      assert.equal(ctx[Symbol.toPrimitive], undefined);
      assert.equal(ctx[Symbol.iterator], undefined);
      assert.equal(ctx.then, undefined);
    } finally {
      restore();
    }
    assert.deepEqual(warned, []);
  });

  // A real VSCode API the shim never implemented. Nothing syncs here, so a
  // no-op is correct — but an absent method throws mid-activate.
  it("accepts globalState.setKeysForSync", () => {
    assert.doesNotThrow(() => ctx.globalState.setKeysForSync(["a", "b"]));
    assert.doesNotThrow(() => ctx.globalState.setKeysForSync([]));
  });

  it("logUri points to logs directory", () => {
    assert.equal(ctx.logUri.scheme, "file");
    assert.ok(ctx.logUri.fsPath.endsWith("/logs"));
    assert.ok(ctx.logPath.endsWith("/logs"));
  });

  // Extension 2.1.266's getPanelSessionIds() reads context.workspaceState during
  // activation. With no such property the read threw and the shim exited 1.
  // `get(key, default)` is the call shape read off that stack frame at the time,
  // so a workspaceState that exists but is the wrong shape is caught too.
  it("exposes a Memento-shaped workspaceState", () => {
    assert.equal(typeof ctx.workspaceState.get, "function");
    assert.equal(typeof ctx.workspaceState.update, "function");
    assert.equal(typeof ctx.workspaceState.keys, "function");
    assert.equal(ctx.workspaceState.get("panelSessionIds"), undefined);
    assert.deepEqual(ctx.workspaceState.get("panelSessionIds", []), []);
  });

  it("workspaceState.update and get round-trips", () => {
    ctx.workspaceState.update("panelSessionIds", ["a", "b"]);
    assert.deepEqual(ctx.workspaceState.get("panelSessionIds"), ["a", "b"]);

    ctx.workspaceState.update("panelSessionIds", undefined);
    assert.equal(ctx.workspaceState.get("panelSessionIds"), undefined);
  });

  // VSCode's `Memento.update` returns a Thenable. Extension 2.1.286 chains
  // `.then` on `workspaceState.update(...)` during activation, so a void return
  // threw `reading 'then'` and the shim exited 1. Both stores, since the class
  // is shared and the extension is free to chain either.
  it("update returns a thenable on both stores", async () => {
    for (const store of [ctx.workspaceState, ctx.globalState]) {
      const result = store.update("thenableProbe", 1);
      assert.equal(typeof result?.then, "function");
      await result;
      store.update("thenableProbe", undefined);
    }
  });

  // The extension's `.then(void 0, onError)` only catches a rejection; a
  // synchronous throw from a failed write would still kill `activate`.
  it("update rejects rather than throws when the write fails", async () => {
    const blocker = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "memento-")), "file");
    fs.writeFileSync(blocker, "");
    const m = new Memento(path.join(blocker, "sub", "state.json"));
    let result;
    assert.doesNotThrow(() => { result = m.update("k", 1); });
    await assert.rejects(result);
  });

  // Establishes a different document from globalState's. The location is
  // deliberately NOT pinned — the expected path is derived from
  // `workspaceStateFile`, so renaming the directory is free.
  it("workspaceState persists to its own file, separate from globalState", () => {
    ctx.workspaceState.update("panelSessionIds", ["one"]);
    ctx.globalState.update("panelSessionIds", ["global"]);

    const wsFile = workspaceStateFile(tmpDir, "/fake/workspace");
    assert.deepEqual(JSON.parse(fs.readFileSync(wsFile, "utf-8")).panelSessionIds, ["one"]);

    const globalFile = path.join(tmpDir, "globalState.json");
    assert.deepEqual(JSON.parse(fs.readFileSync(globalFile, "utf-8")).panelSessionIds, ["global"]);

    const reopened = createExtensionContext({
      extensionPath: "/fake/ext",
      storagePath: tmpDir,
      workspacePath: "/fake/workspace",
    });
    assert.deepEqual(reopened.workspaceState.get("panelSessionIds"), ["one"]);
  });

  // Pins the scoping rule stated on workspaceStateFile.
  it("workspaceState is scoped per workspace", () => {
    ctx.workspaceState.update("panelSessionIds", ["from-a"]);

    const other = createExtensionContext({
      extensionPath: "/fake/ext",
      storagePath: tmpDir,
      workspacePath: "/fake/other-workspace",
    });
    assert.equal(other.workspaceState.get("panelSessionIds"), undefined);
  });

  it("workspaceState file names disambiguate same-basename workspaces", () => {
    const a = path.basename(workspaceStateFile(tmpDir, "/one/Canopy"));
    const b = path.basename(workspaceStateFile(tmpDir, "/two/Canopy"));
    assert.notEqual(a, b);
    // label-first, digest-suffixed — the readability contract. The separator
    // between them is the implementation's to choose and is not pinned.
    assert.ok(a.startsWith("Canopy") && a.endsWith(".json"), a);
    assert.ok(b.startsWith("Canopy") && b.endsWith(".json"), b);
  });

  // Without the host in the key a remote session shares a file with a local one
  // at the same path — see `workspaceStateFile` for why.
  it("workspaceState file names separate SSH remote hosts from local", () => {
    const local = workspaceStateFile(tmpDir, "/Users/hiko/repo");
    const studio = workspaceStateFile(tmpDir, "/Users/hiko/repo", "studio");
    const mbp = workspaceStateFile(tmpDir, "/Users/hiko/repo", "mbp");
    assert.notEqual(local, studio);
    assert.notEqual(local, mbp);
    assert.notEqual(studio, mbp);
    // The host changes the digest, never the readable label.
    for (const f of [local, studio, mbp]) {
      assert.ok(path.basename(f).startsWith("repo"), f);
    }
  });

  // The key is a JSON array, not a joined string, so no (host, path) pair can
  // spell another pair's key. Joining them would make both of these "a/b/c".
  it("workspaceState file names key host and path unambiguously", () => {
    const a = workspaceStateFile(tmpDir, "/b/c", "a");
    const b = workspaceStateFile(tmpDir, "/c", "a/b");
    assert.notEqual(a, b);
  });

  // basename() has already removed every separator before the regex runs, so a
  // "/" assertion here would pass for any character class. These are characters
  // that reach the regex.
  it("workspaceState file name sanitizes characters illegal in a filename", () => {
    const name = path.basename(workspaceStateFile(tmpDir, "/some/a:b*c d"));
    assert.ok(name.startsWith("a_b_c_d"), name);
  });

  // Why the cap exists is on MAX_LABEL_LENGTH. Asserted without reference to the
  // label/digest separator, which the sibling test above declares the
  // implementation's to choose.
  it("workspaceState file name caps the label length", () => {
    const long = "/some/" + "a".repeat(MAX_LABEL_LENGTH * 4);
    const name = path.basename(workspaceStateFile(tmpDir, long));
    assert.ok(Buffer.byteLength(name) < 255, `${Buffer.byteLength(name)} bytes`);
    assert.ok(name.startsWith("a".repeat(MAX_LABEL_LENGTH)), name);
    assert.ok(!name.startsWith("a".repeat(MAX_LABEL_LENGTH + 1)), name);
  });

  it("workspaceState file name falls back when the basename is empty", () => {
    const name = path.basename(workspaceStateFile(tmpDir, "/"));
    assert.ok(name.startsWith("workspace"), name);
  });

  it("requires a workspacePath rather than silently sharing one file", () => {
    assert.throws(
      () => createExtensionContext({ extensionPath: "/fake/ext", storagePath: tmpDir }),
      /workspacePath is required/,
    );
    assert.throws(
      () => createExtensionContext({
        extensionPath: "/fake/ext",
        storagePath: tmpDir,
        workspacePath: "",
      }),
      /workspacePath is required/,
    );
  });

  // Both directions, because only the negative half pins the scoping — see
  // Memento.update for why the gate is globalState's alone.
  it("forces the CC auth gate on globalState only", () => {
    ctx.globalState.update("experimentGates", { some_gate: false });
    assert.equal(ctx.globalState.get("experimentGates").tengu_vscode_cc_auth, true);

    ctx.workspaceState.update("experimentGates", { some_gate: false });
    assert.deepEqual(ctx.workspaceState.get("experimentGates"), { some_gate: false });
  });
});

// ===========================================================================
// commands.js tests
// ===========================================================================
const { createCommands } = require("../Resources/vscode-shim/commands.js");

describe("commands", () => {
  it("registerCommand stores and executes handler", async () => {
    const cmds = createCommands();
    let called = false;
    cmds.registerCommand("myCmd", () => { called = true; });
    await cmds.executeCommand("myCmd");
    assert.equal(called, true);
  });

  it("executeCommand passes args", async () => {
    const cmds = createCommands();
    let received;
    cmds.registerCommand("sum", (a, b) => { received = a + b; return received; });
    const result = await cmds.executeCommand("sum", 3, 7);
    assert.equal(received, 10);
    assert.equal(result, 10);
  });

  it("setContext stores in context map", async () => {
    const cmds = createCommands();
    await cmds.executeCommand("setContext", "myKey", "myValue");
    assert.equal(cmds.getContext("myKey"), "myValue");
  });

  it("registerCommand returns disposable that unregisters", async () => {
    const cmds = createCommands();
    let count = 0;
    const disposable = cmds.registerCommand("counter", () => { count++; });
    await cmds.executeCommand("counter");
    assert.equal(count, 1);

    disposable.dispose();
    await cmds.executeCommand("counter");
    assert.equal(count, 1); // handler was removed, count stays at 1
  });

  it("executeCommand with unknown id does not throw", async () => {
    const cmds = createCommands();
    const result = await cmds.executeCommand("nonexistent.command", 1, 2, 3);
    assert.equal(result, undefined);
  });

  it("reloadWindow asks the host to restart and does not run a registered handler", async () => {
    const cmds = createCommands();
    const written = [];
    _setWriter((data) => { written.push(data); });
    let ran = false;
    cmds.registerCommand("workbench.action.reloadWindow", () => { ran = true; });
    await cmds.executeCommand("workbench.action.reloadWindow");
    assert.equal(ran, false);
    assert.deepEqual(written.map((line) => JSON.parse(line)), [{ type: "reload_window" }]);
  });
});

// ===========================================================================
// workspace.js tests
// ===========================================================================
const {
  createWorkspace,
  SHOW_DOCUMENT_MAX_BYTES,
  SHOW_DOCUMENT_TRUNCATION_NOTE,
} = require("../Resources/vscode-shim/workspace.js");

describe("workspace", () => {
  let tmpDir, ws;

  beforeEach(() => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "canopy-ws-test-"));
    const settingsPath = path.join(tmpDir, "settings.json");
    const extensionPackageJson = {
      contributes: {
        configuration: {
          properties: {
            "myExt.fontSize": { default: 14, type: "number" },
            "myExt.theme": { default: "dark", type: "string" },
          },
        },
      },
    };
    ws = createWorkspace({ cwd: tmpDir, settingsPath, extensionPackageJson });
  });

  it("workspaceFolders returns cwd-based folder", () => {
    assert.equal(ws.workspaceFolders.length, 1);
    const folder = ws.workspaceFolders[0];
    assert.equal(folder.uri.fsPath, tmpDir);
    assert.equal(folder.name, path.basename(tmpDir));
    assert.equal(folder.index, 0);
  });

  it("getConfiguration returns default from package.json", () => {
    const config = ws.getConfiguration("myExt");
    assert.equal(config.get("fontSize"), 14);
    assert.equal(config.get("theme"), "dark");
  });

  it("getConfiguration.get returns arg default for unknown key", () => {
    const config = ws.getConfiguration("myExt");
    assert.equal(config.get("unknown", 99), 99);
    assert.equal(config.get("unknown"), undefined);
  });

  it("getConfiguration.has checks existence", () => {
    const config = ws.getConfiguration("myExt");
    assert.equal(config.has("fontSize"), true);
    assert.equal(config.has("nonexistent"), false);
  });

  it("getConfiguration.update persists", () => {
    const config = ws.getConfiguration("myExt");
    config.update("fontSize", 20);

    // Re-read to confirm persistence
    const config2 = ws.getConfiguration("myExt");
    assert.equal(config2.get("fontSize"), 20);
  });

  it("getConfiguration.inspect returns layers", () => {
    const config = ws.getConfiguration("myExt");
    config.update("fontSize", 20);

    const info = ws.getConfiguration("myExt").inspect("fontSize");
    assert.equal(info.key, "myExt.fontSize");
    assert.equal(info.defaultValue, 14);
    assert.equal(info.globalValue, 20);
    assert.equal(info.workspaceValue, undefined);
    assert.equal(info.workspaceFolderValue, undefined);
  });

  it("asRelativePath works", () => {
    const abs = path.join(tmpDir, "src", "index.ts");
    assert.equal(ws.asRelativePath(abs), path.join("src", "index.ts"));

    // Also works with Uri
    const uri = Uri.file(abs);
    assert.equal(ws.asRelativePath(uri), path.join("src", "index.ts"));
  });

  it("findFiles finds matching files", async () => {
    // Create test files
    fs.writeFileSync(path.join(tmpDir, "foo.ts"), "");
    fs.writeFileSync(path.join(tmpDir, "bar.js"), "");
    fs.mkdirSync(path.join(tmpDir, "sub"));
    fs.writeFileSync(path.join(tmpDir, "sub", "baz.ts"), "");

    const results = await ws.findFiles("**/*.ts");
    const fsPaths = results.map((u) => u.fsPath).sort();

    assert.equal(results.length, 2);
    assert.ok(fsPaths.includes(path.join(tmpDir, "foo.ts")));
    assert.ok(fsPaths.includes(path.join(tmpDir, "sub", "baz.ts")));
  });

  it("openTextDocument with content returns virtual doc", async () => {
    const doc = await ws.openTextDocument({ content: "hello world", language: "markdown" });
    assert.equal(doc.getText(), "hello world");
    assert.equal(doc.languageId, "markdown");
    assert.equal(doc.isUntitled, true);
  });

  it("openTextDocument of a plain object does not read fsPath", async () => {
    const file = path.join(tmpDir, "real.json");
    fs.writeFileSync(file, '{"a":1}\n');
    const doc = await ws.openTextDocument({ scheme: "file", fsPath: file, content: "virtual" });
    assert.equal(doc.getText(), "virtual");
    assert.equal(doc.isUntitled, true);
    assert.equal(fs.readFileSync(file, "utf8"), '{"a":1}\n');
  });

  it("openTextDocument of a file Uri reads the file", async () => {
    const file = path.join(tmpDir, "settings.json");
    fs.writeFileSync(file, '{}\n');
    const doc = await ws.openTextDocument(Uri.file(file));
    assert.equal(doc.getText(), "{}\n");
    assert.equal(doc.languageId, "json");
    assert.equal(doc.isUntitled, false);
    assert.equal(doc.fileName, Uri.file(file).fsPath);
    assert.equal(doc.uri.scheme, "file");
    assert.equal(doc.positionAt(0).line, 0);
    assert.equal(doc.positionAt(0).character, 0);
  });

  it("openTextDocument of a string path reads the file", async () => {
    const file = path.join(tmpDir, "note.txt");
    fs.writeFileSync(file, "hello");
    const doc = await ws.openTextDocument(file);
    assert.equal(doc.getText(), "hello");
    assert.equal(doc.languageId, "plaintext");
    assert.equal(doc.fileName, Uri.file(file).fsPath);
  });

  it("openTextDocument of a missing file rejects and does not create it", async () => {
    const file = path.join(tmpDir, "missing.json");
    await assert.rejects(ws.openTextDocument(Uri.file(file)), (err) => err.code === "ENOENT");
    assert.equal(fs.existsSync(file), false);
  });

  it("openTextDocument of a non-file Uri is not implemented", async () => {
    const uri = Uri.from({ scheme: "untitled", path: path.join(tmpDir, "save-as.txt") });
    fs.writeFileSync(uri.fsPath, "on disk");
    await assert.rejects(ws.openTextDocument(uri), { message: "not implemented" });
    assert.equal(fs.readFileSync(uri.fsPath, "utf8"), "on disk");
  });

  it("applyEdit returns false", async () => {
    const result = await ws.applyEdit({});
    assert.equal(result, false);
  });

  it("rootPath returns cwd", () => {
    assert.equal(ws.rootPath, tmpDir);
  });

  it("getWorkspaceFolder returns the single folder", () => {
    const folder = ws.getWorkspaceFolder(Uri.file(path.join(tmpDir, "any.txt")));
    assert.equal(folder.uri.fsPath, tmpDir);
  });

  it("textDocuments is empty array", () => {
    assert.deepEqual(ws.textDocuments, []);
  });

  it("workspaceFile is undefined", () => {
    assert.equal(ws.workspaceFile, undefined);
  });

  it("updateWorkspaceFolders changes nothing", () => {
    const before = ws.workspaceFolders;
    assert.equal(ws.updateWorkspaceFolders(0, 0, { uri: Uri.file("/tmp/added") }), false);
    assert.equal(ws.workspaceFolders, before);
    assert.equal(ws.workspaceFolders.length, 1);
  });

  it("onWillSaveTextDocument is a subscribable event (open_diff reads it, CC 2.1.337)", () => {
    const d = ws.onWillSaveTextDocument(() => {});
    assert.equal(typeof d.dispose, "function");
  });

  it("notebook members exist (CC 2.1.339 subscribes at activation)", () => {
    const d = ws.onDidChangeNotebookDocument(() => {});
    assert.equal(typeof d.dispose, "function");
    assert.deepEqual(ws.notebookDocuments, []);
  });

  // CC 2.1.348's Review Session Changes setup pushes these from activate.
  // Calling a missing one throws a TypeError and the shim exits.
  it("subscribes the way 2.1.348 Review Session Changes does", () => {
    let calls = 0;
    const subs = [
      ws.onDidOpenTextDocument,
      ws.onDidSaveTextDocument,
      ws.onDidSaveNotebookDocument,
      ws.onDidCreateFiles,
      ws.onDidDeleteFiles,
      ws.onDidRenameFiles,
    ].map((subscribe) => subscribe(() => { calls += 1; }));
    assert.equal(calls, 0);
    assert.equal(subs.length, 6);
    for (const sub of subs) {
      assert.equal(typeof sub.dispose, "function");
      sub.dispose();
    }
  });

  it("registerFileSystemProvider returns Disposable", () => {
    const d = ws.registerFileSystemProvider("scheme", {});
    assert.equal(typeof d.dispose, "function");
  });

  it("registerTextDocumentContentProvider returns Disposable", () => {
    const d = ws.registerTextDocumentContentProvider("scheme", {});
    assert.equal(typeof d.dispose, "function");
  });

  it("onDidChangeConfiguration returns Disposable", () => {
    const d = ws.onDidChangeConfiguration(() => {});
    assert.equal(typeof d.dispose, "function");
  });

  it("fs.stat wraps node stat", async () => {
    const testFile = path.join(tmpDir, "stattest.txt");
    fs.writeFileSync(testFile, "data");
    const stat = await ws.fs.stat(Uri.file(testFile));
    assert.ok(stat.size > 0);
  });

  it("fs.readFile returns Uint8Array", async () => {
    const testFile = path.join(tmpDir, "readtest.txt");
    fs.writeFileSync(testFile, "content");
    const data = await ws.fs.readFile(Uri.file(testFile));
    assert.ok(data instanceof Uint8Array);
    assert.equal(Buffer.from(data).toString(), "content");
  });

  it("fs.writeFile writes data", async () => {
    const testFile = path.join(tmpDir, "writetest.txt");
    await ws.fs.writeFile(Uri.file(testFile), Buffer.from("written"));
    const content = fs.readFileSync(testFile, "utf-8");
    assert.equal(content, "written");
  });

  // --- Canopy settings layer tests ---

  it("getConfiguration reads Canopy settings with highest priority", () => {
    // Write user settings with one value
    const settingsPath = path.join(tmpDir, "settings.json");
    fs.writeFileSync(settingsPath, JSON.stringify({ "myExt.fontSize": 20 }));

    // Write Canopy settings with a different value (should win)
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({ "myExt.fontSize": 32 }));

    const ws2 = createWorkspace({
      cwd: tmpDir,
      settingsPath,
      extensionPackageJson: {
        contributes: {
          configuration: {
            properties: {
              "myExt.fontSize": { default: 14, type: "number" },
            },
          },
        },
      },
      canopySettingsPath,
    });

    const config = ws2.getConfiguration("myExt");
    assert.equal(config.get("fontSize"), 32); // Canopy settings wins
  });

  it("getConfiguration falls through when Canopy settings has no value", () => {
    // Write user settings with one value
    const settingsPath = path.join(tmpDir, "settings.json");
    fs.writeFileSync(settingsPath, JSON.stringify({ "myExt.fontSize": 20 }));

    // Canopy settings has a different key, not fontSize
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({ "myExt.theme": "canopy-light" }));

    const ws2 = createWorkspace({
      cwd: tmpDir,
      settingsPath,
      extensionPackageJson: {
        contributes: {
          configuration: {
            properties: {
              "myExt.fontSize": { default: 14, type: "number" },
              "myExt.theme": { default: "dark", type: "string" },
            },
          },
        },
      },
      canopySettingsPath,
    });

    const config = ws2.getConfiguration("myExt");
    // fontSize falls through to user settings (Canopy settings doesn't have it)
    assert.equal(config.get("fontSize"), 20);
    // theme comes from Canopy settings
    assert.equal(config.get("theme"), "canopy-light");
  });

  it("inspect() includes Canopy settings as globalValue", () => {
    const settingsPath = path.join(tmpDir, "settings.json");
    fs.writeFileSync(settingsPath, JSON.stringify({ "myExt.fontSize": 20 }));

    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({ "myExt.fontSize": 32 }));

    const ws2 = createWorkspace({
      cwd: tmpDir,
      settingsPath,
      extensionPackageJson: {
        contributes: {
          configuration: {
            properties: {
              "myExt.fontSize": { default: 14, type: "number" },
            },
          },
        },
      },
      canopySettingsPath,
    });

    const info = ws2.getConfiguration("myExt").inspect("fontSize");
    assert.equal(info.key, "myExt.fontSize");
    assert.equal(info.defaultValue, 14);
    assert.equal(info.globalValue, 32); // Canopy settings as globalValue
    assert.equal(info.workspaceValue, 20); // User/workspace settings as workspaceValue
    assert.equal(info.workspaceFolderValue, undefined);
  });

  it("inspect() returns workspaceValue even when Canopy settings has no key", () => {
    const settingsPath = path.join(tmpDir, "settings.json");
    fs.writeFileSync(settingsPath, JSON.stringify({ "myExt.fontSize": 20 }));

    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({}));

    const ws2 = createWorkspace({
      cwd: tmpDir,
      settingsPath,
      canopySettingsPath,
      extensionPackageJson: {},
    });

    const info = ws2.getConfiguration("myExt").inspect("fontSize");
    assert.equal(info.globalValue, 20); // falls through to user settings
    assert.equal(info.workspaceValue, undefined); // no canopy key → user stays in globalValue
  });

  // Claude Code's new-look offer calls update("newLook", true, Global) and then
  // reads inspect().globalValue. A workspace write would not be that layer in
  // VS Code, and it would land in the project's .vscode/settings.json.
  it("update(Global) writes Canopy settings and inspect reports the boolean", () => {
    const settingsPath = path.join(tmpDir, "workspace-settings.json");
    fs.writeFileSync(settingsPath, JSON.stringify({ "claudeCode.other": true }));
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({ "claudeCode.respectGitIgnore": false }));

    const ws2 = createWorkspace({
      cwd: tmpDir,
      settingsPath,
      canopySettingsPath,
      extensionPackageJson: {
        contributes: {
          configuration: {
            properties: { "claudeCode.newLook": { default: "auto" } },
          },
        },
      },
    });

    const config = ws2.getConfiguration("claudeCode");
    const pending = config.update("newLook", true, ConfigurationTarget.Global);
    assert.equal(typeof pending?.then, "function");

    const workspace = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
    const canopy = JSON.parse(fs.readFileSync(canopySettingsPath, "utf8"));
    assert.equal(workspace["claudeCode.newLook"], undefined);
    assert.equal(workspace["claudeCode.other"], true);
    assert.equal(canopy["claudeCode.newLook"], true);
    assert.equal(canopy["claudeCode.respectGitIgnore"], false);

    const info = ws2.getConfiguration("claudeCode").inspect("newLook");
    assert.equal(info.globalValue, true);
    assert.equal(typeof info.globalValue, "boolean");
    assert.equal(info.defaultValue, "auto");
    assert.equal(ws2.getConfiguration("claudeCode").get("newLook"), true);
  });

  // 2.1.332 writes focusView, hideOnboarding and preferredLocation with Global.
  // Only newLook moves to Canopy's file; the rest stay per project.
  it("update(Global) of any key but newLook still writes the workspace file", () => {
    const settingsPath = path.join(tmpDir, "workspace-settings.json");
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({ "canopy.mirrorPort": 1 }));
    const ws2 = createWorkspace({ cwd: tmpDir, settingsPath, canopySettingsPath, extensionPackageJson: {} });

    ws2.getConfiguration("claudeCode").update("focusView", true, ConfigurationTarget.Global);

    const workspace = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
    const canopy = JSON.parse(fs.readFileSync(canopySettingsPath, "utf8"));
    assert.equal(workspace["claudeCode.focusView"], true);
    assert.deepEqual(canopy, { "canopy.mirrorPort": 1 });
  });

  it("update(Workspace) of newLook still writes the workspace file", () => {
    const settingsPath = path.join(tmpDir, "workspace-settings.json");
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, JSON.stringify({ "canopy.mirrorPort": 1 }));
    const ws2 = createWorkspace({ cwd: tmpDir, settingsPath, canopySettingsPath, extensionPackageJson: {} });

    ws2.getConfiguration("claudeCode").update("newLook", true, ConfigurationTarget.Workspace);

    assert.equal(JSON.parse(fs.readFileSync(settingsPath, "utf8"))["claudeCode.newLook"], true);
    assert.deepEqual(JSON.parse(fs.readFileSync(canopySettingsPath, "utf8")), { "canopy.mirrorPort": 1 });
  });

  // Starting from {} would save one key over every setting in the file.
  it("update leaves a settings file that does not parse as it is", () => {
    const settingsPath = path.join(tmpDir, "workspace-settings.json");
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, '{"canopy.mirrorPort": 1,');
    const ws2 = createWorkspace({ cwd: tmpDir, settingsPath, canopySettingsPath, extensionPackageJson: {} });

    const pending = ws2.getConfiguration("claudeCode").update("newLook", true, ConfigurationTarget.Global);

    assert.equal(typeof pending?.then, "function");
    assert.equal(fs.readFileSync(canopySettingsPath, "utf8"), '{"canopy.mirrorPort": 1,');
  });

  it("update(Global) falls back to the workspace file when there is no Canopy settings path", () => {
    const config = ws.getConfiguration("myExt");
    config.update("fontSize", 18, ConfigurationTarget.Global);
    assert.equal(ws.getConfiguration("myExt").get("fontSize"), 18);
    const onDisk = JSON.parse(fs.readFileSync(path.join(tmpDir, "settings.json"), "utf8"));
    assert.equal(onDisk["myExt.fontSize"], 18);
  });

  it("update(Workspace) still writes the workspace file when Canopy settings exist", () => {
    const settingsPath = path.join(tmpDir, "workspace-settings.json");
    const canopySettingsPath = path.join(tmpDir, "canopy-settings.json");
    fs.writeFileSync(canopySettingsPath, "{}");
    const ws2 = createWorkspace({
      cwd: tmpDir,
      settingsPath,
      canopySettingsPath,
      extensionPackageJson: {},
    });
    ws2.getConfiguration("myExt").update("fontSize", 9, ConfigurationTarget.Workspace);
    const workspace = JSON.parse(fs.readFileSync(settingsPath, "utf8"));
    const canopy = JSON.parse(fs.readFileSync(canopySettingsPath, "utf8"));
    assert.equal(workspace["myExt.fontSize"], 9);
    assert.equal(canopy["myExt.fontSize"], undefined);
  });
});

// ===========================================================================
// window.js + notifications.js tests
// ===========================================================================
const {
  createWindow,
  webviewLookFromHtml,
  OUTPUT_CHANNEL_MAX_LINES,
  OUTPUT_CHANNEL_MAX_BYTES,
  OUTPUT_CHANNEL_TRUNCATION_NOTE,
} = require("../Resources/vscode-shim/window.js");
const { createNotificationHandler } = require("../Resources/vscode-shim/notifications.js");

describe("window webview bridge", () => {
  let win, stdout;

  beforeEach(() => {
    stdout = [];
    _setWriter((data) => { stdout.push(data); });
    win = createWindow();
  });

  it("registerWebviewViewProvider stores provider", () => {
    const provider = { resolveWebviewView() {} };
    const disposable = win.registerWebviewViewProvider("test.view", provider);
    assert.equal(typeof disposable.dispose, "function");
  });

  it("webview.postMessage writes to stdout", async () => {
    // Activate a provider so we have an active webview
    const provider = {
      resolveWebviewView(view, _ctx, _token) {
        // provider receives the view
      },
    };
    win.registerWebviewViewProvider("test.view", provider);
    win._activateFirstProvider();

    const webview = win._getActiveWebview();
    assert.ok(webview);

    await webview.postMessage({ type: "hello", data: 42 });

    const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.equal(parsed.type, "webview_message");
    assert.deepEqual(parsed.message, { type: "hello", data: 42 });
  });

  it("answers the extension's frame-probe with false, so it starts no CLI ahead of the page", async () => {
    win.registerWebviewViewProvider("test.view", { resolveWebviewView() {} });
    win._activateFirstProvider();
    const webview = win._getActiveWebview();
    const before = stdout.length;
    assert.equal(await webview.postMessage({ type: "frame-probe" }), false);
    assert.equal(stdout.length, before);
    assert.equal(await webview.postMessage({ type: "hello" }), true);
  });

  it("reports a focused, active window state, which CC 2.1.332 destructures on every init", () => {
    assert.deepEqual(win.state, { focused: true, active: true });
  });

  // VS Code never reports zero editor groups. 2.1.334's activate waits up to
  // 60s on onDidChangeTabGroups when `all` is empty. The events must not fire
  // on subscribe: a synthetic change runs the extension's unlock and ribbon
  // listeners against this empty group.
  it("reports one empty editor group, the same object as the active group", async () => {
    const groups = win.tabGroups;
    assert.equal(win.tabGroups, groups);
    assert.equal(groups.all.length, 1);
    const group = groups.all[0];
    assert.equal(group, groups.activeTabGroup);
    assert.equal(group.isActive, true);
    assert.equal(group.viewColumn, ViewColumn.One);
    assert.equal(group.activeTab, undefined);
    assert.deepEqual([...group.tabs], []);
    let tabsFired = 0;
    let groupsFired = 0;
    const tabsSub = groups.onDidChangeTabs(() => { tabsFired += 1; });
    const groupsSub = groups.onDidChangeTabGroups(() => { groupsFired += 1; });
    assert.equal(tabsFired, 0);
    assert.equal(groupsFired, 0);
    tabsSub.dispose();
    groupsSub.dispose();
    assert.equal(await groups.close(group, true), false);
    assert.equal(groups.all.length, 1);
    assert.equal(groups.all[0].tabs.length, 0);
  });

  it("the sidebar view has no panel-only members", () => {
    let resolved;
    win.registerWebviewViewProvider("test.view", { resolveWebviewView(view) { resolved = view; } });
    win._activateFirstProvider();
    assert.ok(resolved);
    assert.equal(resolved.reveal, undefined);
    assert.equal(resolved.dispose, undefined);
    assert.equal(resolved.viewColumn, undefined);
  });

  it("a picture panel's reveal and dispose do not throw, and dispose fires once", () => {
    const panel = win.createWebviewPanel(
      "claudePicture",
      "diagram",
      { viewColumn: ViewColumn.Active, preserveFocus: true },
    );
    assert.equal(panel.title, "diagram");
    assert.equal(panel.viewColumn, ViewColumn.Active);
    let disposed = 0;
    panel.onDidDispose(() => { disposed += 1; });
    panel.reveal(panel.viewColumn, true);
    panel.dispose();
    panel.dispose();
    assert.equal(disposed, 1);
    assert.equal(panel.visible, false);
  });

  it("webview.onDidReceiveMessage fires from _handleWebviewMessage", () => {
    const provider = {
      resolveWebviewView(_view, _ctx, _token) {},
    };
    win.registerWebviewViewProvider("test.view", provider);
    win._activateFirstProvider();

    const received = [];
    const webview = win._getActiveWebview();
    webview.onDidReceiveMessage((msg) => received.push(msg));

    win._handleWebviewMessage({ action: "click" });
    win._handleWebviewMessage({ action: "type" });

    assert.equal(received.length, 2);
    assert.deepEqual(received[0], { action: "click" });
    assert.deepEqual(received[1], { action: "type" });
  });

  // The shape of Claude Code 2.1.333's getHtmlForWebview. The comment mentions
  // index.css in BOTH documents; only the link and the body tag decide.
  const classicHtml = `<!DOCTYPE html>
      <head>
        <link href="vscode-webview://ext/webview/index.css" rel="stylesheet">
      </head>
      <body>
        <!-- Body is a flex container (webview/index.css) -->
        <script>const quoted = '<body data-look="new">';</script>
      </body>`;
  const newHtml = `<!DOCTYPE html>
      <head>
        <link href="vscode-webview://ext/webview/newLook.css" rel="stylesheet">
      </head>
      <body data-look="new">
        <!-- Body is a flex container (webview/index.css) -->
      </body>`;

  it("webviewLookFromHtml reads the host document, not a comment or a quoted tag", () => {
    assert.equal(webviewLookFromHtml(classicHtml), "classic");
    assert.equal(webviewLookFromHtml(newHtml), "new");
    assert.equal(webviewLookFromHtml(`<body><link href="webview/newLook.css?v=1" rel="stylesheet"></body>`), "new");
    assert.equal(webviewLookFromHtml(`<body data-look='new'></body>`), "new");
    assert.equal(webviewLookFromHtml(`<body><link href="webview/notnewLook.css" rel="stylesheet"></body>`), "classic");
    assert.equal(webviewLookFromHtml(""), "classic");
  });

  it("the sidebar webview reports the host's look once", () => {
    win.registerWebviewViewProvider("claude.sidebar", {
      resolveWebviewView(view) {
        view.webview.html = newHtml;
        view.webview.html = newHtml;
      },
    });
    win._activateFirstProvider();
    const looks = stdout.map((line) => JSON.parse(line)).filter((m) => m.type === "webview_look");
    assert.deepEqual(looks, [{ type: "webview_look", look: "new" }]);
  });

  it("a secondary panel's html does not report a look", () => {
    const panel = win.createWebviewPanel("plan");
    panel.webview.html = newHtml;
    win.registerWebviewViewProvider("claude.sidebar", {
      resolveWebviewView(view) {
        view.webview.html = classicHtml;
      },
    });
    win._activateFirstProvider();
    const looks = stdout.map((line) => JSON.parse(line)).filter((m) => m.type === "webview_look");
    assert.deepEqual(looks, [{ type: "webview_look", look: "classic" }]);
  });

  it("changing the sidebar document reports the new look", () => {
    let webview;
    win.registerWebviewViewProvider("claude.sidebar", {
      resolveWebviewView(view) {
        webview = view.webview;
        view.webview.html = classicHtml;
      },
    });
    win._activateFirstProvider();
    webview.html = newHtml;
    const looks = stdout.map((line) => JSON.parse(line)).filter((m) => m.type === "webview_look");
    assert.deepEqual(looks, [
      { type: "webview_look", look: "classic" },
      { type: "webview_look", look: "new" },
    ]);
  });

  it("webview.asWebviewUri returns uri unchanged", () => {
    win.registerWebviewViewProvider("test.view", { resolveWebviewView() {} });
    win._activateFirstProvider();

    const webview = win._getActiveWebview();
    const uri = Uri.file("/some/path");
    assert.equal(webview.asWebviewUri(uri), uri);
  });

  it("showTextDocument writes show_document to stdout", async () => {
    const doc = {
      getText() { return "console.log('hello');"; },
      fileName: "/test/file.js",
      languageId: "javascript",
    };

    await win.showTextDocument(doc);

    const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.equal(parsed.type, "show_document");
    assert.equal(parsed.content, "console.log('hello');");
    assert.equal(parsed.fileName, "/test/file.js");
    assert.equal(parsed.languageId, "javascript");
  });

  it("showTextDocument of a file Uri reads the file and returns an editor", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "canopy-show-"));
    try {
      const file = path.join(dir, "settings.json");
      fs.writeFileSync(file, '{ "model": "opus" }\n');
      const editor = await win.showTextDocument(Uri.file(file), { preview: false });
      const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
      assert.equal(parsed.type, "show_document");
      assert.equal(parsed.content, '{ "model": "opus" }\n');
      assert.equal(parsed.fileName, Uri.file(file).fsPath);
      assert.equal(parsed.languageId, "json");
      assert.equal(editor.document.getText(), parsed.content);
      assert.equal(typeof editor.revealRange, "function");
      editor.revealRange({}, 0);
      editor.selection = { line: 1 };
      assert.deepEqual(editor.selection, { line: 1 });
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("showTextDocument of a missing file rejects and writes nothing", async () => {
    const missing = path.join(os.tmpdir(), `canopy-missing-${process.pid}.json`);
    fs.rmSync(missing, { force: true });
    await assert.rejects(win.showTextDocument(Uri.file(missing)), (err) => err.code === "ENOENT");
    assert.equal(stdout.length, 0);
    assert.equal(fs.existsSync(missing), false);
  });

  it("showTextDocument of a non-file Uri stays an empty untitled document", async () => {
    const uri = Uri.from({ scheme: "untitled", path: "/tmp/not-a-file" });
    const editor = await win.showTextDocument(uri);
    const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.equal(parsed.type, "show_document");
    assert.equal(parsed.content, "");
    assert.equal(parsed.fileName, "untitled");
    assert.equal(parsed.languageId, "plaintext");
    assert.deepEqual(editor, {});
  });

  it("showTextDocument of a binary file rejects and writes nothing", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "canopy-bin-"));
    try {
      const file = path.join(dir, "blob.bin");
      fs.writeFileSync(file, Buffer.from([0x89, 0x00, 0x50]));
      await assert.rejects(win.showTextDocument(Uri.file(file)), (err) => err.code === "EUTF8");
      assert.equal(stdout.length, 0);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("showTextDocument cuts a file at the inline cap without splitting a surrogate", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "canopy-big-"));
    try {
      const prefix = "a".repeat(SHOW_DOCUMENT_MAX_BYTES - 3);
      const file = path.join(dir, "big.txt");
      fs.writeFileSync(file, prefix + "👍");
      const editor = await win.showTextDocument(Uri.file(file));
      const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
      const expected = prefix + SHOW_DOCUMENT_TRUNCATION_NOTE;
      assert.equal(parsed.type, "show_document");
      assert.equal(parsed.content, expected);
      assert.equal(editor.document.getText(), expected);
      assert.equal(parsed.content.includes("👍"), false);
      assert.equal(parsed.content.includes("\uD83D"), false);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it("createTerminal writes open_terminal to stdout", () => {
    const term = win.createTerminal({ name: "my-term" });

    const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.deepEqual(parsed, { type: "open_terminal", name: "my-term" });
    assert.equal(term.name, "my-term");
    assert.equal(typeof term.dispose, "function");
  });

  // Claude Code 2.1.330 openAutoModeSetup. Reverting the shellPath branch in
  // createTerminal (name-only open_terminal, no shellCommand) fails this.
  it("createTerminal with shellPath runs that binary, cwd and env", () => {
    const term = win.createTerminal({
      name: "Claude Code",
      iconPath: { fsPath: "/ext/resources/claude-logo.svg" },
      shellPath: "/usr/local/bin/claude",
      shellArgs: ["--permission-mode", "auto", "--strict-mcp-config", "--no-chrome", "/auto-mode-setup"],
      cwd: "/Users/me/proj",
      isTransient: true,
      hideFromUser: true,
      env: {
        NoDefaultCurrentDirectoryInExePath: "1",
        DISABLE_AUTOUPDATER: "1",
        CLAUDE_CODE_AUTOUPDATER_DISABLED_BY_HOST: "1",
        CLAUDE_CONFIG_DIR: "/Users/me/.claude-accounts/work",
      },
    });

    assert.equal(stdout.length, 1);
    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.equal(parsed.type, "open_terminal");
    assert.equal(parsed.name, "Claude Code");
    assert.equal(parsed.shellPath, "/usr/local/bin/claude");
    assert.deepEqual(parsed.shellArgs, [
      "--permission-mode", "auto", "--strict-mcp-config", "--no-chrome", "/auto-mode-setup",
    ]);
    assert.equal(parsed.cwd, "/Users/me/proj");
    assert.equal(parsed.env.CLAUDE_CONFIG_DIR, "/Users/me/.claude-accounts/work");
    assert.equal(
      parsed.shellCommand,
      "cd '/Users/me/proj' && /usr/bin/env" +
        " 'CLAUDE_CODE_AUTOUPDATER_DISABLED_BY_HOST=1'" +
        " 'CLAUDE_CONFIG_DIR=/Users/me/.claude-accounts/work'" +
        " 'DISABLE_AUTOUPDATER=1'" +
        " 'NoDefaultCurrentDirectoryInExePath=1'" +
        " '/usr/local/bin/claude'" +
        " '--permission-mode' 'auto' '--strict-mcp-config' '--no-chrome' '/auto-mode-setup'",
    );
    assert.equal(parsed.shellCommand.includes("\n"), false);
    term.show();
    assert.equal(stdout.length, 1, "show() must not open a second terminal");
    assert.equal(term.name, "Claude Code");
  });

  it("createTerminal quotes shell metacharacters and unsets null env", () => {
    win.createTerminal({
      name: "Claude Code",
      shellPath: "/opt/claude's bin/claude",
      shellArgs: ["say \"hi\"", "a'b"],
      cwd: "/Users/me/it's a dir",
      env: { FOO: "bar'baz", DISABLE_TELEMETRY: null, ZZ: "1" },
    });

    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.equal(parsed.env.DISABLE_TELEMETRY, null);
    assert.equal(
      parsed.shellCommand,
      "cd '/Users/me/it'\\''s a dir' && /usr/bin/env" +
        " -u 'DISABLE_TELEMETRY'" +
        " 'FOO=bar'\\''baz'" +
        " 'ZZ=1'" +
        " '/opt/claude'\\''s bin/claude'" +
        " 'say \"hi\"' 'a'\\''b'",
    );
  });

  it("createTerminal throws and writes nothing for a shellPath it cannot host", () => {
    const bad = [
      { shellPath: "/bin/claude\n--flag", cwd: "/tmp" },
      { shellPath: "", cwd: "/tmp" },
      { shellPath: "/bin/claude", cwd: "/tmp\n/etc" },
      { shellPath: "/bin/claude", shellArgs: ["ok", 1], cwd: "/tmp" },
      { shellPath: "/bin/claude", cwd: "/tmp", env: { "BAD-KEY": "1" } },
      { shellPath: "/bin/claude", cwd: "/tmp", env: { OK: "a\nb" } },
      { shellPath: "/bin/claude", shellArgs: ["\\", ";touch /tmp/pwn;#"], cwd: "/tmp" },
      { shellPath: "/bin/claude", cwd: "/tmp/evil\\" },
      { shellPath: "/bin/claude\r", cwd: "/tmp" },
      { shellPath: "/bin/claude\0", cwd: "/tmp" },
      { shellPath: "/bin/claude", shellArgs: ["a\nb"], cwd: "/tmp" },
      { shellPath: "/bin/claude", cwd: "" },
      { shellPath: "/bin/claude", cwd: "/tmp", env: null },
      { shellPath: "/bin/claude", cwd: "/tmp", env: [] },
      { shellPath: "/bin/claude", cwd: "/tmp", env: { X: 1 } },
      { shellPath: "/bin/claude", cwd: "/tmp", env: { OK: "a\\" } },
      { shellPath: "/bin/claude" },
    ];
    for (const opts of bad) {
      assert.throws(() => win.createTerminal(opts), (err) => err.code === "CanopyTerminalUnsupported", JSON.stringify(opts));
    }
    assert.equal(stdout.length, 0);
  });

  it("createTerminal without shellPath stays name-only and does not throw", () => {
    const term = win.createTerminal({
      name: "Claude Code",
      cwd: "/tmp/proj",
      env: { PATH: "/usr/bin", HOME: "/Users/me" },
      strictEnv: true,
      isTransient: true,
      location: { viewColumn: 1 },
    });
    term.show();
    term.sendText("tmux attach");

    assert.equal(stdout.length, 1);
    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.deepEqual(parsed, { type: "open_terminal", name: "Claude Code" });
  });

  it("createTerminal with shellPath refuses an SSH remote session", () => {
    const prev = process.env.CANOPY_SSH_HOST;
    process.env.CANOPY_SSH_HOST = "box.local";
    try {
      assert.throws(
        () => win.createTerminal({
          shellPath: "/usr/bin/claude",
          shellArgs: ["/auto-mode-setup"],
          cwd: "/remote/proj",
        }),
        (err) => err.code === "CanopyTerminalUnsupported" && /SSH remote/.test(err.message),
      );
      assert.equal(stdout.length, 0);
    } finally {
      if (prev === undefined) delete process.env.CANOPY_SSH_HOST;
      else process.env.CANOPY_SSH_HOST = prev;
    }
  });
});

describe("output channel", () => {
  let win, stdout, stderr, restore;

  beforeEach(() => {
    stdout = [];
    stderr = [];
    _setWriter((data) => { stdout.push(data); });
    restore = captureStderr((chunk) => { stderr.push(chunk); });
    win = createWindow();
  });

  afterEach(() => {
    restore();
  });

  function lastDocument() {
    assert.ok(stdout.length > 0);
    return JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
  }

  it("show() opens appended text as show_document and does not write until then", () => {
    const ch = win.createOutputChannel("build");
    ch.append("hel");
    ch.appendLine("lo");
    ch.appendLine("");
    ch.append("no-nl");
    assert.equal(stdout.length, 0);

    ch.show(true);
    ch.show(1, true);

    assert.equal(stdout.length, 2);
    const doc = lastDocument();
    assert.equal(doc.type, "show_document");
    assert.equal(doc.fileName, "build");
    assert.equal(doc.languageId, "plaintext");
    assert.equal(doc.content, "hello\n\nno-nl");
    assert.equal(stderr.join(""), doc.content);
    assert.equal(JSON.parse(stdout[0].replace(/\n$/, "")).content, doc.content);
  });

  it("log methods, append, and appendLine share one transcript with stderr", () => {
    const ch = win.createOutputChannel("Claude Code", { log: true });
    ch.trace("t");
    ch.debug("d", 2);
    ch.info("i");
    ch.warn("w");
    ch.error("e");
    ch.append("x");
    ch.appendLine("y");
    ch.show();

    const expected =
      "[Claude Code] TRACE: t\n" +
      "[Claude Code] DEBUG: d 2\n" +
      "[Claude Code] INFO: i\n" +
      "[Claude Code] WARN: w\n" +
      "[Claude Code] ERROR: e\n" +
      "xy\n";
    const doc = lastDocument();
    assert.equal(doc.fileName, "Claude Code");
    assert.equal(doc.content, expected);
    assert.equal(stderr.join(""), expected);
    assert.equal(ch.logLevel, 1); // Trace: CC 2.1.335+ keeps every level
  });

  it("replace swaps the document and clear empties it, without erasing stderr", () => {
    const ch = win.createOutputChannel("Claude Code", { log: true });
    ch.info("old");
    ch.replace("replaced");
    ch.show();
    assert.equal(lastDocument().content, "replaced");
    assert.equal(stderr.join(""), "[Claude Code] INFO: old\nreplaced");

    const written = stderr.length;
    ch.clear();
    assert.equal(stderr.length, written);
    ch.show();
    assert.equal(lastDocument().content, "");

    ch.appendLine("after");
    ch.show();
    assert.equal(lastDocument().content, "after\n");
    assert.equal(stderr.join(""), "[Claude Code] INFO: old\nreplacedafter\n");
  });

  it("keeps a separate transcript per channel", () => {
    const a = win.createOutputChannel("A");
    const b = win.createOutputChannel("B", { log: true });
    a.appendLine("from-a");
    b.info("from-b");
    a.show();
    b.show();

    const docs = stdout.map((line) => JSON.parse(line.replace(/\n$/, "")));
    assert.deepEqual(
      docs.map((doc) => [doc.fileName, doc.content]),
      [["A", "from-a\n"], ["B", "[B] INFO: from-b\n"]],
    );
  });

  it("keeps only the most recent lines and says when older ones were dropped", () => {
    const ch = win.createOutputChannel("Claude Code", { log: true });
    const total = OUTPUT_CHANNEL_MAX_LINES + 5;
    for (let i = 0; i < total; i++) ch.appendLine(`L${i}`);
    ch.show();

    const doc = lastDocument();
    const firstKept = total - OUTPUT_CHANNEL_MAX_LINES;
    assert.ok(doc.content.startsWith(`${OUTPUT_CHANNEL_TRUNCATION_NOTE}\n`));
    assert.equal(doc.content.includes("L0\n"), false);
    assert.equal(doc.content.includes(`L${firstKept - 1}\n`), false);
    assert.ok(doc.content.includes(`L${firstKept}\n`));
    assert.ok(doc.content.endsWith(`L${total - 1}\n`));
    const body = doc.content.slice(OUTPUT_CHANNEL_TRUNCATION_NOTE.length + 1);
    assert.equal(body.split("\n").length, OUTPUT_CHANNEL_MAX_LINES + 1);
    assert.ok(stderr.join("").includes("L0\n"));

    ch.replace("only");
    ch.show();
    assert.equal(lastDocument().content, "only");
  });

  it("drops the oldest lines once the buffered bytes pass the cap", () => {
    const ch = win.createOutputChannel("Claude Code");
    const bulk = "y".repeat(Math.floor(OUTPUT_CHANNEL_MAX_BYTES / 2) + 1);
    ch.appendLine(`FIRST${bulk}`);
    ch.appendLine(`SECOND${bulk}`);
    ch.appendLine("THIRD-tail");
    ch.show();

    const doc = lastDocument();
    const body = doc.content.startsWith(`${OUTPUT_CHANNEL_TRUNCATION_NOTE}\n`)
      ? doc.content.slice(OUTPUT_CHANNEL_TRUNCATION_NOTE.length + 1)
      : doc.content;
    assert.equal(doc.content.includes("FIRST"), false);
    assert.ok(doc.content.includes("SECOND"));
    assert.ok(doc.content.includes("THIRD-tail\n"));
    assert.ok(Buffer.byteLength(body) <= OUTPUT_CHANNEL_MAX_BYTES);
    assert.ok(stderr.join("").includes("FIRST"));
  });

  it("splits one write that holds several lines", () => {
    const ch = win.createOutputChannel("Claude Code");
    ch.append("a\nb\nc\n");
    ch.show();
    assert.equal(lastDocument().content, "a\nb\nc\n");
  });

  it("clear() forgets that older lines were dropped", () => {
    const ch = win.createOutputChannel("Claude Code");
    for (let i = 0; i <= OUTPUT_CHANNEL_MAX_LINES; i++) ch.appendLine(`L${i}`);
    ch.clear();
    ch.appendLine("x");
    ch.show();
    assert.equal(lastDocument().content, "x\n");
  });

  it("keeps the tail of a single complete line larger than the cap", () => {
    const ch = win.createOutputChannel("Claude Code");
    ch.appendLine("before");
    ch.appendLine("x".repeat(OUTPUT_CHANNEL_MAX_BYTES + 10) + "END");
    ch.show();
    const doc = lastDocument();
    assert.ok(doc.content.startsWith(`${OUTPUT_CHANNEL_TRUNCATION_NOTE}\nxxx`));
    assert.ok(doc.content.endsWith("END\n"));
    const body = doc.content.slice(OUTPUT_CHANNEL_TRUNCATION_NOTE.length + 1);
    assert.equal(Buffer.byteLength(body), OUTPUT_CHANNEL_MAX_BYTES);

    ch.appendLine("next");
    ch.show();
    assert.equal(lastDocument().content, `${OUTPUT_CHANNEL_TRUNCATION_NOTE}\nnext\n`);
  });

  it("drops a short line whole, not cut, when the incomplete tail fills the cap", () => {
    const ch = win.createOutputChannel("Claude Code");
    ch.append("status: ok\n" + "z".repeat(OUTPUT_CHANNEL_MAX_BYTES - 4));
    ch.show();
    assert.equal(
      lastDocument().content,
      `${OUTPUT_CHANNEL_TRUNCATION_NOTE}\n${"z".repeat(OUTPUT_CHANNEL_MAX_BYTES - 4)}`,
    );
  });

  it("keeps a valid UTF-8 tail when one write is larger than the cap", () => {
    assert.equal(OUTPUT_CHANNEL_MAX_BYTES % 4, 0);
    const emoji = "😀";
    // One byte over the cap, aligned so the longest raw suffix starts on the
    // trailing half of an emoji. See tailUtf8.
    const huge = emoji.repeat(OUTPUT_CHANNEL_MAX_BYTES / 4) + "Z";
    const ch = win.createOutputChannel("Claude Code");
    ch.append(huge);
    ch.show();

    const doc = lastDocument();
    assert.ok(doc.content.startsWith(`${OUTPUT_CHANNEL_TRUNCATION_NOTE}\n`));
    const body = doc.content.slice(OUTPUT_CHANNEL_TRUNCATION_NOTE.length + 1);
    assert.equal(body.startsWith(emoji), true);
    assert.equal(body.endsWith("Z"), true);
    assert.ok(Buffer.byteLength(body) <= OUTPUT_CHANNEL_MAX_BYTES);
    const head = body.charCodeAt(0);
    assert.ok(head < 0xDC00 || head > 0xDFFF);
    assert.ok(stderr.join("").startsWith(emoji));
  });
});

describe("notifications", () => {
  let handler, stdout;

  beforeEach(() => {
    stdout = [];
    _setWriter((data) => { stdout.push(data); });
    handler = createNotificationHandler();
  });

  it("show writes show_notification to stdout", () => {
    handler.show("info", "Hello world", "OK", "Cancel");

    assert.equal(stdout.length, 1);
    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.equal(parsed.type, "show_notification");
    assert.equal(parsed.severity, "info");
    assert.equal(parsed.message, "Hello world");
    assert.deepEqual(parsed.buttons, ["OK", "Cancel"]);
    assert.ok(parsed.requestId);
  });

  it("show carries MessageOptions.detail and keeps option objects out of buttons", () => {
    handler.show("warning", "Trust this folder?", { modal: true, detail: "/Users/me/project" }, "No", "Yes");

    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.equal(parsed.detail, "/Users/me/project");
    assert.deepEqual(parsed.buttons, ["No", "Yes"]);
  });

  it("show does not read a MessageItem as MessageOptions", () => {
    handler.show("info", "Reload?", { title: "Reload", detail: "item, not options" });

    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.equal("detail" in parsed, false);
  });

  it("show omits detail when no options carry one", () => {
    handler.show("info", "Hello", { modal: true }, "OK");

    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));
    assert.equal("detail" in parsed, false);
  });

  it("handleResponse resolves the promise", async () => {
    // Grab the requestId from stdout
    const promise = handler.show("error", "Fail?", "Retry", "Abort");
    const parsed = JSON.parse(stdout[0].replace(/\n$/, ""));

    handler.handleResponse(parsed.requestId, "Retry");

    const result = await promise;
    assert.equal(result, "Retry");
  });

  it("rejectAll resolves all pending as undefined", async () => {
    const p1 = handler.show("info", "msg1", "OK");
    const p2 = handler.show("warning", "msg2", "Yes");

    handler.rejectAll();

    const [r1, r2] = await Promise.all([p1, p2]);
    assert.equal(r1, undefined);
    assert.equal(r2, undefined);
  });
});

// ===========================================================================
// env.js tests
// ===========================================================================
const { createEnv, isTelemetryEnabledFromConfiguration } = require("../Resources/vscode-shim/env.js");

describe("env", () => {
  let tmpDir;

  beforeEach(() => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "canopy-env-test-"));
  });

  it("has appName as Visual Studio Code", () => {
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    assert.equal(env.appName, "Visual Studio Code");
  });

  it("machineId persists to file", () => {
    const machineIdPath = path.join(tmpDir, "machineId");
    const env1 = createEnv({ machineIdPath });
    assert.ok(env1.machineId);
    assert.ok(fs.existsSync(machineIdPath));

    // Second call reads from file — same machineId
    const env2 = createEnv({ machineIdPath });
    assert.equal(env2.machineId, env1.machineId);
  });

  it("sessionId is a UUID", () => {
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    // UUID v4 format: 8-4-4-4-12 hex chars
    assert.match(env.sessionId, /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
  });

  it("openExternal writes open_url to stdout", async () => {
    const stdout = [];
    _setWriter((data) => { stdout.push(data); });

    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    const result = await env.openExternal("https://example.com");

    assert.equal(result, true);
    const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.equal(parsed.type, "open_url");
    assert.equal(parsed.url, "https://example.com");
  });

  it("openExternal handles Uri objects", async () => {
    const stdout = [];
    _setWriter((data) => { stdout.push(data); });

    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    const uri = Uri.parse("https://example.com/path");
    await env.openExternal(uri);

    const parsed = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.equal(parsed.url, "https://example.com/path");
  });

  it("machineId creates parent directory if needed", () => {
    const machineIdPath = path.join(tmpDir, "sub", "dir", "machineId");
    const env = createEnv({ machineIdPath });
    assert.ok(env.machineId);
    assert.ok(fs.existsSync(machineIdPath));
  });

  it("clipboard readText returns empty string", async () => {
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    const text = await env.clipboard.readText();
    assert.equal(text, "");
  });

  it("has expected properties", () => {
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    assert.equal(env.uiKind, 1);
    assert.equal(env.language, "en");
    assert.equal(env.appRoot, "");
    assert.equal(typeof env.shell, "string");
    // Omitted flag is VS Code's default: telemetry on. undefined is falsy
    // and would make CC 2.1.311 set DISABLE_TELEMETRY.
    assert.equal(env.isTelemetryEnabled, true);
  });

  it("isTelemetryEnabled can be turned off", () => {
    const env = createEnv({
      machineIdPath: path.join(tmpDir, "machineId"),
      isTelemetryEnabled: false,
    });
    assert.equal(env.isTelemetryEnabled, false);
  });

  it("onDidChangeTelemetryEnabled returns a disposable and does not fire on subscribe", () => {
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    let calls = 0;
    const sub = env.onDidChangeTelemetryEnabled(() => { calls += 1; });
    assert.equal(calls, 0);
    assert.equal(typeof sub.dispose, "function");
    sub.dispose();
    sub.dispose();
  });

  // CC 2.1.334's activate maps this with the two workspace events and calls
  // each one. A missing function throws after the editor-group wait.
  it("onDidChangeShell returns a disposable and does not fire on subscribe", () => {
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    let calls = 0;
    const sub = env.onDidChangeShell(() => { calls += 1; });
    assert.equal(calls, 0);
    assert.equal(typeof sub.dispose, "function");
    sub.dispose();
    sub.dispose();
  });

  it("subscribes the way 2.1.334 activate does, once an editor group exists", () => {
    const win = createWindow();
    assert.ok(win.tabGroups.all.length > 0);
    const env = createEnv({ machineIdPath: path.join(tmpDir, "machineId") });
    const workspace = createWorkspace({
      cwd: tmpDir,
      settingsPath: path.join(tmpDir, "settings.json"),
      extensionPackageJson: {},
    });
    let calls = 0;
    const subs = [
      workspace.onDidChangeConfiguration,
      workspace.onDidChangeWorkspaceFolders,
      env.onDidChangeShell,
    ].map((subscribe) => subscribe(() => { calls += 1; }));
    assert.equal(calls, 0);
    assert.equal(subs.length, 3);
    for (const sub of subs) sub.dispose();
  });
});

describe("isTelemetryEnabledFromConfiguration", () => {
  function getFrom(settings) {
    return (key) => (Object.prototype.hasOwnProperty.call(settings, key) ? settings[key] : undefined);
  }

  it("matches VS Code: usage only, default all, legacy false forces off", () => {
    const enabled = (settings) => isTelemetryEnabledFromConfiguration(getFrom(settings));
    assert.equal(enabled({}), true);
    assert.equal(enabled({ "telemetry.telemetryLevel": "all" }), true);
    assert.equal(enabled({ "telemetry.telemetryLevel": "error" }), false);
    assert.equal(enabled({ "telemetry.telemetryLevel": "crash" }), false);
    assert.equal(enabled({ "telemetry.telemetryLevel": "off" }), false);
    assert.equal(enabled({ "telemetry.telemetryLevel": "nope" }), false);
    assert.equal(enabled({ "telemetry.telemetryLevel": null }), true);
    // Legacy booleans win over an explicit "all".
    assert.equal(enabled({
      "telemetry.telemetryLevel": "all",
      "telemetry.enableTelemetry": false,
    }), false);
    assert.equal(enabled({
      "telemetry.telemetryLevel": "all",
      "telemetry.enableCrashReporter": false,
    }), false);
    // Only an explicit false forces off. A string or true leaves the level in charge.
    assert.equal(enabled({
      "telemetry.telemetryLevel": "all",
      "telemetry.enableTelemetry": "false",
    }), true);
    assert.equal(enabled({ "telemetry.enableTelemetry": true }), true);
  });
});

// ===========================================================================
// stubs.js tests
// ===========================================================================
const { assembleVscodeModule } = require("../Resources/vscode-shim/stubs.js");

describe("assembleVscodeModule", () => {
  it("exposes ExtensionMode with VSCode's values (#277)", () => {
    const vscode = assembleVscodeModule({ window: {}, workspace: {}, commands: {}, env: {} });
    assert.deepEqual(
      { Production: vscode.ExtensionMode?.Production, Development: vscode.ExtensionMode?.Development, Test: vscode.ExtensionMode?.Test },
      { Production: 1, Development: 2, Test: 3 },
    );
  });

  it("every TabInput the extension tests with instanceof is a class (CC 2.1.339)", () => {
    const vscode = assembleVscodeModule({ window: {}, workspace: {}, commands: {}, env: {} });
    for (const name of ["TabInputText", "TabInputTextDiff", "TabInputWebview", "TabInputCustom",
      "TabInputNotebook", "TabInputNotebookDiff", "TabInputTerminal"]) {
      assert.equal({} instanceof vscode[name], false, name);
    }
  });

  it("warns once when a namespace is missing a member", () => {
    const stdout = [];
    const stderr = [];
    _setWriter((data) => { stdout.push(data); });
    const restore = captureStderr((chunk) => { stderr.push(chunk); });
    try {
      const vscode = assembleVscodeModule({
        window: {},
        workspace: {},
        commands: {},
        env: { shell: "/bin/zsh" },
      });
      assert.equal(vscode.env.shell, "/bin/zsh");
      assert.equal(vscode.env.onDidChangeShell, undefined);
      assert.equal(vscode.env.onDidChangeShell, undefined);
      const warnings = stderr.filter((line) => line.includes("Unknown vscode API accessed: vscode.env.onDidChangeShell"));
      assert.equal(warnings.length, 1);
      assert.equal(stdout.filter((line) => line.includes("vscode.env.onDidChangeShell")).length, 1);
      // A prototype method is not a vscode API.
      assert.equal(typeof vscode.env.toString, "function");
      assert.equal(stderr.filter((line) => line.includes("vscode.env.toString")).length, 0);
    } finally {
      restore();
    }
  });

  it("does not warn on a member a namespace inherits", () => {
    const stderr = [];
    const restore = captureStderr((chunk) => { stderr.push(chunk); });
    try {
      const vscode = assembleVscodeModule({
        window: {},
        workspace: {},
        commands: {},
        env: Object.create({ inherited: 1 }),
      });
      assert.equal(vscode.env.inherited, 1);
      assert.equal(stderr.filter((line) => line.includes("vscode.env.inherited")).length, 0);
    } finally {
      restore();
    }
  });

  it("exposes the types Claude Code 2.1.336 constructs", () => {
    const vscode = assembleVscodeModule({ window: {}, workspace: {}, commands: {}, env: {} });
    const readonly = new vscode.MarkdownString("This is a copy for review. To edit the file, use Open File.");
    assert.equal(readonly.value, "This is a copy for review. To edit the file, use Open File.");
    const source = new vscode.CancellationTokenSource();
    assert.equal(source.token.isCancellationRequested, false);
    source.cancel();
    assert.equal(source.token.isCancellationRequested, true);
    source.dispose();
    assert.equal(vscode.CommentMode.Preview, 1);
    assert.equal(vscode.LogLevel.Info, 3);
    assert.equal(vscode.LogLevel.Debug, 2);
    const removed = vscode.NotebookEdit.deleteCells(new vscode.NotebookRange(0, 1));
    assert.equal(removed.index, 0);
    assert.deepEqual(removed.cells, []);
    assert.equal(typeof vscode.Disposable.from, "function");
  });

  it("lets the extension register a Quick Fix provider (2.1.331 does it in activate)", () => {
    const vscode = assembleVscodeModule({ window: {}, workspace: {}, commands: {}, env: {} });
    const registration = vscode.languages.registerCodeActionsProvider(
      "*",
      { provideCodeActions: () => [] },
      { providedCodeActionKinds: [vscode.CodeActionKind.QuickFix] },
    );
    assert.equal(typeof registration.dispose, "function");
    assert.equal(vscode.CodeActionKind.QuickFix.value, "quickfix");
    assert.deepEqual(vscode.CodeActionTriggerKind, { Invoke: 1, Automatic: 2 });
  });

  it("contains all expected namespaces", () => {
    const mockWindow = { name: "window" };
    const mockWorkspace = { name: "workspace" };
    const mockCommands = { name: "commands" };
    const mockEnv = { name: "env" };

    const vscode = assembleVscodeModule({
      window: mockWindow,
      workspace: mockWorkspace,
      commands: mockCommands,
      env: mockEnv,
    });

    // Namespaces are guarded, so the extension's object is not the one passed
    // in. Own properties still pass through; dropping the guard restores
    // identity and silences a missing member.
    assert.notEqual(vscode.window, mockWindow);
    assert.equal(vscode.window.name, mockWindow.name);
    assert.notEqual(vscode.workspace, mockWorkspace);
    assert.equal(vscode.workspace.name, mockWorkspace.name);
    assert.notEqual(vscode.commands, mockCommands);
    assert.equal(vscode.commands.name, mockCommands.name);
    assert.notEqual(vscode.env, mockEnv);
    assert.equal(vscode.env.name, mockEnv.name);
    assert.equal(vscode.version, "1.100.0");
    // Types should be spread in
    assert.equal(vscode.Uri, Uri);
    assert.equal(typeof vscode.EventEmitter, "function");
    assert.equal(typeof vscode.Disposable, "function");
    // Languages and extensions stubs
    assert.ok(vscode.languages);
    assert.deepEqual(vscode.languages.getDiagnostics(), []);
    assert.ok(vscode.extensions);
    assert.equal(vscode.extensions.getExtension(), undefined);
    assert.deepEqual(vscode.extensions.all, []);
  });

  it("Proxy warns on unknown API access", () => {
    const stderrChunks = [];
    const origStderrWrite = process.stderr.write;
    process.stderr.write = (chunk) => { stderrChunks.push(chunk); return true; };

    const stdout = [];
    _setWriter((data) => { stdout.push(data); });

    const vscode = assembleVscodeModule({
      window: {},
      workspace: {},
      commands: {},
      env: {},
    });

    const result = vscode.nonExistentApi;
    process.stderr.write = origStderrWrite;

    assert.equal(result, undefined);
    assert.ok(stderrChunks.some((c) => c.includes("nonExistentApi")));
    const logMsg = JSON.parse(stdout[stdout.length - 1].replace(/\n$/, ""));
    assert.equal(logMsg.type, "log");
    assert.equal(logMsg.level, "warn");
    assert.ok(logMsg.msg.includes("nonExistentApi"));
  });

  it("Proxy returns undefined for symbol properties without warning", () => {
    const stderrChunks = [];
    const origStderrWrite = process.stderr.write;
    process.stderr.write = (chunk) => { stderrChunks.push(chunk); return true; };

    const vscode = assembleVscodeModule({
      window: {},
      workspace: {},
      commands: {},
      env: {},
    });

    const result = vscode[Symbol.iterator];
    process.stderr.write = origStderrWrite;

    assert.equal(result, undefined);
    // No warning for symbol access
    assert.equal(stderrChunks.length, 0);
  });
});

describe("keychain-login-guard", () => {
  const guard = require("../Resources/vscode-shim/keychain-login-guard.js");
  const damaged = JSON.stringify({ claudeAiOauth: { accessToken: "a", refreshToken: "r", expiresAt: 1 }, organizationUuid: "o" }) + "\n";
  const healthy = JSON.stringify({ claudeAiOauth: { accessToken: "a", scopes: ["user:inference"] } });

  it("drops claudeAiOauth when scopes is missing, keeping other keys and the trailing newline", () => {
    assert.equal(guard.sanitizeCredentialText(damaged), JSON.stringify({ organizationUuid: "o" }) + "\n");
  });

  it("leaves a healthy, non-JSON, or oauth-less payload alone", () => {
    assert.equal(guard.sanitizeCredentialText(healthy), null);
    assert.equal(guard.sanitizeCredentialText("not json"), null);
    assert.equal(guard.sanitizeCredentialText(JSON.stringify({ organizationUuid: "o" })), null);
  });

  it("matches the extension's read forms and not its writes", () => {
    assert.equal(guard.isCredentialRead(["security", "find-generic-password", "-a", "u", "-w", "-s", "Claude Code-credentials"]), true);
    assert.equal(guard.isCredentialRead(["/bin/sh", "-c", 'security find-generic-password -a "u" -w -s "Claude Code-credentials"']), true);
    assert.equal(guard.isCredentialRead(['security find-generic-password -a "u" -w -s "Claude Code-credentials"']), true);
    assert.equal(guard.isCredentialRead(["security", "add-generic-password", "-U", "-a", "u", "-s", "Claude Code-credentials", "-w", "x"]), false);
    assert.equal(guard.isCredentialRead(["security", "find-generic-password", "-a", "u", "-w", "-s", "Other"]), false);
  });

  const read = ["find-generic-password", "-a", "u", "-w", "-s", "Claude Code-credentials"];
  const cleanedText = '{"organizationUuid":"o"}\n';

  function recordingFake() {
    const seen = [];
    const rec = (name, ret) => function (...args) { seen.push({ name, self: this, args }); return ret(); };
    const fake = {
      spawnSync: rec("spawnSync", () => ({ stdout: Buffer.from(damaged), output: [null, Buffer.from(damaged), null] })),
      execFileSync: rec("execFileSync", () => damaged),
      execSync: rec("execSync", () => Buffer.from(damaged)),
      spawn: rec("spawn", () => "child"),
      execFile: rec("execFile", () => "child"),
    };
    return { fake, seen };
  }

  it("filters sync credential reads, keeping the output type and passing arguments through", () => {
    const { fake, seen } = recordingFake();
    const logs = [];
    guard.install(fake, (l) => logs.push(l));
    const opts = { env: { A: "1" }, timeout: 5 };
    const r = fake.spawnSync("security", read, opts);
    assert.ok(Buffer.isBuffer(r.stdout));
    assert.equal(r.stdout.toString(), cleanedText);
    assert.equal(r.output[1], r.stdout);
    assert.equal(seen[0].args[2], opts);
    assert.equal(seen[0].self, fake);
    const f = fake.execFileSync("security", read, opts);
    assert.equal(typeof f, "string");
    assert.equal(f, cleanedText);
    assert.equal(seen[1].args[2], opts);
    const e = fake.execSync(`security ${read.join(" ")}`, opts);
    assert.ok(Buffer.isBuffer(e));
    assert.equal(e.toString(), cleanedText);
    assert.equal(seen[2].args[1], opts);
    assert.equal(logs.length, 3);
  });

  it("leaves every non-credential sync call untouched", () => {
    const { fake } = recordingFake();
    guard.install(fake, () => assert.fail("must not log"));
    assert.equal(fake.spawnSync("git", ["status"]).stdout.toString(), damaged);
    assert.equal(fake.execFileSync("git", ["status"]), damaged);
    assert.equal(fake.execSync("git status").toString(), damaged);
  });

  it("re-routes async credential reads through the guard child and leaves others alone", () => {
    const { fake, seen } = recordingFake();
    guard.install(fake, () => {});
    const opts = { shell: true, env: { A: "1" } };
    fake.spawn("security", read, opts);
    assert.equal(seen[0].args[0], process.execPath);
    assert.equal(seen[0].args[1][1], "--filter-read");
    assert.deepEqual(JSON.parse(seen[0].args[1][2]), { file: "security", args: read, shell: true });
    assert.deepEqual(seen[0].args[2], { shell: false, env: { A: "1" } });
    const cb = () => {};
    fake.execFile("security", read, { encoding: "utf-8" }, cb);
    assert.equal(seen[1].args[0], process.execPath);
    assert.deepEqual(seen[1].args[2], { encoding: "utf-8", shell: false });
    assert.equal(seen[1].args[3], cb);
    fake.spawn("git", ["status"], opts);
    fake.execFile("git", ["status"], cb);
    assert.deepEqual(seen[2].args, ["git", ["status"], opts]);
    assert.deepEqual(seen[3].args, ["git", ["status"], cb]);
  });

  it("guard child prints the read filtered and keeps its exit status", () => {
    const { spawnSync } = require("node:child_process");
    const guardPath = require.resolve("../Resources/vscode-shim/keychain-login-guard.js");
    const script = `printf '%s' '${damaged.trim()}'; echo; exit 3`;
    const r = spawnSync(process.execPath, [guardPath, "--filter-read", JSON.stringify({ file: script, args: [], shell: true })]);
    assert.equal(r.stdout.toString(), cleanedText);
    assert.equal(r.status, 3);
    const healthyRun = spawnSync(process.execPath, [guardPath, "--filter-read", JSON.stringify({ file: "/bin/echo", args: [healthy], shell: false })]);
    assert.equal(healthyRun.stdout.toString(), healthy + "\n");
    assert.equal(healthyRun.status, 0);
  });
});
