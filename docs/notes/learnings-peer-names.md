# Learnings: Peer names

Condensed from CLAUDE.md. Full original text: `git show 3b6a198:CLAUDE.md`.

- **No record means "not running", not "unnamed"; a failed directory listing must return nil, not `[:]`** — an empty result blanks every chip.
- **Two `~/.claude/sessions/*.json` records can share a `sessionId`** (a SIGKILLed CLI leaves its file) — newest `startedAt` wins, a record lacking it loses.
- **SSH remote sessions correctly show no peer name** — messaging is machine-local; do not route the read over SSH.
- **The CLI's generated title becomes the peer name (`nameSource: "auto"`), written in the user's output style** — `vscode-shim/peer-name.js` turns generation off per spawn, forces `persist: false` on the extension's own request, and names a resume whose transcript already holds such a title. Naming every session through `CLAUDE_CODE_SESSION_NAME` was tried first and dropped: that variable also beats a `/rename` stored in the transcript.
