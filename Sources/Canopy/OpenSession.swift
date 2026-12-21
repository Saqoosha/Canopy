import Foundation
import Observation
import WebKit

/// One open session: live shim + webview — except while `.dormant`, which is
/// an open row with neither (see `Status`) — plus the metadata that the
/// sidebar row needs to render. Owned strongly by `SessionStore.openSessions`. When the
/// user closes a session (× button), the store drops the OpenSession; the
/// shim is stopped and the webview is released as a side effect.
///
/// "Open" is the user-visible state: the session row in the sidebar renders an
/// `ActivityDot` driven by `SessionActivity` and (on hover) the close button.
/// (`desktopcomputer` is the CLOSED-row icon; `Sidebar.iconView` routes every
/// open row to `ActivityDot` and marks the other branch unreachable.) A *closed*
/// session is not represented by an OpenSession at all — it's a `SessionEntry`
/// (local JSONL) or a `RemoteSession` (cloud) instead. See `SidebarRow`.
@Observable
final class OpenSession: Identifiable, Hashable {
    static func == (lhs: OpenSession, rhs: OpenSession) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    enum Origin: Hashable, Sendable {
        /// Started locally, working directory is on this Mac.
        case local(URL)
        /// SSH remote session targeting a directory on the remote host.
        case remote(host: String, path: URL)
        /// Teleported from a cloud session id; treated as `.local` after teleport
        /// completes, but the original cloud id is retained for de-duplication.
        case teleportedFrom(cloudSessionId: String, localPath: URL)
        /// A pane attached to a session running on ANOTHER Mac, over that
        /// Mac's `MirrorServer`. No shim, no local folder; the transcript and
        /// the CLI are on `host`.
        case mirror(machineId: String, host: String, port: UInt16)

        var workingDirectory: URL {
            switch self {
            case .local(let url): url
            case .remote(_, let path): path
            case .teleportedFrom(_, let path): path
            // Answers $HOME only because the type needs a URL; a mirror pane's
            // link handler refuses local paths (`LinkClickHandler.opensLocalFiles`).
            case .mirror: FileManager.default.homeDirectoryForCurrentUser
            }
        }

        /// The folder Finder and the terminal can open, or nil when it is on
        /// another machine. Every "open locally" consumer reads this, not
        /// `workingDirectory`.
        var localWorkingDirectory: URL? {
            switch self {
            case .local(let url): url
            case .teleportedFrom(_, let path): path
            case .remote, .mirror: nil
            }
        }

        var remoteHost: String? {
            if case .remote(let host, _) = self { return host }
            return nil
        }

        var mirrorTarget: (machineId: String, host: String, port: UInt16)? {
            if case .mirror(let m, let h, let p) = self { return (m, h, p) }
            return nil
        }
    }

    enum Status: Equatable, Sendable {
        /// Shim is starting. Rendered as `SessionActivity.working` — the
        /// same breathing cyan as a session that is generating, because both
        /// mean "the machine is busy, not your turn".
        case spawning
        /// Shim is up and the webview is mounted.
        case live
        /// Shim exited unexpectedly. Note that this is effectively a
        /// transient state today: `Detail.swift`'s crash handler closes the
        /// session immediately, so the row disappears rather than offering a
        /// retry.
        case crashed(exitCode: Int32)
        /// Open row, no shim behind it — the state a launch-restored session
        /// starts in when no pane in the SANITIZED snapshot refers to it. That
        /// is wider than "no pane at quit": a pane lost to `paneCap`, or to the
        /// duplicate-resumeId rule, demotes its session here too.
        ///
        /// It exists because a `ShimProcess` is only ever created by
        /// `WebViewContainer`, which mounts only inside a pane. Restoring an
        /// unpaned session as `.spawning` would leave it there until a pane
        /// took it — arbitrarily long — and `SessionActivity` renders
        /// `.spawning` as the breathing cyan of a session that is working, so
        /// the row would read as busy with nothing running. `.dormant` falls
        /// through that ladder to `.idle` instead, which is what the row is.
        ///
        /// The state is erased by `SessionStore.startIfDormant(_:)` the
        /// moment a pane takes the session, so it is never seen by a mounted
        /// `SessionContainer`. What it costs versus a session that stayed
        /// open and RUNNING across the relaunch: no shim, so nothing resumes
        /// until a pane takes it. Note that is not the same as "until the row
        /// is clicked" — `closeSession` promotes the next open session when
        /// the closed one held the only pane, and Cmd+Shift+[/] and
        /// Cmd+Ctrl+1..9 assign a pane without a click on the row. A session
        /// that was ALREADY dormant at quit loses nothing here; it had no
        /// shim to lose. That is the deliberate trade — the alternative is
        /// spawning one Node subprocess per open session at launch.
        case dormant
    }

    let id: UUID
    var origin: Origin
    /// Claude Code session uuid used for `--resume` and JSONL filename.
    /// Always set; for a brand-new session this is the uuid the CLI assigns.
    var resumeId: String
    var title: String
    /// Project label shown as the row's secondary line. Usually the working
    /// directory's `lastPathComponent`, but a teleport may set it to the
    /// remote repo name (e.g. "owner/name") if the local cwd is ambiguous.
    var project: String
    /// Moves the daemon recorded (`SessionStore.noteMove`); the GUI copies the row's value.
    /// The GUI follows a rise, not any difference in `cwd`, which can be one path spelled two ways.
    var moveCount = 0

    /// The subtitle shown by the sidebar row and the pane header. Prefers the
    /// branch the VCS actually reports — `statusBar.gitBranch`, refreshed after
    /// every turn — over `projectDisplayName`'s folder-name guess, so two panes
    /// on two branches of one repo no longer render the same text.
    ///
    /// **Only a `.local` origin is recomputed.** A remote session's `project`
    /// is `host:dir`, not a path this machine can resolve. A teleported one
    /// carries a label the teleport chose on purpose — the cloud repo's
    /// `owner/name` when the local cwd was too ambiguous to name the work
    /// (`SessionStore.teleport`) — and recomputing would throw that away in
    /// favour of the very folder name it was picked to avoid, while
    /// `SpawningOverlay` kept showing the original and the subtitle visibly
    /// flipped between them.
    var projectLabel: String {
        switch origin {
        case .local(let dir):
            return GitWorktree.projectDisplayName(for: dir, branch: statusBar.gitBranch)
        case .remote, .teleportedFrom, .mirror:
            return project
        }
    }

    var status: Status
    /// Updated whenever the user selects this row or sends a message. Drives
    /// the sidebar's "open block" sort order.
    var lastActiveAt: Date
    var statusBar: StatusBarData
    var connection: ConnectionState
    /// Files the other Mac ships into a mirror pane (`MirrorFileWire`); the
    /// pane's transfer overlay reads it. Inert for every other origin.
    let fileTransfer = MirrorFileReceiver()
    /// The terminal drawer under this session's pane (⌃`). Its shell runs in
    /// the GUI process; only offered when `origin.localWorkingDirectory` exists.
    let terminal = SessionTerminal()
    var permissionMode: PermissionMode
    var model: String?
    var effortLevel: String?
    /// Start the CLI in coordinator mode (`ShimProcess.coordinatorModeEnvKey`).
    /// Read only when a new session's shim starts.
    var coordinatorMode = false
    var customApi: ModelProvider?
    /// Second Claude login for this session (`CLAUDE_CONFIG_DIR`). Nil is the
    /// default login — same meaning as everywhere else a `ClaudeAccount?`
    /// appears.
    var claudeAccount: ClaudeAccount?
    /// The transcript id to resume as a copy (`--fork-session`) on the next
    /// shim, set by `SessionStore.switchAccount`. CLI 2.1.340+ refuses to
    /// resume a transcript on a login other than the one it began with ("this
    /// session can't continue on your current sign-in"), and every message
    /// sent after a plain resume fails. `ShimProcess.backfillResumeId` clears
    /// it once the CLI reports the copy's id.
    var forkResumeOnAccountSwitch: String?

    /// Set when this session was started on another login because the
    /// preferred one was out of quota; `AccountLimitBanner` says so.
    var accountAutoSwitch: AccountAutoSwitch?
    /// True while Claude is generating a response (assistant / stream_event
    /// messages flowing). Updated by `ShimProcess.boundSession` mirror.
    /// Feeds `SessionActivity.of`, which the sidebar dot and the MacroPad
    /// key both render from.
    var isThinking: Bool = false

    /// True while a `tool_permission_request` is in flight — the extension
    /// asked the webview for tool approval and the user hasn't responded
    /// yet. Feeds `SessionActivity.of` as the top non-error rung.
    var isAsking: Bool = false

    /// True when Claude is idle (no `stream_event`/`assistant` in flight)
    /// but at least one `run_in_background` task (Bash shell or Agent) is
    /// still running. Feeds `SessionActivity.of` as the `background` rung.
    /// Mutually exclusive with `isThinking` — only true between turns.
    var isWaiting: Bool = false

    /// One line saying what the session last asked for or said: the latest
    /// permission request or question, or the first line of the last turn's
    /// final message. Written by the shim (`AttentionLine`); the sidebar shows
    /// it only while the row is in `Needs you` or `Done · unseen`.
    var attentionLine: String?

    /// Running `run_in_background` Bash/Agent tasks, for the sidebar's
    /// `bg: N` badge. Written by the shim alongside `isWaiting`.
    var backgroundTaskCount: Int = 0

    /// The registered long jobs' progress (`canopyctl job watch`), in the order
    /// they were registered. Written by the daemon's `JobWatcher`; the GUI copies
    /// it from `session_state`.
    var jobs: [JobSnapshot] = []

    /// The unfinished todo list's progress; nil without one. Written by the
    /// shim; the GUI copies it from `session_state`.
    var todo: TodoProgress?

    /// A mirror's peer name as its home Mac's roster reports it. The local
    /// `PeerNameStore` cannot see it: the CLI runs on the other Mac.
    var mirrorPeerName: String?

    /// When the daemon saw this session enter its current status group; seeds
    /// the GUI's `ActivityClock` for a session it has not stamped yet.
    var daemonActivitySince: Date?

    func applyDaemonActivitySince(_ unixSeconds: Double?) {
        let since = unixSeconds.map { Date(timeIntervalSince1970: $0) }
        if since != daemonActivitySince { daemonActivitySince = since }
    }
    /// The first turn composed on the launch screen (text and/or images),
    /// waiting for this session's CLI to come up.
    ///
    /// It lives here rather than on `ShimProcess` because the shim does not
    /// exist when the launcher hands it over — `SessionContainer` spawns one
    /// lazily when the pane mounts, and a launch-restored session may have no
    /// shim for as long as it has no pane. `ShimProcess` reads it once the CLI
    /// announces itself and clears it, so a reconnect cannot resubmit it.
    var pendingInitialPrompt: LaunchPrompt?
    /// Control reply id `open_session` minted for that prompt; lives here so a reconnected shim still finds it.
    var pendingInitialPromptReplyId: String?
    /// Text placed in the composer on the page's first load, not sent: a fork's edited message.
    var composerPrefill: String?
    /// A suggested task, delivered as `start_task` when the page sends `init`, then cleared.
    /// The page, not the shim, applies the mode and sends the prompt (`ConversationTabRouting`).
    var pendingStartTask: ConversationTabRouting.SuggestedTask?
    /// Title generated in the same call as this session's worktree branch
    /// name (`WorktreeBranchNamer`), waiting for the shim to adopt it as final.
    ///
    /// Parked here for `pendingInitialPrompt`'s reason — the shim does not
    /// exist yet. `ShimProcess.maybeGenerateTitle` consumes it on the first
    /// prompt, and from then on the settled mark in `SessionTitleStore` is what
    /// stops regeneration, including across relaunches.
    var pendingSettledTitle: String?
    /// The last fatal reported for this session, if any.
    ///
    /// Two writers, and the second is why this is not "what the shim said": a
    /// fatal the shim reported over `{type:"error"}`, and a `ShimProcess.start()`
    /// failure, which happens before the Node subprocess exists.
    ///
    /// The crash callback carries only an exit status, and 1 says nothing about
    /// why. This is where the message that DOES say why is parked, so the
    /// launcher can show it after the pane is gone — see `SessionStore.SessionFailure`.
    var lastFatalError: String?
    /// True when the caller supplied a `resumeId` it believes names a transcript
    /// that already exists, rather than the placeholder `SessionStore.openNew`
    /// mints for a brand-new session.
    ///
    /// "Believes" is the honest word and the first draft omitted it. Some
    /// writers CHECK: the remote launcher path verifies the transcript on the
    /// machine that will run the CLI (`RemoteSessionHistory`), and `openLocal`
    /// reads a local id off the disk that same CLI will use. The rest assert it
    /// from provenance — `backfillResumeId` because the CLI just reported the
    /// id, `openCloudAsync` because the teleport bridge just wrote the
    /// transcript. Each states its reasoning at its own call site, and
    /// `applyRestoreSnapshot` deliberately asserts nothing: it carries whatever
    /// the snapshot recorded. Nothing local needs the distinction — the CC extension resolves
    /// a session off this machine's disk and silently starts fresh when it
    /// finds nothing — but an SSH remote session is resumed by handing
    /// `--resume <id>` to the CLI on the other machine, and the CLI **fails**
    /// (exit 1) on an id with no transcript. So passing a placeholder there
    /// would break every NEW remote session in order to fix continued ones.
    var resumeIdIsExistingTranscript: Bool = false

    /// The shim subprocess. Strong reference; nil between init and start, and
    /// for the whole of `.dormant` — a launch-restored session with no pane
    /// has no shim until a pane takes it.
    var shim: ShimProcess?
    /// The WKWebView mounted into the detail pane's ZStack. Strong reference;
    /// nil between init and the first SessionContainer render, and for the
    /// whole of `.dormant` — which never reaches a SessionContainer.
    var webView: WKWebView?

    /// The socket client driving `webView` for a `.mirror` origin. Strong
    /// reference, same ownership rule as `shim`: the pane view re-attaches to
    /// it on re-mount and `SessionStore.closeSession` releases it.
    var mirrorBridge: RemoteMirrorBridge?
    /// What the first attach asks the other Mac to start, for a row picked
    /// from its Recents or folder list. Cleared once attached, so a Retry
    /// re-attaches rather than starting a second session.
    var pendingMirrorOpen: MirrorOpenRequest?
    /// This Mac's daemon sent `session_restarting` for this session, so `applyDaemonSessions` leaves a live pane to it.
    var hostAnnouncesSessionRestarts = false
    /// The other Mac's `OpenSession.id` for this mirror, from `attach_ok` —
    /// the id its roster publishes. `resumeId` alone stops matching once a
    /// new session's placeholder is replaced by the CLI's id over there.
    var mirrorHostSessionId: String?

    /// Set by the GUI at launch. The daemon leaves it off: there a `.local`
    /// session is its own, and closing one must stop it.
    nonisolated(unsafe) static var localSessionsRunInDaemon = false

    /// This Mac's session, run by the local daemon (Canopy Server). The GUI
    /// attaches to it and never holds its shim.
    var isDaemonHosted: Bool {
        guard Self.localSessionsRunInDaemon, !runsShimHere else { return false }
        switch origin {
        case .local, .teleportedFrom: return true  // a teleport leaves a local transcript
        case .remote, .mirror: return false
        }
    }

    /// Set when this process started the session's shim itself, not the daemon.
    var runsShimHere = false

    /// The phone opened this session, so the daemon's reaper leaves it
    /// running with no client attached (`SessionReaper.Inputs.heldOpen`).
    var heldOpenByPhone = false

    /// Opened or resumed through the control API's `open_session`: the daemon
    /// reopens it after a restart (`DaemonHeldSessions`), like a phone's, and the
    /// reaper leaves it while a `listen` covers it (`ShimProcess.reaperHolds`).
    var openedByControl = false

    /// A `stop_session` for this session is in flight. The daemon drops the
    /// mirror connection before it replies, so the pane must read that drop
    /// as the stop it asked for rather than as a lost connection.
    var isStopping = false

    /// The pane's drop or session-ended handling, held back while `isStopping`; run if the stop fails.
    @ObservationIgnored var dropHeldByStop: (() -> Void)?

    /// The daemon's `OpenSession.id` for this session, once known.
    var daemonKey: String?

    /// What an attach asks the daemon to start when it does not hold this session yet.
    var daemonOpenRequest: MirrorOpenRequest? {
        guard isDaemonHosted else { return nil }
        // Sent even with a key: a daemon that restarted no longer holds it, and
        // the server ignores `open` when it does.
        if resumeIdIsExistingTranscript { return resumeKeepsOwnSettings ? .resumeWith(options: launchOptions) : .resume }
        guard daemonKey == nil else { return nil }
        return .new(cwd: origin.workingDirectory.path, options: launchOptions)
    }

    private var launchOptions: NewSessionOptions {
        NewSessionOptions(
            model: model, effort: effortLevel, permissionMode: permissionMode,
            promptText: pendingInitialPrompt.flatMap { $0.text.isEmpty ? nil : $0.text },
            promptImages: pendingInitialPrompt?.images.map(\.wire) ?? [],
            settledTitle: pendingSettledTitle, providerId: customApi?.id, accountId: claudeAccount?.id,
            coordinator: coordinatorMode)
    }

    /// Set for a fork and for the launcher's Continue: resume with this session's login, model,
    /// permissions and first prompt, not the daemon's defaults. A plain `.resume` carries none of them.
    var resumeKeepsOwnSettings = false

    /// Bumped by `SessionStore.restartSession(_:)`, and read only through
    /// `mountIdentity`.
    ///
    /// A restart has to throw away the shim AND the WKWebView and build both
    /// again, and the only code that builds either is `WebViewContainer`'s
    /// `makeNSView` — reached by re-mounting `SessionContainer`, which
    /// `Detail.swift` keys on this session's identity. `id` cannot carry that
    /// signal: it is what the panes, the sidebar rows, the entry file and the
    /// restore snapshot all address this session by, so minting a new one to
    /// force a re-mount would detach every one of them.
    var restartGeneration: Int = 0

    /// The identity `Detail.swift` mounts this session's `SessionContainer`
    /// under. Distinct from `id` in exactly one way: it also changes on a
    /// restart, which is what makes SwiftUI tear the old pane content down and
    /// build a fresh shim and webview against the same session.
    struct MountIdentity: Hashable {
        let id: UUID
        let restartGeneration: Int
    }

    var mountIdentity: MountIdentity {
        MountIdentity(id: id, restartGeneration: restartGeneration)
    }

    init(
        id: UUID = UUID(),
        origin: Origin,
        resumeId: String,
        title: String,
        project: String,
        status: Status = .spawning,
        lastActiveAt: Date = Date(),
        permissionMode: PermissionMode = .acceptEdits,
        model: String? = nil,
        effortLevel: String? = nil,
        customApi: ModelProvider? = nil,
        claudeAccount: ClaudeAccount? = nil,
        resumeIdIsExistingTranscript: Bool = false
    ) {
        self.id = id
        self.origin = origin
        self.resumeId = resumeId
        self.resumeIdIsExistingTranscript = resumeIdIsExistingTranscript
        self.title = title
        self.project = project
        self.status = status
        self.lastActiveAt = lastActiveAt
        self.statusBar = StatusBarData()
        self.connection = ConnectionState()
        self.permissionMode = permissionMode
        self.model = model
        self.effortLevel = effortLevel
        self.customApi = customApi
        self.claudeAccount = claudeAccount
        self.statusBar.remoteHost = origin.remoteHost
    }

    /// True when this session was teleported from a cloud session — used by
    /// the sidebar to drop the matching cloud row.
    var teleportedFromCloudId: String? {
        if case .teleportedFrom(let cloudId, _) = origin { return cloudId }
        return nil
    }
}
