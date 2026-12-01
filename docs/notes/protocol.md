# Webview, protocol and CLI bridge

Condensed from CLAUDE.md. Full original text: `git show 3b6a198:CLAUDE.md`.

- **Load the entry page with `loadFileURL`, never `loadHTMLString`** — local file access needs it.
- **One entry file per session (`_canopy-<OpenSession.id>.html`), keyed by session UUID, never shared** — `data-initial-session` is baked in and loads are async, so a shared file renders the wrong conversation; it must outlive the load because `reload()` re-reads it.
- **Entry files live in `webview-entries/<pid>-<uuid>/`; the writer flock-holds `<pid>-<uuid>.lock` beside it until it exits, and makes the lock first** — the folder is shared with the other build, so only the owner's quit purge, or a launch sweep that can take the lock or finds none, deletes a directory.
- **CLI flags: `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages`**; events pass to the webview as `io_message` unconverted, but the content array must become a plain string before CLI stdin.
- **Mirror `compress: "br"`: the server must refuse `Z` input** — pre-auth decompression bomb.
- **Mirror replays are fitted under `mirrorReplayMaxBytes`; both line buffers cut the connection at 16 MiB.**
- **Mirror `usage` and `images` are Mac-client-only; every option is opt-in so older clients are unaffected.**
- **Mirror resume (`since` + `channelId`) must not be used by a page with requests in flight** — their owners died with the old connection.
- **Forks and new conversations open as panes because the bridge reports `openNewInTab`** (`ConversationTabRouting`). Without it the webview forks in place; with it every new-conversation path (the header's New session button too) sends `new_conversation_tab`, which the extension would open in a panel inside the shim that nothing shows. The flag also turns on `rename_tab`, which `ShimProcess` would apply to the row, so `RemoteMirrorBridge` answers both itself. Only daemon and mirror panes opt in; SSH-remote panes and the phone still fork in place.
- **A composer prefill is `data-initial-prompt` on the entry page** (the extension's own template uses it); the webview fills the composer and does not send.
- **The entry page's stylesheet is the host's `webview.html` choice** — `attach_ok` carries `look` (`"new"` or `"classic"`) and an `html` body written with that choice (`webview/newLook.css` and `data-look="new"`, or `index.css` and no attribute). It is not sent until the host has assigned html, or reached `ready` without doing so. A Mac pane reads `look` and writes the page itself; the phone renders `html`.
- **A mirror pane learns the other Mac's folder only from the page's host state** (`defaultCwd` in `init_response` / `update_state`); `RemoteMirrorBridge.hostCwd` records it as frames pass.
- **`init_response` and `update_state` do not carry the session's Ultracode state to the pill; a page reads it via `get_applied_settings` on a `connectSnapshot` status**, which `ShimProcess` sends to late and resumed clients (`joinStatusFrames`) and, after a settings write, to every other client (`announceSettingsChange`).
