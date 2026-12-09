'use strict';

// Since extension 2.1.340, a message of 128 KB or more reaches `webview.postMessage` as
// `{type: "from-extension", parts}`. Each part is a Uint8Array, and NDJSON cannot carry one,
// so the shim must hand Canopy the single `message` the page would have decoded.

const { test } = require('node:test');
const assert = require('node:assert');

const protocol = require('../Resources/vscode-shim/protocol.js');
const { createWindow } = require('../Resources/vscode-shim/window.js');

function bootWebview() {
    const window = createWindow();
    let webview = null;
    window.registerWebviewViewProvider('claude.chat', {
        resolveWebviewView(view) { webview = view.webview; },
    });
    window._activateFirstProvider();
    assert.ok(webview, 'provider did not receive a view');
    return webview;
}

function captureStdout(fn) {
    const lines = [];
    protocol._setWriter((data) => lines.push(data));
    try {
        fn();
    } finally {
        protocol._setWriter((data) => process.stdout.write(data));
    }
    return lines.map((line) => JSON.parse(line));
}

// The extension's own encoder (2.1.340 `T4e`/`Hte`).
const encode = (value) => new TextEncoder().encode(JSON.stringify(value));
function toParts(message, chunk) {
    if (message.type !== 'response' || message.response.type !== 'get_session_response') return [encode(message)];
    const { messages, ...head } = message.response;
    const parts = [encode({ ...message, response: head })];
    for (let i = 0; i < messages.length; i += chunk) parts.push(encode(messages.slice(i, i + chunk)));
    return parts;
}

test('a chunked get_session_response reaches Canopy as one message with every transcript entry', () => {
    const messages = Array.from({ length: 7 }, (_, i) => ({ type: 'user', uuid: `u${i}` }));
    const response = {
        type: 'response',
        requestId: 'r1',
        response: { type: 'get_session_response', sessionId: 's1', messages },
    };
    const webview = bootWebview();
    const written = captureStdout(() => {
        webview.postMessage({ type: 'from-extension', parts: toParts(response, 3) });
    });
    assert.strictEqual(written.length, 1);
    assert.strictEqual(written[0].type, 'webview_message');
    assert.deepStrictEqual(written[0].message, { type: 'from-extension', message: response });
});

test('a large message of another type reaches Canopy from its single part', () => {
    const message = { type: 'request', request: { type: 'update_state', payload: 'x'.repeat(10) } };
    const webview = bootWebview();
    const written = captureStdout(() => {
        webview.postMessage({ type: 'from-extension', parts: toParts(message, 3) });
    });
    assert.strictEqual(written.length, 1);
    assert.deepStrictEqual(written[0].message, { type: 'from-extension', message });
});
