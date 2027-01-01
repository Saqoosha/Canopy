# Control protocol

A local agent drives this Mac's Canopy daemon over a Unix socket. The GUI
uses the same connection. The same verbs are also reachable over the
token-authenticated Tailscale TCP listener. This page is the wire a script
needs; the server design lives in
`docs/superpowers/specs/2026-09-29-canopy-server-design.md`.

`scripts/canopyctl` is a small client for the verbs below.

## Socket

NDJSON, one JSON object per line.

Release:

```
~/Library/Application Support/Canopy/daemon-sh.saqoo.Canopy.sock
```

A Debug build uses `daemon-sh.saqoo.Canopy.debug.sock` in the same directory.
The two builds do not share a daemon. File mode is `0600`. A peer that can
open the socket is trusted; the local socket takes no token.

## Handshake

Client:

```json
{"type":"hello","protocolVersion":1}
```

`protocolVersion` is required and is `1` (`ControlProtocol.version`). An
absent version is version 0 and is refused. `client` is optional (the GUI
sends `"mac"`). `token` is only for a TCP peer; omit it on the local socket.

The server answers one line. `type` `hello_ok` means the connection is up.
`type` `hello_error` carries `message` and the socket closes. Treat any
other field on `hello_ok` as optional.

## Request and response

After `hello_ok`, the client sends requests and gets one response per `id`.

```json
{"type":"request","id":"<client-chosen>","verb":"<name>","params":{}}
```

```json
{"type":"response","id":"<same>","result":{}}
```

```json
{"type":"response","id":"<same>","error":"<message>"}
```

`id` and `verb` must be non-empty. Omitted `params` is `{}`. Some errors
also carry a stable `errorCode` to branch on (`open_session` with
`resumeSessionId`, `show_session` and `type_message`); branch on it rather than on `error`'s
wording.

A session is named by `key` (the daemon's `OpenSession` id) and/or
`sessionId` (the resume id). Both may be sent; `key` is tried first.
Prefer `key` for follow-up calls: `open_session`'s `sessionId` is a
placeholder the CLI replaces.

## Verbs

### Already on the socket

This list is partial.

`list_sessions` takes optional `limit` (default 50) and `scope` (`open`
default, or `recent`).

An open row, here and in `session_state`, may also carry:

| Field | Meaning |
|---|---|
| `attentionLine` | One line naming the oldest pending permission request or question (the first question, Bash's description or command, a file tool's file name, or the tool name), else the first line of the last turn's final message; cut at 120 characters. Absent while there is none |
| `backgroundTasks` | Running background Bash/Agent tasks. Absent while 0 |
| `stateSince` | Unix seconds when the session entered its current status group: Needs you, Working, or Idle (which includes Done · unseen) |
| `jobs` | The registered long jobs (`job_watch`), in registration order. Each: `label`, `done`, `total`, `state` (`measuring`, `running`, `stalled`, `unknown`, `done`), and while known `etaAt` (unix seconds), `stalledSince` (unix seconds), `note` (why a reading is missing), `id` (absent for the job registered without one), `uncounted` (true for a job without a probe), `startedAt` (unix seconds) and `agent` (true for a background subagent, which Canopy registers itself). Absent while no job is registered |
| `job` | One of `jobs`, for a reader that shows one: a stalled job, else the earliest `etaAt`, else one measuring or uncounted, else one whose probe fails, else a done one. Absent while no job is registered |
| `todo` | Progress through the session's todo list: `done`, `total`, and `current` (the step in progress, cut at 120 characters) while there is one. Absent without an unfinished list |

`scope: "recent"` lists past sessions, most recently active first. These are
the rows `open_session`'s `resumeSessionId` continues. Without filters it
returns the newest sessions the daemon keeps (about 50). With any filter
it reads every transcript on the Mac. The first such read takes a few
seconds; later ones reuse cached headers.
`limit` is at most 500 here. Params:

| Param | Meaning |
|---|---|
| `query` | Whitespace-separated words; every one must appear (case-insensitive) in the title, project, cwd or first prompt |
| `project` | Text the project name or cwd contains (case-insensitive) |
| `since`, `until` | Keep sessions active at some point in the period. A `yyyy-MM-dd` date (this Mac's time zone; the whole day), an ISO 8601 date-time, or Unix seconds. Anything else is an error |
| `includeOpen` | `true` also lists open sessions, with `key` and live `state` |

A row adds these fields to the `open` scope's:

| Field | Meaning |
|---|---|
| `sessionId` | The id to pass as `resumeSessionId`. Same value as `resumeId` |
| `startedAt` | Unix seconds of the transcript's first timestamped record, when it has one |
| `firstPrompt` | The first thing a person typed, when the transcript's header holds it; cut at 500 characters. Hook output, slash-command and IDE markup, and tool results are skipped |

`title` is the session's title: the name it was given or generated,
otherwise the start of its first message. Closed rows have `state`
`"closed"`, no `key`, and empty `model` / `permissionMode`.

```sh
canopyctl sessions --project ghostline --since 2026-10-01 --table
canopyctl sessions --query "VDGS layout"        # JSON, open sessions included
```

`open_session` requires `cwd`, an absolute path of a directory that exists.
Optional: `permissionMode` (a `PermissionMode` raw value; `bypassPermissions`
is refused unless the daemon's bypass gate is on), `model`, `effort`,
`worktreeBranch`, `initialPrompt`. A non-empty `initialPrompt` is submitted
as the session's first turn. When no pane is attached the daemon synthesizes
`init` then `launch_claude` on channel `canopy-headless`, so the turn runs
without a webview and a later attach still has a cached init.

`coordinator: true` starts the CLI in coordinator mode
(`CLAUDE_CODE_COORDINATOR_MODE=1`): it has only the worker tools (`Agent`,
`SendMessage`, `TaskStop`) and delegates the work. A resumed session takes
the mode its transcript recorded, so the flag is not read on resume.

`worktreeBranch` creates a worktree of `cwd` on that branch and opens the
session there. The repo's ignored files (build artifacts, `node_modules`) are
copied in first, as the launcher does, unless Settings turns that off.

The result is `{sessionId, key, cwd}`, plus `replyId` when `initialPrompt`
was given. Pass that `replyId` to `wait_turn` to wait for the first answer.
`seedWarning` is added when the ignored files could not all be copied into
the worktree, or could not be listed (then none were).

#### Continuing a session

`open_session` with `resumeSessionId` continues an existing conversation
instead of starting one: a session that was closed, or that a daemon restart
dropped. The CLI is started with `--resume`, so the model has the whole
conversation. Find the id with `list_sessions` `scope: "recent"` (each row's
`sessionId`).

The folder is the session's own, resolved the way the GUI reopens a closed
row. It handles a session that moved into a worktree, and a removed
worktree whose checkout is known. `cwd` is optional. When given, it must be
a folder the transcript is filed under. `model` and `permissionMode` default
to what the transcript last recorded; pass them to override. `effort` is not
recorded, so it uses the CLI default unless given. An inherited
`bypassPermissions` becomes this Mac's default mode while the bypass gate is
off. The account is the last one chosen for the session, else the one it began
on, else this Mac's preferred one. `worktreeBranch` cannot be combined with `resumeSessionId`.
`initialPrompt` is sent as the next turn.

The result is `{sessionId, key, cwd, alreadyOpen, permissionMode}`, plus
`model` when one is set and `replyId` when `initialPrompt` was given. If the
session is already open, nothing new is started: `alreadyOpen` is true and
`key` names the open session. `cwd`, `model`, `effort` and `permissionMode`
are not applied then (they are still parsed, so a malformed one is refused). An open session that is not
running (launch-restored, or its process exited) is restarted as itself.
An `initialPrompt` to a session that is already running goes through
`send_message`'s queue, so the result also carries that verb's `disposition`
and `ok` (`reason` when queued; `reason` and `reasonCode` when refused).

A refusal is an error response with an `errorCode` beside `error`:

| `errorCode` | Meaning |
|---|---|
| `invalid_session_id` | `resumeSessionId` is not a session id (UUID) |
| `no_transcript` | No transcript for this id on this Mac (an SSH remote session's is on the other machine) |
| `folder_missing` | The session's folder, or the given `cwd`, is gone (or the transcript names none), and no checkout was found to reopen it in |
| `cwd_mismatch` | The transcript is not filed under the given `cwd` |
| `invalid_cwd` | `cwd` is not an absolute path |
| `worktree_not_supported` | `worktreeBranch` was given |
| `invalid_permission_mode` | Unknown `permissionMode` |
| `bypass_disabled` | `bypassPermissions` was asked for while the bypass gate is off |
| `start_failed` | The session could not be started |

```sh
canopyctl sessions --project ghostline --table
canopyctl resume <sessionId> --initial-prompt "Next: …"   # same as: open --resume <sessionId>
canopyctl wait --key <key> --reply-id <replyId>
```

`stop_session` and `restart_session` take `key` and/or `sessionId`.

`subscribe` asks for `session_state` pushes. Those lines are not responses.
To wait for one event instead, use `listen` (below).

`mkdir` creates a directory (`parent`, `name`) and returns `{path}`.

### `show_session`

Local clients only. Puts a session in a new pane of the GUI on this Mac. Params: `sessionId`,
and `machineId` for a session on another Mac, which opens as a mirror pane.

A closed session is resumed, here or on that Mac. A session already in a pane gets the focus. The
app itself is not activated. The reply is
`{"shown": true}`. Failures carry `errorCode` `invalid_session_id`, `not_found` (no transcript on this
Mac, or its folder is gone) or `no_gui` (no GUI is subscribed). The daemon passes the request on
as a `show_session` frame on the GUI's subscribed connection, so for another Mac `shown` means
the GUI was told, not that the pane attached.

### `move_session`

Local clients only. Moves a running session to another folder on this Mac once nothing runs in
it. Params: `key` or `sessionId`, and `path`, an existing folder as an absolute path. A session in
a worktree or on an SSH remote is refused. A second move replaces one that has not started, and
is refused while one is under way or approved. The reply is
`{"status": "queued"}`: the move happens later. Once it has, the row's `cwd` is the folder as the
CLI resolved it (`/private/tmp/x` for `/tmp/x`), and its `moveCount` has risen. `moveCount` counts
moves since this daemon opened the session, and is absent while 0.

It takes no trust argument. For a folder the CLI does not trust yet, the daemon raises a system
alert itself, and only Move pressed there lets the move go on, so this socket cannot approve a
folder. The CLI's own trust file is outside Canopy's reach. A failure after `queued` raises a
system notice on this Mac.

### `job_watch`, `job_list`, `job_clear`, `job_done`

Long jobs' progress, shown as one bar per job under the session's sidebar row, with a finish time,
and on the phone (`docs/superpowers/specs/2026-11-21-job-eta-gauge-design.md`). A session holds
up to 16 jobs, told apart by `id`.

- `job_watch` (local clients only: it runs a shell command on a timer). Params: `key` or
  `sessionId`, `label`, and optional `id` (1-40 letters, digits, `.`, `_`, `-`; absent or `""` names the
  session's one job without an id), `probe` (a shell command printing `N/M`, or a count when
  `total` is given; absent registers an uncounted job, which is `running` until `job_done` and
  takes no `host`, `total` or `stallMinutes`), `host` (run the probe over ssh there), `total`, `interval`
  (seconds, default 150, at least 30), `stallMinutes` and `wake` (default false: also start a turn
  in the session when the job becomes `done` or `stalled`, at most once each per registration,
  once the session is idle; a closed pane's session is held for it for up to 6 hours). Replaces the
  session's job with the same `id`, and drops the session's finished jobs that owe no turn. Reply: `{"job": {...}, "wake": true|false}`, with one element
  of the session row's `jobs`. A daemon from before `wake` replies without that key.
- `job_list`. Params: `key` or `sessionId`. Reply: `{"jobs": [...], "job": {...} | null}`. A daemon
  from before `jobs` replies with `job` alone.
- `job_clear` (local clients only). Params: `key` or `sessionId`, and optional `id`; without it every
  job of the session is cleared, and `""` clears only the job without an id. Reply: `{"cleared": true|false}`.
- `job_done` (local clients only). Params: `key` or `sessionId`, and optional `id` (absent or `""`: the
  job without an id). Marks an
  uncounted job `done`, which pushes and wakes as a counted job reaching its total does. Reply:
  `{"job": {...}}`; an error for a job with a probe or no such job.

canopyd runs the probe at once and then every `interval`, saves registrations in
`~/Library/Application Support/Canopy/jobs-<bundle id>.json`, and drops a job whose session has not
been open for 15 minutes. A session whose job is measuring, running, stalled for under 6 hours, or `unknown` within 6 hours of its last count is not reaped when idle and is carried across a daemon restart, so closing its pane does not drop the job; a `done` job holds its session only while its `wake` turn is owed, under the same 6 hours; an uncounted job holds it while running, for up to 24 hours from registration. Any one job that holds is enough. Over ssh it uses `SSH_AUTH_SOCK` from `~/.claude/settings.json`'s `env`.

### `send_message`

Puts text on a live session through the same queue the phone uses
(`PhoneReplyQueue`, capacity 10). A busy session queues the text. A session
that is not running, or that is waiting on a permission prompt or an
AskUserQuestion, refuses it. When the session has no channel and no client
attached, the daemon first sends a synthetic `init` then `launch_claude`
(same headless path as `open_session` with `initialPrompt`).

Params: `key` and/or `sessionId`, required `text` (trimmed; blank is
`"The message was empty"`). A non-empty `attachments` array is refused
(`"attachments are not supported"`). Omit attachments.

Optional `slackAsker`: the name of someone who wrote `text` as a reply in a
bound Slack thread. The daemon prefixes the text with `ControlProtocol.slackPrefix` and the asker, turns
every `@` into `＠` (an `@path` would attach the file without a tool call), and
the canopy-bridge mod then holds the session to read-only tools (see
`docs/superpowers/specs/2026-10-22-slack-thread-binding-design.md`). A blank
`slackAsker` is `"slackAsker was empty"`. The message is refused with
`errorCode` `slack_refused` when the gate may not cover the session: an SSH
remote session, one whose gate has not reported `ready`, or one in
`bypassPermissions`.

Result:

```json
{"ok":true,"disposition":"injected","replyId":"<id>"}
```

`disposition` is `injected`, `queued`, or `refused`. `ok` is false only for
`refused`. `queued` and `refused` may include `reason`. `replyId` identifies
this control turn for the status verbs — always pass it on follow-up calls.

A `refused` result also carries `reasonCode`, for deciding whether to retry:

| `reasonCode` | Meaning | Retry? |
|---|---|---|
| `dead` | The session is not running (it may be reconnecting) | Later |
| `permission_pending` | A permission prompt waits for a human | Not until it is answered |
| `asking` | An AskUserQuestion waits for a human | Not until it is answered |
| `queue_full` | 10 messages are already waiting | After the session catches up |

A busy session is not refused; the message is `queued`. Blank `text` never
reaches this table: it is an `error` response before anything is queued.

### `type_message`

Local socket only. Submits text in the session's pane on this Mac, as if it had
been typed and sent there. The page then does what it does with typed text: it
shows it as queued while a turn runs, lets the person edit or remove it, and
hands it to that turn. A draft in the composer is left alone. Unlike
`send_message`, it is taken while a permission prompt or a question waits, and
the text waits too. The CLI's slash commands work; those the composer handles
itself, such as `/export`, do not.

Params: `key` and/or `sessionId`, and `text`. The result is `{"ok":true}`; there
is no `replyId`, so match the answer by `prompt` on `turn_done`; a turn that
took in several messages names the last. An error means nothing was sent, so
`send_message` can be tried: `errorCode` is `no_gui` when no Canopy window is
connected, and `not_typed` when the session has no connected pane or its page
did not take the text. `no_answer` is different: the text may have gone in, or
the person took it back, so do not send it again. A connection lost before the
answer means the same.

### `slack_bind`, `slack_unbind`, `slack_bindings`

Local and TCP clients alike: a TCP client binds a session on the Mac it is
connected to, and the binding outlives a password reset until its TTL. The daemon relays each to the Saqoolaude Worker through
`SlackBridge`, which runs only when `canopy.slackBridgeEnabled` is true.
A refusal is an `error` response with no `errorCode`.

- `slack_bind`: `key` and/or `sessionId`, `permalink` (a Slack thread link),
  optional `ttlDays` (1-30, default 7). Refused for the sessions `send_message`
  would refuse a Slack reply. Result: `channel`, `threadTs`, `expiresAt` (ms).
- `slack_unbind`: `channel`, `threadTs`.
- `slack_bindings`: result `items`, each with `channel`, `threadTs`,
  `sessionKey`, `sessionLabel`, `expiresAt`.

### `list_peers`, `remote_peers`, `peer_deliver`

Carry Claude Code's cross-session messages (`SendMessage`) between paired Macs
(`PeerRelay`; wire format in `docs/notes/learnings-cross-mac-peers.md`).

- `list_peers` (local and TCP): this Mac's live CLI sessions that accept peer
  messages. Result: `machine` (display name), `peers`, each with `socket` and,
  when the record has them, `name`, `cwd`, `status`, `sessionId`.
- `remote_peers` (local only): `list_peers` on every Mac in
  `canopy.mirrorPeers`. Each row drops `socket` and gains `machine` and
  `address`, a `uds:` proxy socket on this Mac that `SendMessage` takes. A Mac
  that did not answer, or a row whose proxy could not open, lands in `errors`
  (`machineId`, `error`).
- `peer_deliver` (local and TCP; the other Mac's daemon sends it): `to` (a live
  local session socket), `line` (one NDJSON line from the CLI), `fromMachine`
  (must be in this Mac's `canopy.mirrorPeers`, or the reply could not go back;
  not an authentication check), `fromMachineName`. Result `ok`.

### `get_usage`

Read-only. The account usage the daemon's sessions last heard
(`SharedRateLimitData`); it never calls `/api/oauth/usage`, whose budget is per
account. Optional param `sessionId`: that session's account is marked
`session: true`; no row marked means the session was not found or its account
is not known yet. Result `accounts`: this Mac's account first (`local: true`),
then each other account a running session or mirror pane writes into. Each row
has `local` and, when known, `account` (email or host). Once numbers have
arrived it also has `updatedAt`, `hasSessionWindow`, `weeklyPct`, `sessionPct`
(absent without a 5-hour window), `sessionResetsAt`, `weeklyResetsAt`,
`weeklySonnetPct` and `weeklySonnetResetsAt` (only for an account with that window), and
`modelScoped` (`name`, `pct`, `resetsAt`). Times are epoch seconds. A window
whose reset has passed reads 0% with no reset time. `canopyctl usage --line`
prints one line per account in local time and waits at most 5 s. The
canopy-bridge hook reads it at most every 2 minutes and tells the main
conversation (not a subagent) when the session's account crosses 80, 90 or 95%.

### `pending_requests`

Read-only. Lists what a session is waiting on a human for, so an agent can
tell that human; there is no verb to answer them. Params: `key` and/or
`sessionId`.

```json
{"requests":[{"requestId":"…","toolName":"Bash","kind":"permission","input":"…"},
             {"requestId":"…","toolName":"AskUserQuestion","kind":"question","input":"…",
              "choices":[{"question":"…","header":"…","options":[{"label":"…"}]}]}]}
```

`input` is the tool input rendered the way the phone's notification shows it,
cut to about 4 KB. `inputRaw` is the same input as structured JSON, omitted
when it exceeds 16 KB. `choices` appears only on `question`. An empty list means
nothing is waiting, which includes a session that is not running.

### `session_status`, `latest_reply`, `wait_turn`

All three take optional `key`, `sessionId`, and `replyId`. An unknown
`replyId` (never sent, refused, or dropped at teardown) is an error
`unknown reply id`. Without `replyId`, a queued control message reports
`turnDone: false`. Prefer the `replyId` from `send_message`.

`latest_reply` reports the last CONTROL turn, not turns typed on the Mac
or phone. To read those too, use `history`.

`state` is `idle`, `working`, `permission`, or `asking`. `asking` means an
AskUserQuestion is waiting; `permission` means a tool permission prompt is
waiting (`pending_requests` shows it); otherwise `working` while a turn is
running.
`turnDone` is true only after that control turn's result has been captured.
An in-flight control turn reports `turnDone: false` and no `text`, so a
previous answer is not reported as this turn.

`session_status` omits `text`:

```json
{"ok":true,"state":"working","turnDone":false,"replyId":"<id>"}
```

`latest_reply` adds `text` (the captured assistant text, or `""` when the
turn finished with none):

```json
{"ok":true,"state":"idle","turnDone":true,"replyId":"<id>","text":"..."}
```

`wait_turn` polls until `turnDone` or 60 seconds (0.5 s × 120), then returns
the same object as `latest_reply`. The client's read timeout has to be
longer than that; `canopyctl` uses 90 seconds.

### `history`

Read-only. The last turns of a session, read from its transcript, so turns
typed in a pane or on the phone are there as well as control turns, and so
are turns from before a daemon restart. Params: `key` and/or `sessionId`,
optional `limit` (turns, default 10, at most 50). A session that is no longer
open can still be read by `sessionId`. A session whose transcript is on
another machine (SSH remote, another Mac) is refused.

```json
{"key":"…","sessionId":"…","state":"idle",
 "turns":[{"prompt":"…","reply":"…","at":"2026-10-09T01:11:26.609Z","addressedTo":"Engineer"}]}
```

Turns are oldest first. `prompt` is what the person sent; it is absent on a
turn no one started (the model answering a background task's
notification). `reply` follows the same rule as `turn_done`'s `text`: from
the addressed block to the end when there is one, else the turn's last text
block. A turn still running has the text written so far, or `""`. Keep-alive
refreshes and subagent text are left out. `state` and `key` are present only
for an open session.

### `listen`

Blocks until something happens in a session this daemon runs, then answers
with that one event. This is how an agent learns about turns it did not
start. The daemon records events from launch whether or not anyone is
listening, in a ring of the last 1000, so a client that passes back its
cursor with the same filter misses nothing between two `listen` calls. SSH
remote sessions run in the GUI, not the daemon, and are not included.

Params, all optional:

| Param | Meaning |
|---|---|
| `events` | Array of event names to wait for. Default: every event except `addressed` and `spoken_line`. Unknown names are an error |
| `key`, `sessionId` | Only events from that session. Without `since` it must be open (else `no such session`); with `since` a session that has since closed is still read from the log |
| `addressedTo` | Only `addressed` turns whose reader contains this text (case-insensitive). Alone, it means `events: ["addressed"]`; with `events`, those must include `addressed` |
| `since` | A `cursor` string from an earlier `listen`. The first matching event after it is returned at once. Omitted: only events after this request |
| `timeout` | Seconds, default 300, at least 1, capped at 3600 |

A param of the wrong type is an error; `null` is the same as leaving it out. One connection may hold 16 open
`listen` requests; each is answered under its own `id`, and closing the
connection cancels them.

Events:

| `event` | When |
|---|---|
| `turn_done` | A main-conversation turn ended, whoever started it (Mac, phone, control API) |
| `addressed` | A filter, not a recorded kind: a `turn_done` whose reply names a reader (below). The returned `event` is `turn_done` with `addressedTo` |
| `spoken_line` | The running turn finished writing a line that starts with 🔊. `text` is the line without the mark, `prompt` what the turn answers. For a voice client that asked the session for such lines: they come as they are written, and `turn_done` lacks those written before a tool call |
| `turn_interrupted` | A turn ended without a `result`: its CLI was stopped, died, or the daemon exited (below). Never resent |
| `permission` | A tool permission request arrived |
| `asking` | An AskUserQuestion arrived |
| `session_opened`, `session_closed` | A session was added to or removed from the daemon's open list. `session_opened` carries the id the session had then; a new session's placeholder id is replaced after its first turn. `session_closed` carries `reason` (below) |
| `gap` | Never requested. The cursor cannot be continued; resync with `list_sessions` |

A reply is addressed when the first non-blank line of one of the turn's text
blocks is `Written for: <name>` or `宛先: <name>` (markdown `#`, `>`, `*`,
`_` around the line is ignored). Every text block counts, not only the last:
a turn can go on after the addressed block (a Stop hook making the model
continue does this), and `result` holds only the last one.

Result when an event matched:

```json
{"cursor":"1a2b3c4d.42",
 "event":{"event":"turn_done","seq":42,"key":"…","sessionId":"…","title":"…","at":1791476315.48,
          "state":"idle","prompt":"…","replyId":"…","text":"Written for: Engineer\n…","addressedTo":"Engineer"}}
```

`prompt` on `turn_done` is what the person sent to start the turn, whether
typed in a pane, on the phone or through the control API; it is absent on a
turn no one started, and cut at 32,000 bytes with `promptTruncated: true`. `replyId` is present when the turn came from
`send_message` or an `initialPrompt`. `text` on `turn_done` is the turn's reply: from the addressed
block to the end when there is one, else the CLI's final `result` text, cut
at 32,000 bytes with `textTruncated: true`. `permission` and `asking` carry
`requestId`, `toolName`, and the rendered tool input as `text`, cut at about
4 KB like `pending_requests`. `state`, on those three kinds only, is the
session's state just after the event, as in `session_status`.

`isError` is on every `turn_done`: `false` when the turn finished, `true`
when it ended on an error. A failed turn also carries `errorKind` and, when
the CLI named one, `errorCode` (the CLI's own value, kept for causes this
table does not split out). `text` follows the same rule as on a finished
turn, so a failed turn can still be addressed: check `isError`. With no
addressed block it is the CLI's `result` text, which is the error message on
an API error and empty for `max_turns`, `budget` and `execution`:

| `errorKind` | Cause |
|---|---|
| `auth` | Login rejected, expired or not allowed (`authentication_failed`, `oauth_org_not_allowed`, `account_on_hold`, `verification_required`, `cloud_credential_error`) |
| `rate_limit` | A usage limit was hit |
| `billing` | A billing problem on the account |
| `overloaded` | The API was overloaded |
| `network` | `server_error` with no HTTP status (measured: connection refused). A lost connection the CLI reports as `unknown` is `other` |
| `server` | The API answered with a server error |
| `max_turns`, `budget`, `execution` | The CLI's `error_max_turns`, `error_max_budget_usd`, `error_during_execution` |
| `other` | Anything else: `model_not_found`, `invalid_request`, `unknown`, `max_output_tokens` included |

The daemon does not retry a failed turn (the CLI retries some errors itself
before failing it).

`turn_interrupted` replaces the `turn_done` a turn will never get. It carries
`reason`, and `replyId` / `prompt` as `turn_done` would, so a client can
decide to send the prompt again; the daemon never does. `prompt` is absent
when the CLI had not echoed it yet.

| `reason` | Why |
|---|---|
| `stopped` | The CLI was stopped on purpose: `stop_session`, `restart_session`, an account switch |
| `crashed` | The CLI exited on its own. The session stays open but not running (no `session_closed`); `open_session` with its `resumeSessionId` starts it again |
| `daemon_restart` | The daemon is shutting down; followed by that session's `session_closed` |

`reason` on `session_closed`:

| `reason` | Why |
|---|---|
| `stopped` | `stop_session`, which the Mac's Stop also sends |
| `reaped` | The reaper stopped it: no client attached and idle past the limit (below). A session `open_session` started is not reaped while a `listen` covers it (below) |
| `daemon_restart` | The daemon is shutting down (an update, Restart now, launchd, SIGTERM); recorded for every open session just before it exits. `resumes: true` when the next daemon will reopen it (below) |
| `restore_failed` | Recorded by the next daemon for a session it said `resumes` for and could not reopen |
| `other` | Removed by a path that did not say why |

Result on timeout:

```json
{"timedOut":true,"cursor":"1a2b3c4d.57"}
```

Pass `cursor` as the next `since` in both cases. The part before the dot
changes when a daemon starts without a saved log (after a crash; a clean
restart keeps it, below); a cursor from an earlier epoch returns
`{"event":"gap","reason":"daemon_restarted"}` at once, and its `cursor`
resumes at the oldest event the new daemon holds. `reason: "overflow"` means
the ring wrapped past the cursor; `"unknown_cursor"` means the cursor is
ahead of the log.

### Across a daemon restart

A daemon that exits cleanly (an update, Restart now, launchd stopping it,
SIGTERM) saves its event log and the next one continues it: same epoch, same
seqs, so a cursor from before the restart goes on with no `gap`, and events
recorded during the shutdown are still there to read. A daemon that crashed
saved nothing, and a cursor from it returns `gap` `daemon_restarted` as
before. The saved log is owner-only (it holds prompts and replies) and is
read once.

When the exit is a restart (an update, Restart now, a failed local socket),
sessions whose CLI `open_session` started (opened new, or resumed when not
already running), and those the phone opened, come back under the same `key`:
`session_closed` says `resumes: true`, and the new daemon records
`session_opened` with `reason: "restored"`. Its shim is running; the CLI
resumes the transcript (`--resume`) on the next attach or `send_message`. A
session it cannot bring back (it fails to start, or the daemon was down more
than 10 minutes) gets `session_closed` with `reason: "restore_failed"`. A
session opened less than a turn ago (no transcript yet) cannot be resumed and
says `resumes: false`. Others, a Mac pane's included, come back when their
client re-attaches. A daemon stopped with SIGTERM (bootout, logout) carries
no session: every close says `resumes: false`.

### Idle sessions

The reaper stops a session with no client attached once it has been idle for
the limit in Settings (4 hours by default; "Never" turns it off). A session
`open_session` started is kept while some `listen` covers it: one naming its
`key` or `sessionId`, or one naming no session. It stays covered for 2
minutes after its last listen ends, so a client that re-sends `listen` after
every event (`--follow`) covers it continuously. Once no listen covers it,
the usual rule applies again: a session already idle past the limit is
stopped at the reaper's next pass.

While a connection has a `listen` open, the daemon sends
`{"type":"heartbeat","at":<seconds>}` on it every 30 s. It answers no
request; a client ignores it except as proof the connection is alive, so 90 s
with nothing at all means the connection is dead. Older daemons send none;
`--follow` then asks again each time a quiet listen goes 90 s without a byte.

`canopyctl listen --follow` keeps listening and prints one response line per
event. It reconnects on its own, with the same cursor, when the daemon goes
away (waiting 1 s, doubling to 30 s), and never exits on a timeout; it exits
1 on a refused `hello` or an error response and 130 on Ctrl-C. With
`--cursor-file PATH` it starts from the cursor in that file (unless `--since`
is given) and rewrites the file after every response, so a restarted
follower picks up where it stopped: the cursor is written only after the
event line has been printed and flushed. Without a starting cursor, events
before its first request are not seen. `--cursor-file` works without
`--follow` too.

```sh
canopyctl listen --follow --to Engineer --cursor-file ~/.engineer.cursor |
  while read -r line; do printf '%s\n' "$line"; done   # handle each event
```

`canopyctl listen` prints the response and exits 0 on an event, 3 on
timeout, 4 when the socket could not be reached or dropped (a daemon
restart), and 1 on any other error, a refused `hello` included (2 is
argparse's usage error):

```sh
cursor=""
while :; do
  out=$(canopyctl listen --to Engineer --timeout 1800 ${cursor:+--since "$cursor"})
  rc=$?
  [ $rc -eq 4 ] && { sleep 5; continue; }   # keep the cursor and retry
  [ $rc -eq 0 ] || [ $rc -eq 3 ] || break
  cursor=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["cursor"])')
  [ $rc -eq 0 ] && printf '%s\n' "$out"   # handle the event
done
```
