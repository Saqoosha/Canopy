# Learnings: Peer names

Condensed from CLAUDE.md. Full original text: `git show 3b6a198:CLAUDE.md`.

- **No record means "not running", not "unnamed"; a failed directory listing must return nil, not `[:]`** — an empty result blanks every chip.
- **Two `~/.claude/sessions/*.json` records can share a `sessionId`** (a SIGKILLed CLI leaves its file) — newest `startedAt` wins, a record lacking it loses.
- **SSH remote sessions correctly show no peer name** — messaging is machine-local; do not route the read over SSH.
- **Every local CLI must get `CLAUDE_CODE_SESSION_NAME`** — without it the CLI titles the session itself in the user's output style and publishes that as the peer name (`nameSource: "auto"`). Forcing `persist: false` on `generate_session_title` does not stop it. See `PeerNameStore.spawnName`.
